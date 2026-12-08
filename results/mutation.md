16/16 mutants killed.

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
