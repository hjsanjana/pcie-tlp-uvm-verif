#!/usr/bin/env python3
"""Summarise regression logs -> results/regression.md"""
import re
import sys
from collections import defaultdict
from pathlib import Path

out = Path(sys.argv[1])
root = Path(__file__).resolve().parent.parent
SB = re.compile(r"\[SB\] (\d+) TLPs in, (\d+) completions \((\d+) data DW\) \+ (\d+) posted out checked; "
                r"malformed (\d+), UR (\d+), poisoned (\d+), unexpected cpl (\d+), msg (\d+); "
                r"ordering: (\d+) held behind posted, (\d+) RO bypass, (\d+) posted-passed-cpl, "
                r"(\d+) violations; (\d+) mismatches")
COV = re.compile(r"requests ([\d.]+)%, malformed reasons ([\d.]+)%, completion splits ([\d.]+)%, ordering ([\d.]+)%")

agg = defaultdict(lambda: defaultdict(float))
runs = defaultdict(lambda: [0, 0])
for log in sorted(out.glob("*.log")):
    test = re.sub(r"_\d+\.log$", "", log.name)
    txt = log.read_text(errors="replace")
    runs[test][1] += 1
    runs[test][0] += "TEST PASSED" in txt
    m, c = SB.search(txt), COV.search(txt)
    if m:
        for k, v in zip(["tlps", "cpl", "cpl_dw", "posted", "malformed", "ur", "poisoned", "unexp", "msg",
                         "held", "ro", "ppass", "viol", "mism"], m.groups()):
            agg[test][k] += int(v)
    if c:
        for k, v in zip(["c_req", "c_malf", "c_split", "c_ord"], c.groups()):
            agg[test][k] = max(agg[test][k], float(v))

rows = ["| test | runs passed | TLPs in | completions out (data DW) | posted out | malformed / UR / poisoned | "
        "ordering: held / RO bypass / posted-passed | best coverage: req / malf / split / order |",
        "|---|---:|---:|---:|---:|---:|---:|---|"]
tot = defaultdict(float)
for t in sorted(runs):
    a = agg[t]
    for k in a: tot[k] += a[k]
    rows.append(f"| `{t}` | {runs[t][0]}/{runs[t][1]} | {a['tlps']:.0f} | {a['cpl']:.0f} ({a['cpl_dw']:.0f}) | "
                f"{a['posted']:.0f} | {a['malformed']:.0f} / {a['ur']:.0f} / {a['poisoned']:.0f} | "
                f"{a['held']:.0f} / {a['ro']:.0f} / {a['ppass']:.0f} | "
                f"{a['c_req']:.1f} / {a['c_malf']:.1f} / {a['c_split']:.1f} / {a['c_ord']:.1f} % |")
npass = sum(r[0] for r in runs.values()); nrun = sum(r[1] for r in runs.values())
head = (f"{npass}/{nrun} runs passed. {tot['tlps']:.0f} TLPs driven, {tot['cpl']:.0f} completions "
        f"({tot['cpl_dw']:.0f} data DW) and {tot['posted']:.0f} posted TLPs checked DW-for-DW against the model; "
        f"{tot['viol']:.0f} ordering violations, {tot['mism']:.0f} mismatches.\n\n")
(root / "results").mkdir(exist_ok=True)
(root / "results" / "regression.md").write_text(head + "\n".join(rows) + "\n")
print(head + "\n".join(rows))
