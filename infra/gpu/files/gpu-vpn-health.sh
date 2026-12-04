#!/bin/bash
# Reconnect when the tunnel is down or the VPN instance was replaced.
# A client that is still connecting to the current private address is
# left alone.
set -euo pipefail

if [[ $- == *x* ]]; then
  echo "gpu-vpn-health: refusing to run under set -x" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1091
. /etc/gpu/boot.env
set +a

if ip -4 addr show dev tun0 2>/dev/null | grep -q "inet ${VPN_IP}/"; then
  exit 0
fi

conf=/etc/openvpn/client/gpu.conf
old="$(awk '/^remote / { print $2; exit }' "$conf" 2>/dev/null || true)"
/usr/local/sbin/gpu-vpn-remote
new="$(awk '/^remote / { print $2; exit }' "$conf")"

if ip -4 addr show dev tun0 2>/dev/null | grep -q 'inet 10\.8\.0\.'; then
  echo "gpu-vpn-health: tunnel address is not ${VPN_IP}, restarting the client" >&2
  systemctl restart openvpn-client@gpu.service
  exit 0
fi

if [ "$old" != "$new" ] || ! systemctl is-active --quiet openvpn-client@gpu.service; then
  echo "gpu-vpn-health: starting the VPN client" >&2
  systemctl restart openvpn-client@gpu.service
fi
