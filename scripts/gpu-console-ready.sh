#!/usr/bin/env bash
# Wait until the instance serial console contains "gpu: API is ready".
# Prints that line only. The raw console is not printed. Session Manager
# is not used. The organization SCP denies it.
set -euo pipefail

if [[ $- == *x* ]] || [[ "${SHELLOPTS:-}" == *xtrace* ]]; then
  echo "gpu-console-ready: refusing to run under set -x" >&2
  exit 1
fi

if [ "$#" -ne 1 ] || [ -z "${1:-}" ]; then
  echo "usage: gpu-console-ready.sh <instance-id>" >&2
  exit 1
fi

instance_id="$1"
region="${AWS_REGION:-us-west-2}"
timeout_seconds="${GPU_READY_TIMEOUT_SECONDS:-2400}"
case "$timeout_seconds" in
  ''|*[!0-9]*)
    echo "GPU_READY_TIMEOUT_SECONDS must be a whole number" >&2
    exit 1
    ;;
esac

deadline=$((SECONDS + timeout_seconds))
while [ "$SECONDS" -lt "$deadline" ]; do
  raw="$(aws ec2 get-console-output --region "$region" --instance-id "$instance_id" --latest --query Output --output text 2>/dev/null || true)"
  text="$raw"
  if ! printf '%s' "$text" | grep -q 'gpu: API is ready'; then
    decoded="$(printf '%s' "$raw" | tr -d '\n' | base64 -d 2>/dev/null || true)"
    if printf '%s' "$decoded" | grep -q 'gpu: API is ready'; then
      text="$decoded"
    fi
  fi
  if printf '%s\n' "$text" | grep -q 'gpu: API is ready'; then
    printf '%s\n' "$text" | grep 'gpu: API is ready' | head -n 1
    echo "GPU API reported ready on the instance console."
    echo "From a connected client: curl -fsS --max-time 10 http://10.8.0.14:1337/health"
    exit 0
  fi
  echo "Waiting for gpu: API is ready on the instance console."
  remaining=$((deadline - SECONDS))
  if [ "$remaining" -le 0 ]; then
    break
  fi
  if [ "$remaining" -gt 30 ]; then
    sleep 30
  else
    sleep "$remaining"
  fi
done

echo "The instance console did not show gpu: API is ready." >&2
echo "From linux-box, windows-pc, mac-mini, or desktop-crnncuc, with the tunnel up:" >&2
echo "  curl -fsS --max-time 10 http://10.8.0.14:1337/health" >&2
echo "From linux-box or desktop-crnncuc:" >&2
echo "  ssh ubuntu@10.8.0.14" >&2
exit 1
