#!/usr/bin/env python3
"""Runs inside the server's machine, and in the copy of it.

  own.py stop PID < LIST     stop the process, and remember LIST: a client's "address port" a line
  own.py drop PID            it lets go of the connections in LIST and runs on (the original)
  own.py keep PID            it lets go of all the others and runs on (the copy)
  own.py go PID              it runs on, nothing changed (the split was called off)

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

what, pid = sys.argv[1], int(sys.argv[2])
if what == "stop":
    moved = sys.stdin.read()
    with open(LIST, "w") as f: f.write(moved)
    os.kill(pid, signal.SIGSTOP)
    while not stopped(pid): time.sleep(0.001)
else:
    if what != "go":
        moved = {(a, int(p)) for a, p in (line.split() for line in open(LIST))}
        print(let_go(pid, (lambda c: c in moved) if what == "drop" else (lambda c: c not in moved)))
    os.kill(pid, signal.SIGCONT)
