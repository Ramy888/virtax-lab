#!/usr/bin/env bash
# Nobody says when. Under a light load the server is left alone; then a crowd comes, and it splits itself
# off a copy that takes half of the crowd and half of the clients that come after.
set -euo pipefail
. ./lib.sh
stage
trap diagnose EXIT
put "$C" guest/client.js /srv/client.js
fail() { say "FAILED: $*"; exit 1; }

say "--- a light load: 4 idle connections"
light=$(crowd 0 0 4 1000 light); until_json light '.open == 4' 20 || fail "the light load did not open"
if watch_and_split 2 early 10.64.200.9 8; then fail "split without need"; fi

say "--- a crowd of 100"
t0=$(now); pid=$(crowd 60 20 20 $((${TOTAL_MB:-1200} * 1048576 / 80)) big)
watch_and_split 2 copy 10.64.200.1 30 || fail "never split"
say "from the crowd's first connection to the end of the split: $(( $(now) - t0 )) ms"
crowd 20 0 0 100000 later >/dev/null
sleep 3; own "$S" busy >/dev/null; own "$K" busy >/dev/null; sleep 2; say "busy %, afterwards: original $(own "$S" busy), copy $(own "$K" busy)"
x "$C" "kill -USR2 $pid $light"
for who in light big later; do
  until_json "$who" .done 120 || fail "$who did not finish: $(result "$who" | cut -c1-300)"
  say "$who: $(result "$who" | jq -r '"\(.ok) of \(.wanted) right"')"
  [ "$(result "$who" | jq '.ok == .wanted')" = true ] || fail "$who: $(result "$who" | jq -c '.failed[:3]')"
done
twice=$({ x "$S" "cat /srv/acted"; x "$K" "cat /srv/acted"; } | sort -u | cut -d' ' -f1 | sort | uniq -d | wc -l)
say "requests acted on by both machines: $twice"; [ "$twice" = 0 ] || fail "acted on twice"
audit 124 || fail "the capture"
say "PASS: it split when it had to, and only then"
