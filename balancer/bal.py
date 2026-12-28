#!/usr/bin/env python3
"""Runs in the balancer machine. nftables carries the traffic; this only changes its sets, one transaction at a time.

  bal.py setup ADDRESS VIP BACKEND     serve ADDRESS:443 from backend 1
  bal.py add N BACKEND                 a tunnel to backend N, with no connections yet
  bal.py drain FROM                    let nothing new be asked of FROM: data to it is dropped, for the
                                       clients' TCP to send again, and what only acknowledges passes
  bal.py hold FROM                     hold half of FROM's connections, both ways
  bal.py commit N 1,2                  the held connections are N's; new ones are spread over 1,2
  bal.py release                       call it off: nothing is held or drained any more
  bal.py retire                        make every backend's duplicate sockets speak, so that they are reset
  bal.py remove N 1                    forget backend N; new connections are spread over 1
  bal.py unsafe                        for the control experiment: enforce nothing
"""
import json, os, random, socket, struct, subprocess, sys, time

T = "ip split"
IN, OUT = "ip saddr . tcp sport", "ip daddr . tcp dport"

def run(*a): subprocess.run(a, check=True)
def nft(text): subprocess.run(["nft", "-f", "-"], input=text, text=True, check=True)

def elements(name, kind="set"):
    found = json.loads(subprocess.run(["nft", "-j", "list", kind, "ip", "split", name], capture_output=True, text=True, check=True).stdout)
    for item in found["nftables"]:
        for e in item.get(kind, {}).get("elem", []):
            key, value = e if kind == "map" else (e, None)
            if "elem" in key: key = key["elem"]["val"]
            yield tuple(key["concat"]), value

def keys(conns): return ", ".join(f"{a} . {p}" for a, p in conns)
def fresh(backends):
    ids = [int(b) for b in backends.split(",")]
    spread = ", ".join(f"{i} : {b}" for i, b in enumerate(ids))
    return f"flush chain {T} fresh\nadd rule {T} fresh meta mark set numgen inc mod {len(ids)} map {{ {spread} }}\n"

def tunnel(n, address):
    dev = f"b{n}"
    run("ip", "link", "add", dev, "type", "ipip", "remote", address)
    run("ip", "link", "set", dev, "mtu", "1400", "up")
    run("sysctl", "-qw", f"net.ipv4.conf.{dev}.rp_filter=0")
    run("ip", "route", "replace", "default", "dev", dev, "table", str(100 + n))
    run("ip", "rule", "add", "fwmark", str(n), "lookup", str(100 + n))
    # A backend may speak only on its own connections. Anything else is answered with a reset, made by
    # the kernel from the packet itself, so its sequence number is exactly right; fwmark_reflect sends
    # it back down the tunnel the packet came up.
    nft(f"""add counter {T} refused{n}
add chain {T} from{n}
add rule {T} from{n} {OUT} @held drop
add rule {T} from{n} meta mark set {OUT} map @owner
add rule {T} from{n} meta mark != {n} meta mark set {n} counter name refused{n} reject with tcp reset
add rule {T} from{n} tcp flags & (fin | rst) != 0 add @closed {{ {OUT} }}
add rule {T} from{n} ip ttl set {40 + n}
add element {T} tunnels {{ "{dev}" : jump from{n} }}
""")

def setup(address, vip, backend):
    run("sysctl", "-qw", "net.ipv4.ip_forward=1", "net.ipv4.fwmark_reflect=1", "net.ipv4.conf.all.rp_filter=0", "net.ipv4.conf.eth0.rp_filter=0")
    nft(f"""table {T} {{
  map owner {{ type ipv4_addr . inet_service : mark; size 262144; flags dynamic,timeout; timeout 1h; }}
  set closed {{ type ipv4_addr . inet_service; size 262144; flags dynamic,timeout; timeout 1h; }}
  set draining {{ type mark; }}
  set held {{ type ipv4_addr . inet_service; }}
  map tunnels {{ type ifname : verdict; }}
  chain fresh {{ meta mark set 1; }}
  chain data {{ {"; ".join(f"tcp doff {d} ip length > {20 + 4 * d} drop" for d in range(5, 16))}; }}
  chain steer {{
    {IN} @held drop
    meta mark set {IN} map @owner
    tcp flags & (fin | syn | rst | ack) == syn delete @closed {{ {IN} }}
    meta mark 0 tcp flags & (fin | syn | rst | ack) == syn jump fresh
    meta mark 0 drop
    meta mark @draining jump data
    update @owner {{ {IN} : meta mark }}
    tcp flags & (fin | rst) != 0 add @closed {{ {IN} }}
    ip daddr set {vip}
  }}
  chain in {{ type filter hook prerouting priority -300; policy accept; iifname "eth0" ip daddr {address} tcp dport 443 jump steer; }}
  chain owned {{ type filter hook forward priority 0; policy accept; iifname vmap @tunnels; }}
  chain out {{ type filter hook postrouting priority 0; policy accept; oifname "eth0" ip saddr {vip} ip saddr set {address}; }}
}}
""")
    os.makedirs("/run/bal", exist_ok=True); open("/run/bal/vip", "w").write(vip)
    tunnel(1, backend)

def drain(source): nft(f"add element {T} draining {{ {source} }}\n")

def hold(source):
    closed = {k for k, _ in elements("closed")}
    mine = sorted(k for k, owner in elements("owner", "map") if owner == int(source) and k not in closed)
    half = mine[1::2]
    if not half: sys.exit("nothing to move")
    nft(f"add element {T} held {{ {keys(half)} }}\n")
    print(len(half), "of", len(mine))

RELEASE = f"flush set {T} held\nflush set {T} draining\n"

def commit(n, backends):
    held = [k for k, _ in elements("held")]
    timeout = "timeout 1h"
    moved = ", ".join(f"{a} . {p} {timeout} : {n}" for a, p in held)
    # One transaction: at no instant do two backends, or none, own a connection.
    nft(f"delete element {T} owner {{ {keys(held)} }}\nadd element {T} owner {{ {moved} }}\n"
        + RELEASE + fresh(backends))

def retire(rounds="4"):
    """A duplicate socket is reset when it speaks. One that is idle is made to speak: a segment far
    outside its window has to be answered with an ACK, whatever its sequence numbers are. Said more
    than once, as a copy that has just started may not hear the first, and Linux answers a socket's
    stray segments at most twice a second."""
    vip = socket.inet_aton(open("/run/bal/vip").read())
    for again in range(int(rounds)):
        if again: time.sleep(0.6)
        owners = list(elements("owner", "map"))
        for dev in (d for d in os.listdir("/sys/class/net") if d[0] == "b" and d[1:].isdigit()):
            with socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW) as s:
                s.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, dev.encode())
                for (client, port), owner in owners:
                    if owner != int(dev[1:]): s.sendto(stray(socket.inet_aton(client), port, vip), (socket.inet_ntoa(vip), 0))

def stray(source, port, vip):
    tcp = struct.pack("!HHIIBBHHH", port, 443, random.getrandbits(32), random.getrandbits(32), 5 << 4, 0x10, 512, 0, 0)
    total = sum(struct.unpack("!16H", source + vip + struct.pack("!BBH", 0, 6, len(tcp)) + tcp))
    total = (total & 0xffff) + (total >> 16); total = (total & 0xffff) + (total >> 16)
    tcp = tcp[:16] + struct.pack("!H", ~total & 0xffff) + tcp[18:]
    return struct.pack("!BBHHHBBH4s4s", 0x45, 0, 40, 0, 0, 64, 6, 0, source, vip) + tcp

def remove(n, backends):
    gone = [k for k, owner in elements("owner", "map") if owner == int(n)]
    text = fresh(backends) + f'delete element {T} tunnels {{ "b{n}" }}\n'
    if gone: text += f"delete element {T} owner {{ {keys(gone)} }}\n"
    nft(text + f"flush chain {T} from{n}\ndelete chain {T} from{n}\ndelete counter {T} refused{n}\n")
    run("ip", "rule", "del", "fwmark", n, "lookup", str(100 + int(n))); run("ip", "link", "del", f"b{n}")

def unsafe():
    nft("".join(f"flush chain {T} from{n}\nadd rule {T} from{n} ip ttl set {40 + n}\n" for n in (1, 2))
        + f"flush chain {T} data\n")

if __name__ == "__main__":
    name, args = sys.argv[1], sys.argv[2:]
    {"setup": setup, "add": lambda n, a: tunnel(int(n), a), "drain": drain, "hold": hold, "commit": commit, "retire": retire,
     "release": lambda: nft(RELEASE), "remove": remove, "unsafe": unsafe}[name](*args)
