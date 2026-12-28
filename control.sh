#!/usr/bin/env bash
# Each test with the rule it tests taken away. It passes only if the test notices, for the right reason.
#   control.sh ownership   nothing is held, and both machines may speak
#   control.sh unread      both machines keep every connection, with the requests not read yet
set -uo pipefail
case $1 in
  ownership) CONTROL=1 TRIALS=1 WAIT=8 ./split.sh; status=$?; reason='^capture: .* [1-9][0-9]* late packets' ;;
  unread) NO_OWN=1 NO_WARM=1 BEFORE=0 TRIALS=1 ./crowd.sh 1000; status=$?; reason='FAIL [1-9][0-9]* requests were acted on twice' ;;
esac > out-control.log
cat out-control.log
[ "$status" != 0 ] || { echo "the test did not notice"; exit 1; }
grep -qE "$reason" out-control.log || { echo "it failed for another reason"; exit 1; }
echo "PASS: without the rule the test fails, and says why"
