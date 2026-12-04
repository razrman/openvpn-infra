#!/usr/bin/env bash
# Exit 0 when an SSM parameter exists, 1 when it does not, 2 on an
# unexpected error. Never decrypts and never prints the value. A
# SecureString that exists is reported as "set WithDecryption", which is
# enough to know it is there.
set -euo pipefail

if [[ $- == *x* ]] || [[ "${SHELLOPTS:-}" == *xtrace* ]]; then
  echo "gpu-ssm-exists: refusing to run under set -x" >&2
  exit 2
fi

if [ "$#" -ne 1 ] || [ -z "${1:-}" ]; then
  echo "usage: gpu-ssm-exists.sh <parameter-name>" >&2
  exit 2
fi

name="$1"
region="${AWS_REGION:-us-west-2}"

set +e
err="$(aws ssm get-parameter --region "$region" --name "$name" --query 'Parameter.Name' --output text 2>&1 >/dev/null)"
code=$?
set -e

if [ "$code" -eq 0 ]; then
  exit 0
fi

if printf '%s' "$err" | grep -q 'ParameterNotFound'; then
  exit 1
fi

if printf '%s' "$err" | grep -Eqi 'decryption|SecureString|WithDecryption'; then
  exit 0
fi

echo "gpu-ssm-exists: could not check ${name}" >&2
exit 2
