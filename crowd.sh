#!/usr/bin/env bash
# crowd.sh N [hard]: N connections at once (60% downloads, 20% uploads, 20% idle), split in the middle, then
# the idle ones ask again and new clients arrive. Every byte is checked, nobody may reconnect, and no
# request may be acted on by both machines. `hard` splits while many requests are still unread, and has
# the server work between reading one and acting on it. Round 0 has no split: how long clients wait anyway.
set -euo pipefail
. ./lib.sh
[ "${2:-}" != hard ] || export THINK=1 BEFORE=0
n=${1:-100} trials=${TRIALS:-2}
up=$((n / 5)) idle=$((n / 5)); down=$((n - up - idle))
size=$((${TOTAL_MB:-900} * 1048576 / (down + up)))
stage
trap diagnose EXIT
put "$C" guest/client.js /srv/client.js

failed=0 rounds=0
bad() { say "FAIL $*"; failed=$((failed + 1)); }
for ((t = 0; t <= trials; t++)); do
  say "--- round $t of $n connections: $down down, $up up, $idle idle, $size bytes each"
  x "$S" ": >/srv/acted"
  rounds=$((rounds + 1))
  pid=$(crowd "$down" "$up" "$idle" "$size" "r$t")
  until_json "r$t" ".open == $n" 60 || { bad "only $(result "r$t" | jq -c '{open, failed: .failed[:3]}') opened"; break; }
  sleep "${BEFORE:-2}"
  if [ "$t" != 0 ]; then
    split_off 2 "copy-$t" "10.64.200.$t" || { bad "no split"; break; }
    cp "$out/moved.txt" "$out/moved-$t.txt"
    [ "$missed" = 0 ] || bad "the original did not let go of $missed connections that moved"
    so=$(connections "$S"); ko=$(connections "$K"); done=$(result "r$t" | jq .ok)
    cl=$(x "$C" "ss -Htn state established dport = :443 | wc -l")
    say "after it: original $so + copy $ko sockets for the client's $cl; $done of $n were finished"
    [ "$(result "r$t" | jq '.silences | length')" -lt $((down / 10)) ] || bad "too many had finished for this to be a split under load: raise TOTAL_MB"
  fi
  x "$C" "kill -USR2 $pid"; crowd 20 0 0 100000 "n$t" >/dev/null
  until_json "r$t" .done 160 || bad "the crowd did not finish"
  until_json "n$t" .done 40 || bad "the new clients did not finish"
  result "r$t" > "$out/crowd-$t.json"
  jq -r 'def q(p): sort | if length == 0 then "none" else .[((length - 1) * p) | floor] end;
    "crowd: \(.ok) of \(.wanted) right, failed \(.failed | length) \(.failed[:3]); longest silence of a download ms: median \(.silences | q(.5)), p99 \(.silences | q(.99)), worst \(.silences | max); idle ones answered in ms: median \(.waits | q(.5)), worst \(.waits | max)"' "$out/crowd-$t.json"
  [ "$(jq '.ok == .wanted' "$out/crowd-$t.json")" = true ] || bad "crowd"
  [ "$(result "n$t" | jq '.ok == .wanted')" = true ] || bad "new clients: $(result "n$t")"
  { x "$S" "cat /srv/acted"; [ -z "$K" ] || x "$K" "cat /srv/acted"; } | sort -u > "$out/acted-$t.txt"
  twice=$(cut -d' ' -f1 "$out/acted-$t.txt" | sort | uniq -d | wc -l)
  new=$(result "n$t" | jq -r .run)
  say "requests acted on by both machines: $twice; new clients: original $(grep -c "^$new-.* server$" "$out/acted-$t.txt" || true), copy $(grep -c "^$new-.* copy" "$out/acted-$t.txt" || true)"
  if [ "$twice" != 0 ]; then
    bad "$twice requests were acted on twice"
    cut -d' ' -f1 "$out/acted-$t.txt" | sort | uniq -d | head -5 | while read -r id; do
      port=$(grep "^$id " "$out/acted-$t.txt" | head -1 | cut -d' ' -f2)
      say "$id, port $port: $(grep -q " $port$" "$out/moved-$t.txt" && echo moved || echo stayed)"
    done
  fi
  [ -z "$K" ] || unsplit 2
done
audit $((rounds * (n + 20))) || failed=$((failed + 1))
[ "$failed" = 0 ] && say "PASS: $trials splits of $n connections" || { say "FAILED: $failed"; exit 1; }
