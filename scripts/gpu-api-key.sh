#!/usr/bin/env bash
# Create /openvpn/gpu/jan-api-key when it is missing. The value is a
# SecureString. GitHub Actions is told to mask it. It is not printed.
set -euo pipefail

if [[ $- == *x* ]] || [[ "${SHELLOPTS:-}" == *xtrace* ]]; then
  echo "gpu-api-key: refusing to run under set -x" >&2
  exit 1
fi

region="${AWS_REGION:-us-west-2}"
name="/openvpn/gpu/jan-api-key"
script_dir="$(cd "$(dirname "$0")" && pwd)"

set +e
bash "$script_dir/gpu-ssm-exists.sh" "$name"
exists_code=$?
set -e

case "$exists_code" in
  0)
    echo "Jan API key parameter ${name} already exists. It was not read and was not changed."
    exit 0
    ;;
  1)
    ;;
  *)
    echo "Could not check ${name}. The value was not printed." >&2
    exit 1
    ;;
esac

umask 077
keyfile="$(mktemp)"
cleanup() {
  if [ -n "${keyfile:-}" ] && [ -f "$keyfile" ]; then
    if command -v shred >/dev/null 2>&1; then
      shred -u "$keyfile" 2>/dev/null || rm -f "$keyfile"
    else
      rm -f "$keyfile"
    fi
  fi
}
trap cleanup EXIT

openssl rand -base64 32 | tr -d '\n' >"$keyfile"
# Actions masks a value after this directive, including on this line.
# Do not print the value again.
key="$(cat "$keyfile")"
printf '%s\n' "::add-mask::${key}"
unset key

set +e
err="$(aws ssm put-parameter --region "$region" \
  --name "$name" \
  --description "Bearer token for the GPU OpenAI-compatible API." \
  --type SecureString \
  --tier Standard \
  --value "file://${keyfile}" 2>&1 >/dev/null)"
code=$?
set -e

if [ "$code" -ne 0 ]; then
  if printf '%s' "$err" | grep -q 'ParameterAlreadyExists'; then
    echo "Jan API key parameter ${name} already exists. It was not read and was not changed."
    exit 0
  fi
  echo "Could not create ${name}. The value was not printed." >&2
  exit 1
fi

echo "Created ${name}. The value was not printed."
