#!/usr/bin/env bash
# The split test with its rules taken away. It passes only if the split test notices.
set -uo pipefail
CONTROL=1 TRIALS=1 WAIT=8 ./split.sh | tee out-control.log
[ "${PIPESTATUS[0]}" != 0 ] || { echo "the split test did not notice"; exit 1; }
grep -qE '^capture: .* [1-9][0-9]* late packets' out-control.log || { echo "it failed for another reason"; exit 1; }
echo "PASS: without the rules the split test fails, and its capture says why"
