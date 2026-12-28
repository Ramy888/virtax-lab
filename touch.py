"""Writes one byte to every 4 KiB page of 256 MiB, by 1 and by 2 processes, whenever /run/go appears: us per page."""
import mmap, os, time
N = 65536; m = mmap.mmap(-1, N * 4096)   # shared, so that the children write the same pages
def go(workers):
    t = time.perf_counter(); kids = []
    for w in range(workers):
        p = os.fork()
        if not p:
            for i in range(w, N, workers): m[i * 4096] = (m[i * 4096] + 1) & 255
            os._exit(0)
        kids.append(p)
    for p in kids: os.waitpid(p, 0)
    return (time.perf_counter() - t) * 1e6 / N
go(1); open("/run/ready", "w").close()
while True:
    while not os.path.exists("/run/go"): time.sleep(0.01)
    n = int(open("/run/go").read()); os.unlink("/run/go")
    with open("/run/r.tmp", "w") as f: f.write(f"{go(n):.2f}")
    os.rename("/run/r.tmp", "/run/r")
