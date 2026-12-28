#!/usr/bin/env python3
"""Runs all the time beside the server, so that a copy of the machine is born with it already running:
own.py PID. Takes one command at a time from /run/own.in and answers in /run/own.out:

  stop     stop the process
  drop     it lets go of the connections in /run/moved, a client's "address port" a line, and
           runs on (the original)
  keep     it lets go of all the others and runs on (the copy)
  go       it runs on, nothing changed (the split was called off)
  busy     how much of a processor its main thread has used since this was last asked, in percent

A copied machine has every socket of the original, with whatever clients had sent and the server had
not read yet: a request read in both would be acted on in both. So the process is stopped before the
copy is made, and in each of the two the connections that are the other's are destroyed, unread bytes
and all, before it runs again. A reset would not do: Linux still hands a program what arrived before it.
"""
import ctypes, os, signal, socket, sys, time

LIST = "/run/moved"
libc = ctypes.CDLL(None, use_errno=True)
PIDFD_GETFD = 438

def stopped(pid):
    for t in os.listdir(f"/proc/{pid}/task"):
        if open(f"/proc/{pid}/task/{t}/stat").read().rpartition(")")[2].split()[0] != "T": return False
    return True

def let_go(pid, unwanted):
    handle, n = os.pidfd_open(pid), 0
    for fd in os.listdir(f"/proc/{pid}/fd"):
        try:
            if not os.readlink(f"/proc/{pid}/fd/{fd}").startswith("socket:"): continue
        except FileNotFoundError: continue
        mine = libc.syscall(PIDFD_GETFD, handle, int(fd), 0)
        if mine < 0: raise OSError(ctypes.get_errno(), "pidfd_getfd")
        with socket.socket(fileno=mine) as s:
            if s.family != socket.AF_INET or s.type != socket.SOCK_STREAM: continue
            try: peer, local = s.getpeername(), s.getsockname()
            except OSError: continue
            if local[1] != 443 or not unwanted(peer): continue
            # Connecting to AF_UNSPEC takes a TCP socket apart and empties its queues, in every process that has it.
            if libc.connect(mine, bytes(16), 16): raise OSError(ctypes.get_errno(), "disconnect")
            n += 1
    return n

last = None
def busy(pid):
    global last
    fields = open(f"/proc/{pid}/task/{pid}/stat").read().rpartition(")")[2].split()
    now = (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK"), time.monotonic()
    before, last = last or (now[0], now[1] - 1), now
    return str(round(100 * (now[0] - before[0]) / (now[1] - before[1])))

def do(what, pid):
    if what == "busy": return busy(pid)
    if what == "stop":
        os.kill(pid, signal.SIGSTOP)
        while not stopped(pid): time.sleep(0.001)
        return "stopped"
    n = 0
    if what != "go":
        moved = {(a, int(p)) for a, p in (line.split() for line in open(LIST))}
        n = let_go(pid, {"drop": lambda c: c in moved, "keep": lambda c: c not in moved}[what])
    os.kill(pid, signal.SIGCONT)
    return str(n)

if __name__ == "__main__":
    for end in ("in", "out"): os.mkfifo(f"/run/own.{end}")
    while True:
        what = open("/run/own.in").read().strip()
        try: answer = do(what, int(sys.argv[1]))
        except Exception as e: answer = f"error: {what}: {e!r}"
        with open("/run/own.out", "w") as out: out.write(answer + "\n")
