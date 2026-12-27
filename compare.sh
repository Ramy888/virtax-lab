#!/usr/bin/env bash
# What a busy single-threaded server gains from a second processor, and what it gains from being split.
# A shared runner: read the ratios, not the speeds.
set -euo pipefail
. ./lib.sh
seconds=${SECONDS_EACH:-10}
BURN=${BURN:-40000} stage
trap diagnose EXIT
received() { x "$C" "cat /sys/class/net/eth0/statistics/rx_bytes"; }
rate() { local a b t0 t1; a=$(received); t0=$(now); sleep "$seconds"; b=$(received); t1=$(now); R=$(( (b - a) / (t1 - t0) )); say "$1: $R kB/s"; }
set=
for i in 0 1 2 3 4 5 6 7; do
  get "$C" "$i" $((43000 + i)) "$(openssl rand -hex 16)" 4000000000 "$b"
  ((i % 2)) && set="$set, $c . $((43000 + i))"
done
sleep 4
rate "1 processor"; one=$R
vx machine resize "$S" --cpus 2; sleep 3; say "the server sees $(x "$S" nproc) processors"
rate "2 processors"; two=$R
vx machine resize "$S" --cpus 1; sleep 3; say "the server sees $(x "$S" nproc) processors"
rate "1 processor again"; again=$R
split_off copy 10.64.200.1 "{ ${set#, } }"; sleep 3
rate "split in two"; split=$R
awk -v o="$one" -v t="$two" -v a="$again" -v s="$split" 'BEGIN { m = (o + a) / 2; printf "RESULT resize %.2fx, split %.2fx\n", t / m, s / m }'
