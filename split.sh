#!/usr/bin/env bash
# One busy server becomes two, and its open TLS connections are divided between them, again and again.
# The client is curl, and `openssl enc` says what the right bytes are.
set -euo pipefail
. ./lib.sh
trials=${TRIALS:-5} streams=${STREAMS:-8} bytes=$((${MB:-60} * 1048576))
stage
trap diagnose EXIT

failed=0
for ((t = 1; t <= trials; t++)); do
  say "--- split $t"
  base=$((42000 + t * 100)); keys=()
  for ((i = 0; i < streams; i++)); do keys[i]=$(openssl rand -hex 16); get "$C" "$t-$i" $((base + i)) "${keys[i]}" "$bytes" "$b"; done
  sleep 3
  split_off 2 "copy-$t" "10.64.200.$t"
  say "open now: original $(connections "$S"), copy $(connections "$K")"
  for ((i = 0; i < streams; i++)); do check "$C" "$t-$i" "${keys[i]}" "$bytes" "${WAIT:-60}" || failed=$((failed + 1)); done
  x "$B" "nft list counters table ip split | grep packets"
  unsplit 2
  [ "$failed" = 0 ] || break
done
audit $((trials * streams)) || failed=$((failed + 1))
[ "$failed" = 0 ] && say "PASS: $trials splits" || { say "FAILED: $failed"; exit 1; }
