#!/usr/bin/env bash
# Fetch the Accellera UVM library (IEEE 1800.2-2020) with the CHIPS Alliance
# patches that let it run on Verilator. Pinned for reproducibility.
set -euo pipefail
DEST="${1:-$(cd "$(dirname "$0")/.." && pwd)/third_party/uvm}"
REV=5d72b6618acfddece7f09382a032ccbc05862fdc
if [ -f "$DEST/src/uvm_pkg.sv" ] && [ "$(git -C "$DEST" rev-parse HEAD 2>/dev/null)" = "$REV" ]; then
  exit 0
fi
rm -rf "$DEST"
git init -q "$DEST"
git -C "$DEST" remote add origin https://github.com/chipsalliance/uvm-verilator
git -C "$DEST" fetch -q --depth 1 origin "$REV"
git -C "$DEST" checkout -q FETCH_HEAD
echo "UVM @ $REV -> $DEST"
