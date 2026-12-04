#!/bin/bash
# Listen on the VPN address only, after that address exists. The security
# group has no TCP 22 rule. This is a second cut.
set -euo pipefail

if [[ $- == *x* ]]; then
  echo "gpu-sshd: refusing to run under set -x" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1091
. /etc/gpu/boot.env
set +a

if [ ! -s /etc/gpu/authorized_keys ]; then
  echo "gpu-sshd: no public keys, leaving sshd unchanged" >&2
  exit 0
fi

deadline=$((SECONDS + 600))
while [ "$SECONDS" -lt "$deadline" ]; do
  if ip -4 addr show dev tun0 2>/dev/null | grep -q "inet ${VPN_IP}/"; then
    break
  fi
  sleep 2
done

if ! ip -4 addr show dev tun0 2>/dev/null | grep -q "inet ${VPN_IP}/"; then
  echo "gpu-sshd: ${VPN_IP} did not appear on tun0" >&2
  exit 1
fi

install -d -m 0755 /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/00-gpu-vpn.conf <<EOF
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PermitRootLogin no
PubkeyAuthentication yes
ListenAddress ${VPN_IP}
EOF
chmod 0644 /etc/ssh/sshd_config.d/00-gpu-vpn.conf

if systemctl cat ssh.service >/dev/null 2>&1; then
  systemctl restart ssh
elif systemctl cat sshd.service >/dev/null 2>&1; then
  systemctl restart sshd
else
  echo "gpu-sshd: no ssh service" >&2
  exit 1
fi

echo "gpu-sshd: listening on ${VPN_IP}:22" >&2
