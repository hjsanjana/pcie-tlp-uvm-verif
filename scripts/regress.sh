#!/usr/bin/env bash
# Regression: every test x N seeds, JOBS at a time, then a results summary.
#   regress.sh <sim> <outdir> <seeds>
set -uo pipefail
SIM="$1"; OUT="$2"; SEEDS="${3:-3}"
JOBS="${JOBS:-2}"
TESTS="pcie_random_test pcie_malformed_test pcie_ur_test pcie_ordering_test pcie_split_test pcie_stress_test pcie_full_test"
mkdir -p "$OUT"
rm -f "$OUT"/*.log "$OUT"/*.dat

jobs_list() {
  for t in $TESTS; do
    for s in $(seq 1 "$SEEDS"); do
      echo "$t $(( (s * 7919 + ${#t} * 104729) % 100000 + 1 ))"
    done
  done
}

run_one() {
  local t=$1 s=$2
  "$SIM" +UVM_TESTNAME="$t" +verilator+seed+"$s" \
         +verilator+coverage+file+"$OUT/${t}_${s}.dat" > "$OUT/${t}_${s}.log" 2>&1
  if grep -q "TEST PASSED" "$OUT/${t}_${s}.log"; then echo "PASS $t $s"; else echo "FAIL $t $s"; fi
}
export -f run_one; export SIM OUT

start=$(date +%s)
jobs_list | xargs -P "$JOBS" -n 2 bash -c 'run_one "$0" "$1"' | tee "$OUT/results.txt"
end=$(date +%s)
pass=$(grep -c '^PASS' "$OUT/results.txt"); fail=$(grep -c '^FAIL' "$OUT/results.txt")
echo "regression: $pass passed, $fail failed in $((end - start)) s"
python3 "$(dirname "$0")/summarize.py" "$OUT"
[ "$fail" -eq 0 ]
