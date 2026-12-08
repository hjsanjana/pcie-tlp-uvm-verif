# PCIe transaction-layer endpoint + UVM verification

[![ci](https://github.com/hjsanjana/pcie-tlp-uvm-verif/actions/workflows/ci.yml/badge.svg)](https://github.com/hjsanjana/pcie-tlp-uvm-verif/actions/workflows/ci.yml)
[![mutation testing](https://github.com/hjsanjana/pcie-tlp-uvm-verif/actions/workflows/mutation.yml/badge.svg)](https://github.com/hjsanjana/pcie-tlp-uvm-verif/actions/workflows/mutation.yml)
![simulator](https://img.shields.io/badge/simulator-Verilator%205.054%20(open%20source)-blue)

This repo has a PCIe **transaction-layer completer endpoint** in SystemVerilog and a UVM
environment that checks it.

- **Read/write traffic:** TLP reads and writes against a 4 KB memory BAR.
- **Completion splitting:** completions are split on the 64 B Read Completion Boundary.
- **Spec checks:** **malformed-TLP** detection, Unsupported Request and poisoned-TLP handling.
- **Ordering:** the TX side enforces the **PCIe ordering rule**: a completion must not pass a posted TLP unless it has Relaxed Ordering set.

The independent reference model predicts every outbound TLP. Every one is checked DW-for-DW,
and an ordering checker watches the order on the wire.

## The design

```
             RX TLP stream (1 DW/beat, valid/ready/sop/eop)
                               │
                 ┌─────────────▼──────────────┐
                 │ RX parser: header + payload│  framing / length check
                 └─────────────┬──────────────┘
                               ▼
     ┌──────────────────── executor ─────────────────────────────┐
     │ malformed?  Length/payload mismatch, payload > MPS (128 B), │──► ERR_FATAL msg
     │             Mem crossing 4 KB, illegal byte enables,       │
     │             Cfg/IO Length/LastBE/TC/Attr, undefined type   │
     │ UR?         MSE off / outside BAR0 / >4 GB, IO, CfgType1,  │──► Cpl(UR) or
     │             MRdLk, AtomicOps                               │    ERR_NONFATAL msg
     │ poisoned?   EP=1 MWr dropped; EP=1 CfgWr -> Cpl(UR)        │──► ERR_NONFATAL msg
     │ MWr         byte-enable merge into BAR0 (4 KB);            │
     │             write to 0xFFC = doorbell -> MSI if Bus Master │──► MSI MWr32
     │ MRd         split on 64 B RCB, Byte Count / Lower Address  │──► CplD x N
     │             per 2.3.1.1, data captured at execution        │
     │ CfgRd0/Wr0  Type-0 header: IDs, Command, BAR0 sizing;      │──► CplD / Cpl
     │             captures Bus/Dev/Fn as the Completer ID        │
     └─────────────┬───────────────────────────────┬─────────────┘
                   ▼                               ▼
        completion queue + data FIFO       posted queue (msgs, MSI)
        (seq#, RO attr)                    (seq#)   waits for p_credit
                   └──────────────┬────────────────┘
                     TX ordering arbiter: posted may pass completions;
                     a completion goes only if no older posted TLP is
                     pending, or it has Relaxed Ordering (Attr[1])
                                  ▼
                           TX TLP stream
```

| File | What it is |
|---|---|
| [rtl/pcie_pkg.sv](rtl/pcie_pkg.sv) | Fmt/Type encodings, kind decode, Byte Count rules |
| [rtl/pcie_tl_ep.sv](rtl/pcie_tl_ep.sv) | the endpoint (RX parser, executor, queues, TX arbiter) |
| [dv/tb/pcie_if.sv](dv/tb/pcie_if.sv) | interface with SVA: valid/ready hold, sop/eop framing, reset, bounded progress |
| [dv/env/pcie_env.svh](dv/env/pcie_env.svh) | agents, reference model, scoreboard and ordering checker, coverage |
| [dv/tests/](dv/tests/) | sequences (random mix, malformed, UR, split, ordering, MSE/BME) and 7 tests |
| [scripts/mutation_test.py](scripts/mutation_test.py) | 16 injected RTL bugs |

## Verification environment

```
  pcie_rx_agent ── sequencer ─► driver ──(random idle beats)──► DUT RX
        │                                                          │
        └ monitor ─► scoreboard.rx ─► pcie_model                   │
                         (parses raw DWs, applies the spec         ▼
                          rules, predicts outbound TLPs        DUT TX ◄── pcie_tx_sink
                          with a sequence number)                  │      random tx_ready,
                                                                   │      bursty posted credit
  pcie_tx_agent monitor ─► scoreboard.tx ◄─────────────────────────┘
         - DW-exact compare per class (posted / completion)
         - ordering: a completion that overtakes an older posted TLP
           without RO is an error; RO bypasses and posted-passing are counted
         - end of test: nothing outstanding, DUT error counters == model
  pcie_coverage: request kind x outcome, lengths, first-BE offset,
                 malformed reason, completions per request, ordering events
```

The model is a second, independent implementation of the spec rules. It works on the raw DWs the
monitor saw, not on the fields the sequence meant to send. Corrupted TLPs are therefore judged
exactly as the DUT sees them. Randomization is procedural (`$urandom`, seeded by
`+verilator+seed`), so the testbench needs no constraint solver.

## Results

All numbers are from `make regress SEEDS=3` (Verilator 5.054, this repo's [results/](results/)).

**21/21 runs passed: 8,883 TLPs driven, 39,984 completions (566,235 data DW) and 1,397 posted TLPs
checked DW-for-DW. There were 0 ordering violations and 0 mismatches.**

| test | runs | TLPs in | completions (data DW) | posted out | malformed / UR / poisoned | ordering: held / RO bypass / posted-passed | coverage: req / malf / split / order |
|---|---:|---:|---:|---:|---:|---:|---|
| `pcie_full_test` | 3/3 | 2257 | 13156 (187423) | 283 | 103 / 137 / 60 | 1461 / 42 / 106 | **100 / 100 / 100 / 100 %** |
| `pcie_stress_test` | 3/3 | 1215 | 4505 (63886) | 299 | 125 / 105 / 64 | 1847 / 12 / 171 | 95.2 / 100 / 100 / 100 % |
| `pcie_malformed_test` | 3/3 | 1215 | 4071 (58965) | 433 | 407 / 0 / 0 | 1466 / 0 / 114 | 68.6 / 100 / 100 / 66.7 % |
| `pcie_ur_test` | 3/3 | 1302 | 3363 (43362) | 214 | 0 / 296 / 141 | 634 / 1 / 45 | 93.0 / 0 / 100 / 100 % |
| `pcie_ordering_test` | 3/3 | 491 | 849 (7810) | 120 | 0 / 0 / 0 | 435 / 156 / 17 | 59.4 / 0 / 80.0 / 100 % |
| `pcie_split_test` | 3/3 | 1188 | 7887 (115206) | 0 | 0 / 0 / 0 | 0 / 0 / 0 | 75.6 / 0 / 100 / 0 % |
| `pcie_random_test` | 3/3 | 1215 | 6153 (89583) | 48 | 0 / 0 / 0 | 221 / 1 / 15 | 73.0 / 0 / 100 / 100 % |

How to read the ordering columns:
- **held:** a completion was created while an older posted TLP (MSI or error message) was queued,
  and it correctly went out after that TLP.
- **RO bypass:** a Relaxed-Ordering completion legally overtook a posted TLP that was blocked on credit.
- **posted-passed:** a posted TLP overtook an older completion, which is allowed.

The directed tests each target one area, so their coverage is partial by design.
`pcie_full_test` runs every sequence back to back and closes all four coverage groups in one run.

### Mutation testing: 16/16 injected bugs caught

From the [mutation-testing workflow](.github/workflows/mutation.yml) on GitHub Actions. Each bug is
injected into a copy of the RTL, the testbench is rebuilt, and the tests run until one fails.

| # | injected bug | caught by |
|---|---|---|
| 0 | completion passes an older posted TLP (ordering) | `ORDER` in pcie_full_test |
| 1 | completions not split on the 64 B RCB | `SB` in pcie_full_test |
| 2 | byte-enable rules not checked | `ORDER` in pcie_full_test |
| 3 | 4 KB boundary crossing not checked | `ORDER` in pcie_full_test |
| 4 | length/payload mismatch not checked | `SB` in pcie_full_test |
| 5 | Max Payload Size not enforced | `ORDER` in pcie_full_test |
| 6 | Cfg/IO field rules not checked | `ORDER` in pcie_full_test |
| 7 | undefined Type decoded as a memory request | `ORDER` in pcie_full_test |
| 8 | poisoned memory write committed | `ORDER` in pcie_full_test |
| 9 | Memory Space Enable ignored | `SB` in pcie_full_test |
| 10 | Bus Master Enable ignored for MSI | `SB` in pcie_full_test |
| 11 | Lower Address ignores the first byte enable | `SB` in pcie_full_test |
| 12 | Byte Count not decremented across split completions | `SB` in pcie_full_test |
| 13 | memory write ignores byte enables | `SB` in pcie_full_test |
| 14 | completer ID not captured from CfgWr0 | `SB` in pcie_full_test |
| 15 | UR read completed with status SC | `SB` in pcie_full_test |

`ORDER` firing first for a missing-check bug is expected. When the DUT fails to flag a bad TLP, the
model's predicted ERR_FATAL or ERR_NONFATAL message never appears. The next completion then looks as if it
overtook that posted TLP, so the ordering checker reports it before the end-of-test counter check does.

### Spec rules covered

| Area | Rule (PCIe Base Spec) | Checked by |
|---|---|---|
| Malformed | Length vs payload (incl. TLP Digest), MPS, 4 KB crossing, byte-enable rules, Cfg/IO Length/TC/Attr, undefined Fmt/Type | model + counters + ERR_FATAL message |
| UR | Memory Space disabled, address outside BAR0 / above 4 GB, IO, Type-1 config, MRdLk, AtomicOps | UR completion / ERR_NONFATAL |
| Poisoned | EP on MWr dropped; EP on CfgWr completes with UR | model + counters |
| Completions | 64 B RCB split, Byte Count of remaining bytes, Lower Address with first-BE offset, zero-length read, TC/Attr copied | DW-exact compare |
| Config | Vendor/Device ID, Command (writable bits only), BAR0 sizing (`FFFFF000`), Completer ID capture | DW-exact compare |
| Ordering | Cpl must not pass Posted (unless RO); Posted may pass Cpl; split completions stay in address order | ordering checker |
| Interface | valid/ready hold, sop/eop framing, idle after reset, bounded TX/RX progress | SVA in `pcie_if` |

## How to run

You need Verilator 5.054 (other recent 5.x versions should work) and git. The UVM library ([chipsalliance/uvm-verilator](https://github.com/chipsalliance/uvm-verilator), pinned) is fetched on the first build.

```bash
make sim                                  # build (about 1 min)
make run TEST=pcie_ordering_test SEED=7   # one test
make regress SEEDS=3                      # 7 tests x 3 seeds -> results/regression.md
make bugs                                 # mutation testing (16 rebuilds)
make lint
```

## Design notes

- **Read data is captured at execution.** A read's data is copied into the completion FIFO when the
  request executes, not when the completion is sent. A later write to the same address cannot leak into an
  older read's completion while that completion waits behind a credit-blocked posted TLP.
- **Error messages are posted.** They are ordered and credit-limited like MSI writes. A malformed TLP
  therefore holds back newer completions until its ERR_FATAL message has gone out.
- **Deadlock-free ordering under backpressure.** While a posted TLP is stuck, completions queue up and the RX side back-pressures, which is legal.
  The first version of the ordering test held posted credit until it had sent all its requests. That
  deadlocked the test, not the DUT, and the `a_rx_progress` assertion caught it. Credit is now returned on
  a timer, as a link partner would return it.
- **Simplifications:** one function, no ECRC check (the digest is accepted and ignored), no
  SERR#/Device Control gating of error messages, a single posted-credit flag instead of header and data
  credit counters.
