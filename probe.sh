#!/usr/bin/env bash
# Does a copied socket still work? One TLS download; the server is forked in the middle of it,
# the client's tunnel is pointed at the copy, and the original is stopped.
# The client's packets are dropped from before the capture until the switch: had the client taken
# anything the original sent after the capture, it would be ahead of the copy for good.
set -euo pipefail
. ./lib.sh
key=$(openssl rand -hex 16); bytes=$((${MB:-600} * 1048576))
network probe; image
machine client; C=$M; c=$(address "$C")
machine server; S=$M; s=$(address "$S")
say "client $c, server $s"

x "$S" "ip addr add $VIP/32 dev lo; ip link add t0 type ipip remote $c; ip link set t0 mtu 1400 up; ip route add 198.18.0.2/32 dev t0 src $VIP"
x "$C" "ip link add t0 type ipip remote $s; ip link set t0 mtu 1400 up; ip addr add 198.18.0.2/32 dev t0; ip route add $VIP/32 dev t0"
serve "$S" "${BURN:-4000}"
x "$S" "cat /srv/cert.pem" > "$out/cert.pem"; x "$C" "mkdir -p /srv"; put "$C" "$out/cert.pem" /srv/cert.pem
x "$C" "setsid tcpdump -i t0 -s 80 -w /tmp/c.pcap >/dev/null 2>&1 </dev/null & sleep 1"

diagnose() {
  set +e
  for m in "$C" "${K:-$S}"; do [ -n "$m" ] && { echo "== $m"; x "$m" "ip -d addr; ip rule; ip route; ss -tinm; nstat -az | grep -E 'Retrans|Reset|PAWS|InErr'; cat /srv/log 2>/dev/null"; }; done > "$out/probe-state.txt" 2>&1
  x "$C" "pkill tcpdump; sleep 1; true"; vx machine fs read "$C" /tmp/c.pcap --output "$out/probe.pcap"
}
trap diagnose EXIT

get "$C" one 41001 "$key" "$bytes" "$VIP"
sleep 4
x "$C" "ss -tin state established | tail -2"
[ -z "$(x "$C" 'cat /r/one.sha 2>/dev/null || true')" ] || { say "the download ended before the fork: raise MB"; exit 1; }

x "$C" 'nft "add table ip hold; add chain ip hold in { type filter hook prerouting priority -300; }; add chain ip hold out { type filter hook postrouting priority 0; }; add rule ip hold in iifname t0 drop; add rule ip hold out oifname t0 drop"'
held=$(now)
fork "$S" copy 10.64.200.1; K=$M
[ -z "$(x "$C" 'cat /r/one.sha 2>/dev/null || true')" ] || { say "the download ended before the switch: raise MB"; exit 1; }
x "$K" "ip -br addr; ip route; ss -tn"
x "$C" "ip link set t0 type ipip remote 10.64.200.1"
vx machine stop "$S" --wait >/dev/null
x "$C" "nft delete table ip hold"
say "the original is stopped and the copy alone is left; packets were held for $(( $(now) - held )) ms"
check "$C" one "$key" "$bytes" 180
say "PASS: the same TLS connection went on from the copy"
