#!/usr/bin/env bash
# crowd.sh N: N connections at once (60% downloads, 20% uploads, 20% idle), split in the middle, then
# the idle ones ask again and new clients arrive. Every byte is checked, nobody may reconnect, and no
# request may be acted on by both machines. Round 0 has no split: how long clients wait anyway.
set -euo pipefail
. ./lib.sh
n=${1:-100} trials=${TRIALS:-2}
up=$((n / 5)) idle=$((n / 5)); down=$((n - up - idle))
size=$((${TOTAL_MB:-900} * 1048576 / (down + up)))
stage
trap diagnose EXIT
put "$C" guest/client.js /srv/client.js
put "$S" sample.py /srv/sample.py; x "$S" "setsid python3 /srv/sample.py guest >/run/sample 2>&1 </dev/null & true"
sudo python3 sample.py host > "$out/host.txt" 2>&1 & sampler=$!
lscpu > "$out/cpu.txt"
trap 'sudo pkill -P $sampler; sudo rm -f "$out"/perf-*.data; x "$S" "cat /run/sample" > "$out/guest-server.txt"; x "$S" "cat /run/node" > "$out/node-server.txt"; x "$S" "cat /run/profile" > "$out/profile.txt"; diagnose' EXIT

failed=0 rounds=0
bad() { say "FAIL $*"; failed=$((failed + 1)); }
for ((t = 0; t <= trials; t++)); do
  say "$(now) --- round $t of $n connections: $down down, $up up, $idle idle, $size bytes each"
  x "$S" ": >/srv/acted"
  rounds=$((rounds + 1))
  pid=$(crowd "$down" "$up" "$idle" "$size" "r$t")
  until_json "r$t" ".open == $n" 60 || { bad "only $(result "r$t" | jq -c '{open, failed: .failed[:3]}') opened"; break; }
  sleep "${BEFORE:-2}"
  x "$S" "kill -USR2 \$(cat /srv/pid)"
  if [ "$t" != 0 ] && [ -n "${CAPTURE_ONLY:-}" ]; then
    say "captures only"; [ -n "${NOTHING:-}" ] || warm "$S"; say "captures made"
  elif [ "$t" != 0 ]; then
    split_off 2 "copy-$t" "10.64.200.$t" || { bad "no split"; break; }
    say "$(now) split done"; so=$(connections "$S"); ko=$(connections "$K"); done=$(result "r$t" | jq .ok)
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
  [ "$twice" = 0 ] || bad "$twice requests were acted on twice"
  [ -z "$K" ] || { x "$K" "cat /run/sample" > "$out/guest-copy-$t.txt"; unsplit 2; }
  [ "$failed" = 0 ] || break
done
shopt -s nullglob
for f in "$out"/perf-*.data; do
  { sudo perf report -i "$f" --no-children -g none --sort comm,dso,symbol --stdio 2>/dev/null | grep -v '^#' | head -60 > "$f.txt"; } || true
  { sudo perf report -i "$f" --no-children -g caller,0.5,callee --max-stack 16 --sort symbol --stdio 2>/dev/null | grep -v '^#' | head -500 > "$f.graph.txt"; } || true
  sudo rm -f "$f"
done
audit $((rounds * (n + 20))) || failed=$((failed + 1))
[ "$failed" = 0 ] && say "PASS: $trials splits of $n connections" || { say "FAILED: $failed"; exit 1; }
