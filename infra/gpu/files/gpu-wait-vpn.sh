#!/bin/bash
# Block until tun0 has this client's static address. A pool address means
# the server did not have the CCD file yet. Restart once and keep waiting.
set -euo pipefail

if [[ $- == *x* ]]; then
  echo "gpu-wait-vpn: refusing to run under set -x" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1091
. /etc/gpu/boot.env
set +a

deadline=$((SECONDS + 90))
while [ "$SECONDS" -lt "$deadline" ]; do
  if ip -4 addr show dev tun0 2>/dev/null | grep -q "inet ${VPN_IP}/"; then
    exit 0
  fi
  if ip -4 addr show dev tun0 2>/dev/null | grep -q 'inet 10\.8\.0\.'; then
    echo "gpu-wait-vpn: tunnel is up on the wrong address, restarting the client" >&2
    systemctl restart openvpn-client@gpu.service || true
    sleep 10
    continue
  fi
  sleep 2
done

echo "gpu-wait-vpn: ${VPN_IP} is not on tun0 yet" >&2
exit 1
