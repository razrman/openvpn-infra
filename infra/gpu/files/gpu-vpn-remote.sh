#!/bin/bash
# Point the client config at the running VPN server's private address.
# The GPU instance is in the same VPC. Its public address changes every
# launch, so the public allowlist cannot name it. The config's key files
# are not printed.
set -euo pipefail

if [[ $- == *x* ]]; then
  echo "gpu-vpn-remote: refusing to run under set -x" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1091
. /etc/gpu/boot.env
set +a

conf=/etc/openvpn/client/gpu.conf
if [ ! -f "$conf" ]; then
  echo "gpu-vpn-remote: ${conf} is missing" >&2
  exit 1
fi

ip="$(aws ec2 describe-instances --region "$AWS_REGION" \
  --filters \
    Name=tag:Name,Values=openvpn \
    Name=tag:Stack,Values=vpn \
    Name=tag:Project,Values=openvpn \
    Name=instance-state-name,Values=running \
  --query 'Reservations[].Instances[].PrivateIpAddress' --output text)"
ip="$(printf '%s' "$ip" | tr '\t' ' ' | xargs)"

if [ -z "$ip" ] || [ "$ip" = "None" ]; then
  echo "gpu-vpn-remote: no running VPN server. Run Infra up." >&2
  exit 1
fi

case "$ip" in
  *" "*)
    echo "gpu-vpn-remote: expected one running VPN server" >&2
    exit 1
    ;;
esac

if ! [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
  echo "gpu-vpn-remote: the VPN server private address was not a single IPv4 address" >&2
  exit 1
fi

current="$(awk '/^remote / { print $2; exit }' "$conf")"
if [ "$current" = "$ip" ]; then
  exit 0
fi

tmp="$(mktemp "${conf}.XXXXXX")"
awk -v addr="$ip" '
  /^remote / { print "remote " addr " 1194 udp"; next }
  { print }
' "$conf" >"$tmp"
chmod 0600 "$tmp"
mv "$tmp" "$conf"
echo "gpu-vpn-remote: updated the client remote to the VPN server private address" >&2
