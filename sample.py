#!/usr/bin/env python3
"""sample.py guest|host: twice a second, what the processors did. For finding out what slows a split."""
import os, socket, sys, time
def cpu(): return [int(v) for v in open("/proc/stat").readline().split()[1:9]]
def vm(): return {k: int(v) for k, v in (l.split() for l in open("/proc/vmstat"))}
def procs():
    r = {}
    for p in filter(str.isdigit, os.listdir("/proc")):
        try: s = open(f"/proc/{p}/stat").read()
        except OSError: continue
        n, f = s[s.index("(") + 1:s.rindex(")")], s.rpartition(")")[2].split()
        r[p] = (n, int(f[11]), int(f[12]), int(f[7]), int(f[9]))
    return r
c, v, p, t = cpu(), vm(), procs(), time.time()
while True:
    time.sleep(0.5)
    c2, v2, p2, t2 = cpu(), vm(), procs(), time.time()
    d = [b - a for a, b in zip(c, c2)]; names = "user nice sys idle iowait irq softirq steal".split()
    k = [x for x in ("pgfault", "pgmajfault", "pgpgin", "pgpgout", "thp_split_page", "thp_split_pmd", "compact_stall", "pgmigrate_success") if x in v2]
    top = sorted(((b[1] + b[2] - p.get(i, (0, 0, 0))[1] - p.get(i, (0, 0, 0))[2], i, b[0], b[2] - p.get(i, (0, 0, 0))[2]) for i, b in p2.items()), reverse=True)[:8]
    print(f"{t2:.2f} {t2 - t:.2f}s {socket.gethostname()}", " ".join(f"{n}={x}" for n, x in zip(names, d) if x), "|",
          " ".join(f"{x}={v2[x] - v[x]}" for x in k if v2[x] != v[x]), "|", " ".join(f"{n}/{i}={x}(sys {s})" for x, i, n, s in top if x > 0), flush=True)
    c, v, p, t = c2, v2, p2, t2
