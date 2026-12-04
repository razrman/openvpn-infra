#!/usr/bin/env bash
# GPU Infra up refuses to launch unless the VPN instance is running and
# the gpu-server client certificate is active. This does not read the
# client key, the CA key, or the API key, and it does not start the VPN.
set -euo pipefail

if [[ $- == *x* ]] || [[ "${SHELLOPTS:-}" == *xtrace* ]]; then
  echo "gpu-preflight: refusing to run under set -x" >&2
  exit 1
fi

region="${AWS_REGION:-us-west-2}"
script_dir="$(cd "$(dirname "$0")" && pwd)"

count="$(aws ec2 describe-instances --region "$region" \
  --filters \
    Name=tag:Name,Values=openvpn \
    Name=tag:Stack,Values=vpn \
    Name=tag:Project,Values=openvpn \
    Name=instance-state-name,Values=running \
  --query 'length(Reservations[].Instances[])' --output text)"

if [ "$count" != "1" ]; then
  echo "The VPN server is not running (found ${count} instance(s) tagged Name=openvpn, Stack=vpn). GPU Infra up does not start it. Run Infra up, wait until that instance is running, then run GPU Infra up again." >&2
  exit 1
fi

echo "VPN server is running. GPU Infra up does not apply access.yaml. Run Infra up first when that file changed, or clients cannot reach gpu-server."

status_err="$(mktemp)"
trap 'rm -f "$status_err"' EXIT
set +e
status="$(aws ssm get-parameter --region "$region" \
  --name /openvpn/clients/gpu-server/status \
  --query 'Parameter.Value' --output text 2>"$status_err")"
status_code=$?
set -e

if [ "$status_code" -ne 0 ]; then
  if grep -q 'ParameterNotFound' "$status_err"; then
    status=""
  else
    echo "Could not read /openvpn/clients/gpu-server/status." >&2
    exit 1
  fi
fi

if [ "$status" != "active" ]; then
  echo "Client gpu-server is not active. Issue it, then re-run GPU Infra up:" >&2
  echo "  ./scripts/openvpn-client.sh add gpu-server --ip 10.8.0.14" >&2
  echo "or Actions, VPN client, action add, name gpu-server, ip 10.8.0.14." >&2
  exit 1
fi

for suffix in cert key; do
  param="/openvpn/secrets/clients/gpu-server/${suffix}"
  set +e
  bash "$script_dir/gpu-ssm-exists.sh" "$param"
  exists_code=$?
  set -e
  case "$exists_code" in
    0) ;;
    1)
      echo "Client gpu-server is active but ${param} is missing. Add the client again. The value was not read." >&2
      exit 1
      ;;
    *)
      echo "Could not check ${param}. The value was not read." >&2
      exit 1
      ;;
  esac
done

echo "Client gpu-server is active. Its key was not read."
