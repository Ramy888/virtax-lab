# Shared by the experiments. Needs VIRTAX_API and VIRTAX_API_KEY.
VIP=198.18.0.1
out=${OUT:-out}; mkdir -p "$out"
# Bash's own clock: `date +%s%3N` on ubuntu-26.04 (uutils) gave milliseconds that did not belong to their second.
now() { local t=$EPOCHREALTIME; echo $((${t/[.,]/} / 1000)); }
say() { printf '[%(%T)T] %s\n' -1 "$*"; }
x() { local m=$1; shift; vx machine exec "$m" -- sh -c "$*"; }
address() { x "$1" "ip -4 -o addr show dev eth0" | awk '{sub("/.*","",$4); print $4; exit}'; }
put() { vx machine fs write "$1" "$3" --input "$2"; }

network() { NET=$(vx network create --name "$1" --json | jq -r .id); }
image() { IMAGE=$(vx disk from-image docker.io/library/node:24-alpine --name base --json | jq -r .id); vx disk wait "$IMAGE"; }
# machine NAME [create flags]: sets M
machine() {
  local name=$1 disk; shift
  disk=$(vx disk copy "$IMAGE" --name "$name-boot" --json | jq -r .id); vx disk wait "$disk" >/dev/null
  M=$(vx machine create "$disk" --name "$name" --memory 512M --net "eth0=$NET" "$@" --wait --json -- sleep infinity | jq -r .id)
  x "$M" "apk add -q --no-progress iproute2 iproute2-ss nftables tcpdump curl openssl"
}
# fork SOURCE NAME ADDRESS: sets M and the times it took
fork() {
  local t0 t1 t2 point disk copy
  t0=$(now); point=$(vx machine capture "$1" --name "$2-point" --json | jq -r .id); t1=$(now)
  vx point wait "$point" >/dev/null
  disk=$(vx point get "$point" --json | jq -r '.disks[] | select(.name == "boot") | .disk')
  copy=$(vx disk copy "$disk" --name "$2-boot" --json | jq -r .id); vx disk wait "$copy" >/dev/null
  M=$(vx machine create "$copy" --point "$point" --name "$2" --net "eth0=$NET:$3" --wait --json | jq -r .id); t2=$(now)
  say "forked $2 at $3: capture $((t1 - t0)) ms, running after $((t2 - t0)) ms (vx calls included)"
}
serve() { # serve MACHINE BURN
  put "$1" guest/server.js /srv/server.js
  x "$1" "cd /srv && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout key.pem -out cert.pem -days 30 -subj /CN=vip.test -addext subjectAltName=DNS:vip.test 2>/dev/null
    BURN=$2 setsid node server.js >/srv/log 2>&1 </dev/null & sleep 2; ss -ltn | grep -q :443"
}
# get CLIENT TAG LOCALPORT KEY BYTES CONNECT_TO: starts one download, no retries
get() {
  x "$1" "mkdir -p /r; ( { curl -sS --http1.1 --cacert /srv/cert.pem --local-port $3 --resolve vip.test:443:$6 -w '%{stderr}%{num_connects} %{http_code} %{time_total}' https://vip.test/$4/$5 2>/r/$2.meta; echo \$? >/r/$2.rc; } | sha256sum | cut -d' ' -f1 >/r/$2.tmp; mv /r/$2.tmp /r/$2.sha ) >/dev/null 2>&1 </dev/null &"
}
want() { head -c "$2" /dev/zero | openssl enc -aes-128-ctr -K "$1" -iv 00000000000000000000000000000000 | sha256sum | cut -d' ' -f1; }
# check CLIENT TAG KEY BYTES SECONDS: right bytes, curl content, exactly one connection
check() {
  local i got=
  for ((i = 0; i < $5; i++)); do got=$(x "$1" "cat /r/$2.sha 2>/dev/null || true"); [ -n "$got" ] && break; sleep 1; done
  local rc meta; rc=$(x "$1" "cat /r/$2.rc 2>/dev/null || echo none"); meta=$(x "$1" "cat /r/$2.meta 2>/dev/null || true")
  if [ "$got" = "$(want "$3" "$4")" ] && [ "$rc" = 0 ] && [ "${meta%% *}" = 1 ]; then say "ok   $2: SHA-256 matches, curl $rc, meta $meta"
  else say "FAIL $2: sha '${got:-none}', curl $rc, meta $meta"; return 1; fi
}

# stage: a client, a balancer and a busy server. Sets C B S and c b s.
# client -> balancer (its own address, port 443) -> IPIP tunnel -> server or its copy, both holding $VIP.
# The balancer keeps no connection state: two nft sets say which connections are held and which are the copy's.
stage() {
network lab; image
machine client; C=$M; c=$(address "$C")
machine balancer; B=$M; b=$(address "$B")
machine server --most-cpus 2; S=$M; s=$(address "$S")
say "client $c, balancer $b, server $s"

x "$S" "ip addr add $VIP/32 dev lo; ip link add t0 type ipip remote $b; ip link set t0 mtu 1400 up
  sysctl -qw net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.t0.rp_filter=0
  ip rule add from $VIP lookup 100 priority 100; ip route add default dev t0 table 100"
serve "$S" "${BURN:-4000}"
x "$S" "cat /srv/cert.pem" > "$out/cert.pem"; x "$C" "mkdir -p /srv"; put "$C" "$out/cert.pem" /srv/cert.pem

# fwmark_reflect: the reset for a packet goes back down the tunnel the packet came up.
cat > "$out/balancer.nft" <<N
table ip split {
  set held { type ipv4_addr . inet_service; }
  set moved { type ipv4_addr . inet_service; }
  counter parent_refused { }
  counter copy_refused { }
  chain in {
    type filter hook prerouting priority -300; policy accept;
    iifname "eth0" ip daddr $b tcp dport 443 jump steer
  }
  chain steer {
    ip saddr . tcp sport @held drop
    meta mark set 1
    ip saddr . tcp sport @moved meta mark set 2
    ip daddr set $VIP
  }
  chain owner {
    type filter hook forward priority 0; policy accept;
    iifname { "parent", "copy" } ip daddr . tcp dport @held drop
    iifname "parent" ip daddr . tcp dport @moved meta mark set 1 counter name parent_refused reject with tcp reset
    iifname "copy" ip daddr . tcp dport != @moved meta mark set 2 counter name copy_refused reject with tcp reset
    iifname "parent" ip ttl set 41
    iifname "copy" ip ttl set 42
  }
  chain out {
    type filter hook postrouting priority 0; policy accept;
    oifname "eth0" ip saddr $VIP ip saddr set $b
  }
}
N
put "$B" "$out/balancer.nft" /balancer.nft
x "$B" "sysctl -qw net.ipv4.ip_forward=1 net.ipv4.fwmark_reflect=1 net.ipv4.conf.all.rp_filter=0
  ip link add parent type ipip remote $s; ip link set parent mtu 1400 up
  ip rule add fwmark 1 lookup 101; ip route add default dev parent table 101; ip rule add fwmark 2 lookup 102
  sysctl -qw net.ipv4.conf.parent.rp_filter=0 net.ipv4.conf.eth0.rp_filter=0; nft -f /balancer.nft"
x "$C" "setsid tcpdump -i eth0 -s 80 -w /tmp/c.pcap tcp port 443 >/dev/null 2>&1 </dev/null & sleep 1"
}
K=
diagnose() {
  set +e
  for m in "$C" "$B" "$S" "$K"; do [ -n "$m" ] && { echo "== $m"; x "$m" "ip -d -s addr; ip rule; ip route show table all; nft list ruleset; ss -tinm; nstat -az | grep -E 'Retrans|Reset|PAWS|InErr'; cat /srv/log 2>/dev/null"; }; done > "$out/state.txt" 2>&1
  x "$C" "pkill tcpdump; sleep 1; true"; vx machine fs read "$C" /tmp/c.pcap --output "$out/client.pcap"
}
# split_off NAME ADDRESS SET: forks the server into K and gives it the connections of SET
split_off() {
  local held
  x "$B" "ip link add copy type ipip remote $2; ip link set copy mtu 1400 up; sysctl -qw net.ipv4.conf.copy.rp_filter=0; ip route replace default dev copy table 102"
  held=$(now); x "$B" "nft 'add element ip split held $3'"
  fork "$S" "$1" "$2"; K=$M
  # One transaction: at no instant do both, or neither, own a connection.
  x "$B" "nft 'add element ip split moved $3; flush set ip split held'"
  say "connections held for $(( $(now) - held )) ms"
}
