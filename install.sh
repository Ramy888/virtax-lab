#!/usr/bin/env bash
# Single-node virtax on this host, following docs.virtax.dev/setup/install/one-server. Disposable hosts only.
set -euo pipefail
version=${VIRTAX_VERSION:-0.1.23}
base=https://storage.googleapis.com/virtax-releases

uname -r; nproc; free -m | sed -n 2p; df -h / | tail -1; ls -l /dev/kvm

route=$(ip -4 route get 1.1.1.1 | head -1)
card=$(sed -E 's/.* dev ([^ ]+).*/\1/' <<<"$route")
addr=$(sed -E 's/.* src ([^ ]+).*/\1/' <<<"$route")

# The installer works over ssh, here to this same host.
install -d -m 700 ~/.ssh
[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519
cat ~/.ssh/id_ed25519.pub >> ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
chmod go-w ~
sudo systemctl start ssh
ssh-keyscan -H "$addr" 2>/dev/null >> ~/.ssh/known_hosts
ssh -o BatchMode=yes "$USER@$addr" sudo -n true

# Docker on the runner drops forwarded packets; machines need their way out.
sudo sysctl -qw net.ipv4.conf.all.rp_filter=2
sudo iptables -I FORWARD -s 10.64.0.0/10 -j ACCEPT
sudo iptables -I FORWARD -d 10.64.0.0/10 -j ACCEPT

for f in SHA256SUMS virtax-install-linux-x86_64; do curl -fsSLO --retry 3 "$base/releases/$version/$f"; done
grep ' virtax-install-linux-x86_64$' SHA256SUMS | sha256sum -c
chmod +x virtax-install-linux-x86_64
rm -f cluster.toml
./virtax-install-linux-x86_64 init --example single-node
sed -i -E \
  -e "s/^version = .*/version = \"$version\"/" \
  -e "s/^ssh = .*/ssh = \"$USER@$addr\"/" \
  -e "s/^outside = .*/outside = \"$card\"/" \
  -e "/^#/! s/192\.0\.2\.10/$addr/g" cluster.toml
./virtax-install-linux-x86_64 up cluster.toml

curl -fsSL "$base/install-vx.sh" | VIRTAX_VERSION=$version sh
key=$(cat .virtax-state/api-key)
if [ -n "${GITHUB_ENV:-}" ]; then
  echo "::add-mask::$key"
  { echo "VIRTAX_API=$addr"; echo "VIRTAX_API_KEY=$key"; } >> "$GITHUB_ENV"
  echo "$HOME/.local/bin" >> "$GITHUB_PATH"
fi
VIRTAX_API=$addr VIRTAX_API_KEY=$key ~/.local/bin/vx node list
