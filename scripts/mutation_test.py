#!/usr/bin/env python3
"""Mutation testing: inject known PCIe TL bugs into a copy of the RTL, rebuild
the UVM testbench and check that the environment catches every one.

    python3 scripts/mutation_test.py [--only N] [--jobs J]

A mutant is killed when any test fails (scoreboard mismatch, ordering error,
counter mismatch or assertion). Results -> results/mutation.md
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(os.environ.get("SRC", Path(__file__).resolve().parent.parent))
EP = "rtl/pcie_tl_ep.sv"
PKG = "rtl/pcie_pkg.sv"

MUTANTS = [
    ("completion passes an older posted TLP (ordering)", EP,
     "(pq_cnt == 0 || older(cq[cq_rp].seq, pq[pq_rp].seq) || cq[cq_rp].attr[1])", "1'b1"),
    ("completions not split on the 64 B RCB", EP,
     "return 5'd16 - {1'b0, dw[3:0]};", "return 5'd16;"),
    ("byte-enable rules not checked", EP,
     "(is_mem && (cross4k || bad_be))", "(is_mem && cross4k)"),
    ("4 KB boundary crossing not checked", EP,
     "(is_mem && (cross4k || bad_be))", "(is_mem && bad_be)"),
    ("length/payload mismatch not checked", EP,
     "malformed = malf_len || kind == K_BAD", "malformed = kind == K_BAD"),
    ("Max Payload Size not enforced", EP,
     "kind == K_BAD || too_big ||", "kind == K_BAD ||"),
    ("Cfg/IO field rules not checked", EP,
     "(is_cfgio && (hdr[0][9:0] != 10'd1 || lbe != 0 || tc != 0 || attr != 0))", "1'b0"),
    ("undefined Type decoded as a memory request", PKG,
     "      default:   return K_BAD;", "      default:   return fmt[1] ? K_MWR : K_MRD;"),
    ("poisoned memory write committed", EP,
     "              K_MWR: begin\n                if (ep) begin", "              K_MWR: begin\n                if (1'b0) begin"),
    ("Memory Space Enable ignored", EP,
     "assign bar_hit = cfg_mse &&", "assign bar_hit = 1'b1 &&"),
    ("Bus Master Enable ignored for MSI", EP,
     "if (cfg_bme) begin", "if (1'b1) begin"),
    ("Lower Address ignores the first byte enable", EP,
     "lower_addr: first_chunk ? {cur_dw[4:0], first_byte(fbe)} : {cur_dw[4:0], 2'b00},",
     "lower_addr: {cur_dw[4:0], 2'b00},"),
    ("Byte Count not decremented across split completions", EP,
     "rem_bytes   <= rem_bytes - this_bytes;", "rem_bytes   <= rem_bytes;"),
    ("memory write ignores byte enables", EP,
     "(xi == 0) ? fbe : (xi == len_dw - 1) ? lbe : 4'hF);", "4'hF);"),
    ("completer ID not captured from CfgWr0", EP,
     "completer_id <= hdr[2][31:16];", "completer_id <= completer_id;"),
    ("UR read completed with status SC", EP,
     "pend_c_d <= '{has_data: 1'b0, status: CPL_UR, req_id: req_id, tag: tag, tc: tc,\n                                attr: attr, len_dw: '0,",
     "pend_c_d <= '{has_data: 1'b0, status: CPL_SC, req_id: req_id, tag: tag, tc: tc,\n                                attr: attr, len_dw: '0,"),
]
TESTS = ["pcie_full_test", "pcie_stress_test", "pcie_ordering_test", "pcie_malformed_test",
         "pcie_ur_test", "pcie_split_test"]


def first_failure(log):
    for pat in (r"UVM_ERROR @ \d+: \S+ \[(\w+)\]", r"Assertion failed in \S+\.(\w+)", r"UVM_FATAL @ \d+: \S+ \[(\w+)\]"):
        m = re.search(pat, log)
        if m:
            return m.group(1)
    return "test failed"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", type=int, action="append")
    ap.add_argument("--jobs", default="2")
    args = ap.parse_args()
    uvm = os.environ.get("UVM_HOME", str(ROOT / "third_party" / "uvm"))
    picks = args.only or range(len(MUTANTS))
    rows, killed = [], 0
    for i in picks:
        name, path, old, new = MUTANTS[i]
        work = Path(tempfile.mkdtemp(prefix="pcie_mut"))
        for d in ("rtl", "dv", "scripts"):
            shutil.copytree(ROOT / d, work / d)
        shutil.copy(ROOT / "Makefile", work)
        src = (work / path).read_text()
        assert src.count(old) >= 1, f"mutant {i} '{name}' does not apply"
        (work / path).write_text(src.replace(old, new, 1))
        b = subprocess.run(["make", "-s", "sim", f"SRC={work}", f"BUILD={work}/build", f"UVM_HOME={uvm}",
                            f"JOBS={args.jobs}"], cwd=work, capture_output=True, text=True)
        if b.returncode != 0:
            print(b.stdout[-2000:], b.stderr[-2000:])
            sys.exit(f"mutant {i} failed to build")
        caught = None
        for t in TESTS:
            p = subprocess.run([str(work / "build/obj/Vtb_top"), f"+UVM_TESTNAME={t}", "+verilator+seed+1"],
                               capture_output=True, text=True, timeout=900)
            log = p.stdout + p.stderr
            if "TEST PASSED" not in log:
                caught = f"`{first_failure(log)}` in {t}"
                break
        shutil.rmtree(work, ignore_errors=True)
        killed += caught is not None
        rows.append(f"| {i} | {name} | {caught or '**SURVIVED**'} |")
        print(f"[{i}] {'KILLED  ' if caught else 'SURVIVED'} {name}: {caught}", flush=True)
    res = ROOT / "results" / "mutation.md"
    res.parent.mkdir(exist_ok=True)
    res.write_text(f"{killed}/{len(rows)} mutants killed.\n\n| # | injected bug | caught by |\n|---|---|---|\n"
                   + "\n".join(rows) + "\n")
    print(f"{killed}/{len(rows)} mutants killed")
    sys.exit(0 if killed == len(rows) else 1)


if __name__ == "__main__":
    main()
