#!/usr/bin/env bash
# Print TF_VAR lines for the GPU stack. Repository variables override the
# OpenTofu defaults. None of these values are secrets. SSH public keys are
# passed by the workflow, not by this script.
set -euo pipefail

if [ -n "${GPU_USE_SPOT:-}" ]; then
  echo "GPU_USE_SPOT is not used. The GPU stack is spot-only. Delete that repository variable." >&2
  exit 1
fi

case "${GPU_RETAIN_MODEL_CACHE:-}" in
  ""|false|FALSE|False) retain=false ;;
  true|TRUE|True) retain=true ;;
  *)
    echo "GPU_RETAIN_MODEL_CACHE must be true or false" >&2
    exit 1
    ;;
esac

printf 'TF_VAR_retain_model_cache=%s\n' "$retain"

if [ -n "${GPU_MODEL_URL:-}" ]; then
  case "$GPU_MODEL_URL" in
    https://*) ;;
    *)
      echo "GPU_MODEL_URL must start with https://" >&2
      exit 1
      ;;
  esac
  case "$GPU_MODEL_URL" in
    *[[:space:]]*|*"'"*|*'@'*|*[Tt][Oo][Kk][Ee][Nn]=*|*[Ss][Ii][Gg]=*)
      echo "GPU_MODEL_URL must not contain spaces, quotes, or credentials" >&2
      exit 1
      ;;
  esac
  printf 'TF_VAR_model_url=%s\n' "$GPU_MODEL_URL"
fi

require_whole() {
  local name="$1"
  local raw="$2"
  case "$raw" in
    ''|*[!0-9]*)
      echo "${name} must be a whole number" >&2
      exit 1
      ;;
  esac
}

if [ -n "${GPU_MAX_RUNTIME_HOURS:-}" ]; then
  require_whole GPU_MAX_RUNTIME_HOURS "$GPU_MAX_RUNTIME_HOURS"
  printf 'TF_VAR_max_runtime_hours=%s\n' "$GPU_MAX_RUNTIME_HOURS"
fi

if [ -n "${GPU_IDLE_SHUTDOWN_MINUTES:-}" ]; then
  require_whole GPU_IDLE_SHUTDOWN_MINUTES "$GPU_IDLE_SHUTDOWN_MINUTES"
  printf 'TF_VAR_idle_shutdown_minutes=%s\n' "$GPU_IDLE_SHUTDOWN_MINUTES"
fi

if [ -n "${GPU_N_PARALLEL:-}" ]; then
  require_whole GPU_N_PARALLEL "$GPU_N_PARALLEL"
  printf 'TF_VAR_n_parallel=%s\n' "$GPU_N_PARALLEL"
fi

if [ -n "${GPU_N_CTX:-}" ]; then
  require_whole GPU_N_CTX "$GPU_N_CTX"
  printf 'TF_VAR_n_ctx=%s\n' "$GPU_N_CTX"
fi

if [ -n "${GPU_SPOT_MAX_PRICE:-}" ]; then
  case "$GPU_SPOT_MAX_PRICE" in
    *[!0-9.]*)
      echo "GPU_SPOT_MAX_PRICE must be a number such as 1.00" >&2
      exit 1
      ;;
  esac
  printf 'TF_VAR_spot_max_price=%s\n' "$GPU_SPOT_MAX_PRICE"
fi

echo "GPU settings: spot-only retain_model_cache=${retain}" >&2
if [ -n "${GPU_MODEL_URL:-}" ]; then
  echo "GPU model URL overridden." >&2
else
  echo "GPU model URL is the stack default." >&2
fi
if [ -n "${GPU_N_PARALLEL:-}" ]; then
  echo "GPU parallel slots overridden." >&2
else
  echo "GPU parallel slots are the stack default." >&2
fi
if [ -n "${GPU_N_CTX:-}" ]; then
  echo "GPU context pool overridden." >&2
else
  echo "GPU context pool is the stack default." >&2
fi
