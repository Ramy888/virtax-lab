#!/usr/bin/env python3
"""Runs all the time beside the server, so that a copy of the machine is born with it already running:
own.py PID. Takes one command at a time from /run/own.in and answers in /run/own.out:

  stop     stop the process, between two requests
  drop     it lets go of the connections in /run/moved, a client's "address port" a line, and
           runs on (the original)
  keep     it lets go of all the others and runs on (the copy)
  go       it runs on, nothing changed (the split was called off)
  busy     how much of a processor its main thread has used since this was last asked, in percent

A copied machine has every socket of the original, with whatever clients had sent and the server had
not read yet: a request read in both would be acted on in both. So the process is stopped before the
copy is made, and in each of the two the connections that are the other's are destroyed, unread bytes
and all, before it runs again. A reset would not do: Linux still hands a program what arrived before it.
For the same reason it is noted whose each connection is when the process is stopped, and the copy is
born knowing it: one that is reset or times out after that no longer says, and still has its unread bytes.
"""
import ctypes, os, signal, socket, struct, sys, time

LIST = "/run/moved"
libc = ctypes.CDLL(None, use_errno=True)
PIDFD_GETFD, TCP_CLOSE = 438, 7

SEIZE, INTERRUPT, SYSCALL, DETACH, SYSCALL_INFO = 0x4206, 0x4207, 24, 17, 0x420e
TRACESYSGOOD, WALL = 1, 0x40000000
READS, WAITS = {0, 19, 45, 47}, {232, 281, 441} # x86-64: read, readv, recvfrom, recvmsg; epoll_wait, _pwait, _pwait2

libc.ptrace.argtypes = [ctypes.c_long, ctypes.c_long, ctypes.c_void_p, ctypes.c_void_p]
libc.ptrace.restype = ctypes.c_long
def ptrace(what, pid, address=0, data=0):
    if libc.ptrace(what, pid, address, data) < 0: raise OSError(ctypes.get_errno(), f"ptrace {what:#x}")

def between_requests(pid):
    """Is it about to read from a socket, or to wait for one? Then whatever it read before, it has dealt with."""
    info = ctypes.create_string_buffer(88)
    ptrace(SYSCALL_INFO, pid, len(info), ctypes.addressof(info))
    if info.raw[0] != 1: return False # not the start of a system call
    call, fd = struct.unpack_from("QQ", info.raw, 24)
    return call in WAITS or call in READS and os.readlink(f"/proc/{pid}/fd/{fd}").startswith("socket:")

def stop(pid):
    """Stops the main thread, the one that serves, at the next such moment. The tracing is part of what is
    copied, so in both machines it is this program that lets it run on."""
    ptrace(SEIZE, pid, 0, TRACESYSGOOD)
    try:
        ptrace(INTERRUPT, pid)
        while True:
            _, status = os.waitpid(pid, WALL)
            if not os.WIFSTOPPED(status): raise ChildProcessError("the server ended")
            signal_, event = os.WSTOPSIG(status), status >> 16
            if signal_ == signal.SIGTRAP | 0x80 and between_requests(pid): return
            # Its own signals are passed on; the stops that are only ours are not.
            ptrace(SYSCALL, pid, 0, 0 if event or signal_ & 0x7f == signal.SIGTRAP else signal_)
    except BaseException:
        ptrace(DETACH, pid); raise

def sockets(pid):
    handle = os.pidfd_open(pid)
    try:
        for fd in os.listdir(f"/proc/{pid}/fd"):
            try:
                if not os.readlink(f"/proc/{pid}/fd/{fd}").startswith("socket:"): continue
            except FileNotFoundError: continue
            mine = libc.syscall(PIDFD_GETFD, handle, int(fd), 0)
            if mine < 0: raise OSError(ctypes.get_errno(), "pidfd_getfd")
            with socket.socket(fileno=mine) as s:
                if s.family == socket.AF_INET and s.type == socket.SOCK_STREAM: yield fd, s
    finally: os.close(handle)

def clients(pid):
    found = {}
    for fd, s in sockets(pid):
        try: peer, local = s.getpeername(), s.getsockname()
        except OSError:
            # Already over, but perhaps with a request in it: nobody's that moved, so the original's.
            if s.getsockopt(socket.IPPROTO_TCP, socket.TCP_INFO, 1)[0] == TCP_CLOSE: found[fd] = None
            continue
        if local[1] == 443: found[fd] = peer
    return found

def let_go(pid, unwanted):
    n = 0
    for fd, s in sockets(pid):
        if fd not in client or not unwanted(client[fd]): continue
        # Connecting to AF_UNSPEC takes a TCP socket apart and empties its queues, in every process that has it.
        if libc.connect(s.fileno(), bytes(16), 16): raise OSError(ctypes.get_errno(), "disconnect")
        n += 1
    return n

client = {} # the server's file descriptor -> the client's address and port, as of the last stop
last = None
def busy(pid):
    global last
    fields = open(f"/proc/{pid}/task/{pid}/stat").read().rpartition(")")[2].split()
    now = (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK"), time.monotonic()
    before, last = last or (now[0], now[1] - 1), now
    return str(round(100 * (now[0] - before[0]) / (now[1] - before[1])))

def do(what, pid):
    global client
    if what == "busy": return busy(pid)
    if what == "stop":
        stop(pid)
        client = clients(pid)
        return "stopped"
    n = 0
    if what != "go":
        moved = {(a, int(p)) for a, p in (line.split() for line in open(LIST))}
        n = let_go(pid, {"drop": lambda c: c in moved, "keep": lambda c: c not in moved}[what])
    ptrace(DETACH, pid)
    return str(n)

if __name__ == "__main__":
    for end in ("in", "out"): os.mkfifo(f"/run/own.{end}")
    while True:
        what = open("/run/own.in").read().strip()
        try: answer = do(what, int(sys.argv[1]))
        except Exception as e: answer = f"error: {what}: {e!r}"
        with open("/run/own.out", "w") as out: out.write(answer + "\n")
