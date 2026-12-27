# Shared by the experiments. Needs VIRTAX_API and VIRTAX_API_KEY.
VIP=198.18.0.1
out=${OUT:-out}; mkdir -p "$out"
now() { date +%s%3N; }
say() { printf '[%s] %s\n' "$(date +%T.%3N)" "$*"; }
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
