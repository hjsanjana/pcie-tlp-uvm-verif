21/21 runs passed. 8883 TLPs driven, 39984 completions (566235 data DW) and 1397 posted TLPs checked DW-for-DW against the model; 0 ordering violations, 0 mismatches.

| test | runs passed | TLPs in | completions out (data DW) | posted out | malformed / UR / poisoned | ordering: held / RO bypass / posted-passed | best coverage: req / malf / split / order |
|---|---:|---:|---:|---:|---:|---:|---|
| `pcie_full_test` | 3/3 | 2257 | 13156 (187423) | 283 | 103 / 137 / 60 | 1461 / 42 / 106 | 100.0 / 100.0 / 100.0 / 100.0 % |
| `pcie_malformed_test` | 3/3 | 1215 | 4071 (58965) | 433 | 407 / 0 / 0 | 1466 / 0 / 114 | 68.6 / 100.0 / 100.0 / 66.7 % |
| `pcie_ordering_test` | 3/3 | 491 | 849 (7810) | 120 | 0 / 0 / 0 | 435 / 156 / 17 | 59.4 / 0.0 / 80.0 / 100.0 % |
| `pcie_random_test` | 3/3 | 1215 | 6153 (89583) | 48 | 0 / 0 / 0 | 221 / 1 / 15 | 73.0 / 0.0 / 100.0 / 100.0 % |
| `pcie_split_test` | 3/3 | 1188 | 7887 (115206) | 0 | 0 / 0 / 0 | 0 / 0 / 0 | 75.6 / 0.0 / 100.0 / 0.0 % |
| `pcie_stress_test` | 3/3 | 1215 | 4505 (63886) | 299 | 125 / 105 / 64 | 1847 / 12 / 171 | 95.2 / 100.0 / 100.0 / 100.0 % |
| `pcie_ur_test` | 3/3 | 1302 | 3363 (43362) | 214 | 0 / 296 / 141 | 634 / 1 / 45 | 93.0 / 0.0 / 100.0 / 100.0 % |
