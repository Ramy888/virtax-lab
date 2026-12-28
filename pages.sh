#!/usr/bin/env bash
# What the first write to a page costs after a capture, on this host.
set -euo pipefail
. ./lib.sh
lscpu | grep -E 'Model name|Hypervisor|Virtualization'
network pages; image
MEMORY=1G machine m --most-cpus 2; x "$M" "apk add -q --no-progress python3"; put "$M" touch.py /touch.py
x "$M" "setsid python3 /touch.py >/run/log 2>&1 </dev/null & while [ ! -e /run/ready ]; do sleep 0.1; done; nproc"
write() { x "$M" "rm -f /run/r; echo $1 > /run/go.tmp; mv /run/go.tmp /run/go; while [ ! -e /run/r ]; do sleep 0.02; done; cat /run/r"; }
for i in 1 2 3; do for w in 1 2; do
  before=$(write $w)
  p=$(vx machine capture "$M" --name "p$i$w" --json | jq -r .id); vx point wait "$p" >/dev/null 2>&1
  say "RESULT $w writer(s), us per page: before a capture $before, first write after it $(write $w), second write $(write $w)"
done; done
