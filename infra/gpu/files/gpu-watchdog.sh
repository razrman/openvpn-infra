#!/bin/bash
# Terminate the instance after max runtime, or after the API has been idle.
# Idle starts once /health answers. Packets that arrive on tun0 for TCP
# 1337 or TCP 22, and established SSH or API sessions, reset the idle
# clock. A local health check does not, because the counters match tun0
# only. TerminateInstances is required for spot: AWS rejects
# instance_initiated_shutdown_behavior, and shutdown -h would stop the
# instance and leave the root disk. On-demand still falls back to
# shutdown -h, which the stack sets to terminate.
set -euo pipefail

if [[ $- == *x* ]]; then
  echo "gpu-watchdog: refusing to run under set -x" >&2
  exit 0
fi

if [ ! -f /etc/gpu/boot.env ]; then
  exit 0
fi

set -a
# shellcheck disable=SC1091
. /etc/gpu/boot.env
set +a

case "${MAX_RUNTIME_HOURS:-}" in
  ''|*[!0-9]*) exit 0 ;;
esac
case "${IDLE_SHUTDOWN_MINUTES:-}" in
  ''|*[!0-9]*) exit 0 ;;
esac

end_instance() {
  local why="$1"
  local token="" instance_id=""
  echo "gpu-watchdog: ${why}, terminating" >&2
  token="$(curl -fsS --max-time 2 -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 60" || true)"
  token="${token%%$'\n'}"
  if [ -n "$token" ]; then
    instance_id="$(curl -fsS --max-time 2 -H "X-aws-ec2-metadata-token: $token" http://169.254.169.254/latest/meta-data/instance-id || true)"
    instance_id="${instance_id%%$'\n'}"
  fi
  if [[ "$instance_id" =~ ^i-[0-9a-f]+$ ]] && command -v aws >/dev/null 2>&1; then
    if aws ec2 terminate-instances --region "$AWS_REGION" --instance-ids "$instance_id" >/dev/null; then
      echo "gpu-watchdog: terminate requested for ${instance_id}" >&2
      exit 0
    fi
    echo "gpu-watchdog: terminate-instances failed" >&2
  else
    echo "gpu-watchdog: could not read an instance id" >&2
  fi
  if [ "${USE_SPOT:-true}" != "false" ]; then
    exit 0
  fi
  shutdown -h now
  exit 0
}

state_dir=/var/lib/gpu-watchdog
install -d -m 0700 "$state_dir"
now="$(date +%s)"
if [ ! -s "${state_dir}/started-at" ]; then
  printf '%s\n' "$now" >"${state_dir}/started-at"
fi
started="$(cat "${state_dir}/started-at")"
case "$started" in
  ''|*[!0-9]*)
    printf '%s\n' "$now" >"${state_dir}/started-at"
    started="$now"
    ;;
esac

if [ "$MAX_RUNTIME_HOURS" -gt 0 ]; then
  limit=$((started + MAX_RUNTIME_HOURS * 3600))
  if [ "$now" -ge "$limit" ]; then
    end_instance "max runtime of ${MAX_RUNTIME_HOURS}h reached"
  fi
fi

if [ "$IDLE_SHUTDOWN_MINUTES" -eq 0 ]; then
  exit 0
fi

if ! systemctl is-active --quiet gpu-api.service; then
  exit 0
fi

if ! command -v curl >/dev/null 2>&1; then
  exit 0
fi

if ! curl -fsS --max-time 2 "http://${VPN_IP}:1337/health" >/dev/null 2>&1; then
  exit 0
fi

if ! command -v iptables >/dev/null 2>&1; then
  exit 0
fi

packets() {
  iptables -nvxL INPUT | awk -v marker="$1" 'index($0, marker) { print $1; found = 1; exit } END { if (!found) print "0" }'
}

api="$(packets gpu-watch-api)"
ssh_pkts="$(packets gpu-watch-ssh)"
case "$api" in
  ''|*[!0-9]*) api=0 ;;
esac
case "$ssh_pkts" in
  ''|*[!0-9]*) ssh_pkts=0 ;;
esac

sig="${api}:${ssh_pkts}"
sig_file="${state_dir}/idle-sig"
since_file="${state_dir}/idle-since"

reset_idle() {
  printf '%s\n' "$sig" >"$sig_file"
  printf '%s\n' "$now" >"$since_file"
}

if ss -Htn state established '( sport = :22 or dport = :22 or sport = :1337 or dport = :1337 )' 2>/dev/null | grep -q .; then
  reset_idle
  exit 0
fi

if [ ! -f "$sig_file" ] || [ "$(cat "$sig_file")" != "$sig" ]; then
  reset_idle
  exit 0
fi

since="$(cat "$since_file" 2>/dev/null || true)"
case "$since" in
  ''|*[!0-9]*)
    reset_idle
    exit 0
    ;;
esac

idle_for=$((now - since))
if [ "$idle_for" -ge $((IDLE_SHUTDOWN_MINUTES * 60)) ]; then
  end_instance "no API or SSH traffic for ${IDLE_SHUTDOWN_MINUTES} minutes"
fi
