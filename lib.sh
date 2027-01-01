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
  M=$(vx machine create "$disk" --name "$name" --memory "${MEMORY:-512M}" --net "eth0=$NET" "$@" --wait --json -- sleep infinity | jq -r .id)
  x "$M" "apk add -q --no-progress iproute2 iproute2-ss nftables tcpdump curl openssl"
}
# fork SOURCE NAME ADDRESS: sets M, and says where the time went
fork() {
  local t=() point disk copy
  t+=("$(now)"); point=$(vx machine capture "$1" --name "$2-point" --json | jq -r .id)
  t+=("$(now)"); vx point wait "$point" >/dev/null 2>&1
  t+=("$(now)"); disk=$(vx point get "$point" --json | jq -r '.disks[] | select(.name == "boot") | .disk')
  copy=$(vx disk copy "$disk" --name "$2-boot" --json | jq -r .id); vx disk wait "$copy" >/dev/null 2>&1
  t+=("$(now)"); M=$(vx machine create "$copy" --point "$point" --name "$2" --net "eth0=$NET:$3" --wait --json 2>/dev/null | jq -r .id)
  t+=("$(now)"); say "fork ms: capture $((t[1] - t[0])), point ready $((t[2] - t[1])), disk copy $((t[3] - t[2])), start $((t[4] - t[3]))"
  [ -n "$M" ]
}
serve() { # serve MACHINE BURN
  put "$1" guest/server.js /srv/server.js; put "$1" guest/own.py /srv/own.py; x "$1" "apk add -q --no-progress python3"
  x "$1" "cd /srv && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout key.pem -out cert.pem -days 30 -subj /CN=vip.test -addext subjectAltName=DNS:vip.test 2>/dev/null
    ulimit -n 65536; BURN=$2 THINK=${THINK:-0} setsid node server.js >/srv/log 2>&1 </dev/null & sleep 2; pidof node > /srv/pid; ss -ltn | grep -q :443"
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
# client -> balancer (its own address, port 443) -> IPIP tunnel -> server or a copy of it, all holding $VIP.
# The server's retransmissions are kept close together, as they are what ends a client's wait after a
# split, and its receive buffers small, as what is in them is what it has to catch up with then.
stage() {
  network lab; image
  MEMORY=1G machine client; C=$M; c=$(address "$C")
  machine balancer; B=$M; b=$(address "$B"); x "$B" "apk add -q --no-progress python3"
  MEMORY=1G machine server --most-cpus 2; S=$M; s=$(address "$S")
  say "client $c, balancer $b, server $s"
  x "$S" "ip addr add $VIP/32 dev lo; ip link add t0 type ipip remote $b; ip link set t0 mtu 1400 up
    sysctl -qw net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.t0.rp_filter=0 net.core.somaxconn=4096 net.ipv4.tcp_max_syn_backlog=4096
    sysctl -qw net.ipv4.tcp_rto_max_ms=1000 net.ipv4.tcp_rmem='4096 65536 131072'
    ip rule add from $VIP lookup 100 priority 100; ip route add default dev t0 table 100"
  serve "$S" "${BURN:-4000}"
  x "$S" "cat /srv/cert.pem" > "$out/cert.pem"; x "$C" "mkdir -p /srv"; put "$C" "$out/cert.pem" /srv/cert.pem
  put "$B" balancer/bal.py /bal.py
  x "$B" "setsid python3 /bal.py serve >/bal.log 2>&1 </dev/null & while [ ! -p /run/bal.out ]; do sleep 0.1; done"; bal setup "$b" "$VIP" "$s"
  x "$S" "setsid python3 /srv/own.py \$(cat /srv/pid) >/srv/own.log 2>&1 </dev/null & while [ ! -p /run/own.out ]; do sleep 0.1; done"
  # The first save is of all the memory there is, and slows the server down: it is made before it is busy.
  warm "$S"
  x "$C" "setsid tcpdump -i eth0 -B 32768 -s 80 -w /tmp/c.pcap tcp port 443 >/dev/null 2>/tmp/c.err </dev/null & sleep 1"
}
# Both helpers stay running, and are asked over a pair of pipes: starting Python takes longer than a fork.
ask() { local a; a=$(x "$1" "echo '$3' > /run/$2.in; cat /run/$2.out"); case $a in error*|"") say "$2: $a" >&2; return 1 ;; esac; echo "$a"; }
bal() { ask "$B" bal "$*"; }
own() { ask "$1" own "$2"; }
K= WARM=() missed=0
diagnose() {
  set +e
  for m in "$C" "$B" "$S" "$K"; do [ -n "$m" ] && { echo "== $m"; x "$m" "ip -d -s addr; ip rule; ip route show table all; nft list ruleset | cut -c1-400 | head -150; ss -tinm | head -200; nstat -az | grep -E 'Retrans|Reset|PAWS|InErr|Overflow|Drop'; free -m; cat /srv/log /tmp/c.err 2>/dev/null"; }; done > "$out/state.txt" 2>&1
  x "$C" "pkill tcpdump; true"
}
# warm MACHINE: a point taken for nothing but its memory being saved, so that later ones only have what
# changed since to save. Never under load: every page written after a capture is copied first, and with
# 1,000 busy connections that alone, without any split, kept downloads waiting for 6-10 s.
warm() { local p; p=$(vx machine capture "$1" --name "warm-$(now)" --json | jq -r .id); vx point wait "$p" >/dev/null 2>&1; WARM+=("$p"); }
# split_off N NAME ADDRESS: forks the server, and gives the copy half of its connections.
# The server is stopped from just before the capture until the copy has its half, so that until then
# everything can still be called off.
split_off() {
  local t=() kept=- dropped=-
  bal add "$1" "$3" >/dev/null
  t+=("$(now)"); bal hold 1 > "$out/moved.txt"
  if [ -n "${CONTROL:-}" ]; then bal unsafe >/dev/null; say "control: nothing is held and ownership is not enforced"; fi
  t+=("$(now)")
  if [ -z "${NO_OWN:-}" ]; then vx machine exec "$S" --input -- sh -c 'cat > /run/moved' < "$out/moved.txt"; own "$S" stop >/dev/null; fi
  t+=("$(now)")
  if ! fork "$S" "$2" "$3"; then own "$S" go; bal release; return 1; fi
  K=$M
  t+=("$(now)"); [ -n "${NO_OWN:-}" ] || kept=$(own "$K" keep)
  t+=("$(now)"); bal commit "$1" "1,$1" >/dev/null
  t+=("$(now)"); [ -n "${NO_OWN:-}" ] || dropped=$(own "$S" drop)
  t+=("$(now)")
  say "moved $(wc -l < "$out/moved.txt") connections: held $((t[5] - t[0])) ms, server stopped $((t[6] - t[1])) ms; the copy let go of $kept, the original of $dropped"
  # Any the original still had but did not let go of: it could act on what it had not read of those.
  [ "$dropped" = - ] || missed=$(($(wc -l < "$out/moved.txt") - dropped))
  say "step ms: hold $((t[1] - t[0])), stop $((t[2] - t[1])), fork $((t[3] - t[2])), copy lets go $((t[4] - t[3])), commit $((t[5] - t[4])), original lets go $((t[6] - t[5]))"
  for p in "${WARM[@]}"; do vx point remove "$p" >/dev/null 2>&1 || true; done; WARM=()
}
# watch_and_split N NAME ADDRESS [SECONDS]: splits the server once its one thread has been busy for three
# seconds in a row. Fails if that has not happened within SECONDS.
watch_and_split() {
  local i high=0 load trace=
  own "$S" busy >/dev/null
  for ((i = 0; i < ${4:-60}; i++)); do
    sleep 1; load=$(own "$S" busy); trace="$trace $load"
    if [ "$load" -ge "${BUSY:-90}" ]; then high=$((high + 1)); else high=0; fi
    if [ $high = 3 ]; then say "busy %, each second:$trace: splitting"; split_off "$1" "$2" "$3"; return; fi
  done
  say "busy %, each second:$trace: not split"; return 1
}
unsplit() { # unsplit N: forgets the copy, once its connections have ended
  bal remove "$1" 1 >/dev/null
  vx machine stop "$K" --force --wait >/dev/null; vx machine remove "$K" --disks all >/dev/null; K=
}
connections() { x "$1" "ss -Htn state established sport = :443 | wc -l"; }
crowd() { x "$C" "cd /srv; ulimit -n 65536; setsid node client.js $b $1 $2 $3 $4 /srv/$5 >/srv/$5.log 2>&1 </dev/null & echo \$!"; }
result() { x "$C" "cat /srv/$1 2>/dev/null || echo '{}'"; }
until_json() { local i; for ((i = 0; i < $3; i++)); do result "$1" | jq -e "$2" >/dev/null && return 0; sleep 0.5; done; return 1; }
# audit EXPECTED: what the client's own capture says. Exactly EXPECTED connections were ever opened (a
# port used again later has another first sequence number; a repeated SYN has the same), no reset, and
# once a copy (TTL 42) has spoken on a connection, never again the original (TTL 41).
audit() {
  x "$C" "pkill tcpdump; sleep 1; cat /tmp/c.err; tcpdump -nn -S -v -r /tmp/c.pcap 2>/dev/null" > "$out/client.txt"
  grep -E 'dropped by kernel' "$out/client.txt" || true
  awk -v b="$b" -v expected="$1" '
    /^[0-9:.]+ IP/ { ttl = $0; sub(/.*ttl /, "", ttl); sub(/,.*/, "", ttl); next }
    / > / { from = $1; to = $3; sub(/:$/, "", to); flags = $0; sub(/.*Flags \[/, "", flags); sub(/\].*/, "", flags)
      if (index(from, b ".443") == 1) { packets++
        if (flags ~ /R/) reset++
        if (ttl == 42) { copy++; if (!(to in seen)) moved++; seen[to] = 1 }
        else if (ttl == 41) { if (to in seen) late++ } else other++ }
      else if (flags ~ /S/) { seq = $0; sub(/.*seq /, "", seq); sub(/,.*/, "", seq)
        if (!((from, seq) in syn)) { syn[from, seq] = 1; n++; delete seen[from] } } }
    END { printf "capture: %d connections opened, %d expected, %d served by a copy, %d packets from the balancer (%d from copies), %d resets, %d late packets from the original, %d of unknown origin\n", n, expected, moved, packets, copy, reset, late, other
      exit (n != expected || reset || late || other) }' "$out/client.txt"
}
