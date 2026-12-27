#!/usr/bin/env bash
# One busy server becomes two, and its open TLS connections are divided between them, again and again.
set -euo pipefail
. ./lib.sh
trials=${TRIALS:-5} streams=${STREAMS:-8} bytes=$((${MB:-60} * 1048576))
stage
trap diagnose EXIT
# The control: nobody holds packets and nobody checks who owns a connection. This must fail.
if [ -n "${CONTROL:-}" ]; then
  x "$B" "nft 'flush chain ip split owner; add rule ip split owner iifname parent ip ttl set 41; add rule ip split owner iifname copy ip ttl set 42; flush chain ip split steer; add rule ip split steer meta mark set 1; add rule ip split steer ip saddr . tcp sport @moved meta mark set 2; add rule ip split steer ip daddr set $VIP'"
  say "control: ownership is not enforced"
fi

failed=0
for ((t = 1; t <= trials; t++)); do
  say "--- split $t"
  base=$((42000 + t * 100)); keys=(); set=
  for ((i = 0; i < streams; i++)); do
    keys[i]=$(openssl rand -hex 16); get "$C" "$t-$i" $((base + i)) "${keys[i]}" "$bytes" "$b"
    ((i % 2)) && set="$set, $c . $((base + i))"
  done
  set="{ ${set#, } }"; sleep 4
  before=$(x "$S" "ss -Htn state established sport = :443 | wc -l")
  split_off "copy-$t" "10.64.200.$t" "$set"
  say "$before connections were open, $((streams / 2)) moved"
  sleep 3
  say "open now: original $(x "$S" "ss -Htn state established sport = :443 | wc -l"), copy $(x "$K" "ss -Htn state established sport = :443 | wc -l")"
  for ((i = 0; i < streams; i++)); do check "$C" "$t-$i" "${keys[i]}" "$bytes" "${WAIT:-60}" || failed=$((failed + 1)); done
  x "$B" "nft list counters table ip split | grep packets; ip link del copy; nft flush set ip split moved"
  vx machine stop "$K" --force --wait >/dev/null; vx machine remove "$K" --disks all >/dev/null; K=
  [ "$failed" = 0 ] || break
done

# What the client's own capture says: one SYN per connection, no reset, and no packet from
# the original (TTL 41) after the first from the copy (TTL 42).
x "$C" "pkill tcpdump; sleep 1; tcpdump -nn -v -r /tmp/c.pcap 2>/dev/null" > "$out/client.txt"
awk -v b="$b" '
  /^[0-9:.]+ IP/ { ttl = $0; sub(/.*ttl /, "", ttl); sub(/,.*/, "", ttl); next }
  / > / { from = $1; to = $3; sub(/:$/, "", to); flags = $0; sub(/.*Flags \[/, "", flags); sub(/\].*/, "", flags)
    if (index(from, b ".443") == 1) { packets++
      if (flags ~ /R/) reset++
      if (ttl == 42) { copy++; seen[to] = 1 } else if (ttl == 41) { if (to in seen) late++ } else other++ }
    else if (flags == "S") syn[from]++ }
  END { for (k in syn) { n++; if (syn[k] > 1) again++ }
    for (k in seen) moved++
    printf "capture: %d connections, %d opened twice, %d moved, %d packets from the balancer (%d from copies), %d resets, %d late packets from the original, %d of unknown origin\n", n, again, moved, packets, copy, reset, late, other
    exit (n == 0 || again || reset || late || other) }' "$out/client.txt" || failed=$((failed + 1))
rm -f "$out/client.txt"
[ "$failed" = 0 ] && say "PASS: $trials splits" || { say "FAILED: $failed"; exit 1; }
