#!/usr/bin/env bash
# GPU helper scripts against a fake AWS CLI, plus static checks that the
# boot path does not put secrets on a command line. No network and no
# real credentials. A generated API key is never printed, including when
# a check fails.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "test-gpu: $*" >&2
  exit 1
}

cat >"$tmp/aws" <<'PY'
#!/usr/bin/env python3
import os
import sys

args = sys.argv[1:]
key_path = os.environ["FAKE_KEY_OUT"]
mode = os.environ.get("FAKE_MODE", "ready")

def flag(name):
    if name not in args:
        return ""
    return args[args.index(name) + 1]

def key_text():
    if os.path.exists(key_path) and os.path.getsize(key_path) > 0:
        with open(key_path, encoding="utf-8") as handle:
            return handle.read()
    return None

if args[:2] == ["ec2", "get-console-output"]:
    sys.stdout.write(os.environ.get("FAKE_CONSOLE", "") + "\n")
    sys.exit(0)

if args[:2] == ["ec2", "describe-instances"]:
    count = "0" if mode == "no-vpn" else "1"
    sys.stdout.write(count + "\n")
    sys.exit(0)

if args[:2] == ["ssm", "get-parameter"]:
    name = flag("--name")
    if name.endswith("/status"):
        if mode == "no-client":
            sys.stderr.write("An error occurred (ParameterNotFound) when calling the GetParameter operation\n")
            sys.exit(254)
        sys.stdout.write("active\n")
        sys.exit(0)
    if name == "/openvpn/gpu/jan-api-key":
        if key_text() is None:
            sys.stderr.write("An error occurred (ParameterNotFound) when calling the GetParameter operation\n")
            sys.exit(254)
        sys.stderr.write("An error occurred (ValidationException) when calling the GetParameter operation: The parameter is a SecureString and the WithDecryption flag is not set.\n")
        sys.exit(254)
    if name.endswith("/cert") or name.endswith("/key"):
        if mode == "ready":
            sys.stderr.write("An error occurred (ValidationException) when calling the GetParameter operation: The parameter is a SecureString and the WithDecryption flag is not set.\n")
            sys.exit(254)
        sys.stderr.write("An error occurred (ParameterNotFound) when calling the GetParameter operation\n")
        sys.exit(254)
    sys.stderr.write("unexpected get\n")
    sys.exit(2)

if args[:2] == ["ssm", "put-parameter"]:
    if flag("--name") != "/openvpn/gpu/jan-api-key":
        sys.stderr.write("unexpected put\n")
        sys.exit(2)
    if key_text() is not None:
        sys.stderr.write("An error occurred (ParameterAlreadyExists) when calling the PutParameter operation\n")
        sys.exit(254)
    value = flag("--value")
    if not value.startswith("file://"):
        sys.stderr.write("value must be a file\n")
        sys.exit(2)
    with open(value[len("file://"):], encoding="utf-8") as handle:
        data = handle.read()
    with open(key_path, "w", encoding="utf-8") as handle:
        handle.write(data)
    sys.exit(0)

sys.stderr.write("unexpected command\n")
sys.exit(2)
PY
chmod 0755 "$tmp/aws"

export PATH="$tmp:$PATH"
export FAKE_KEY_OUT="$tmp/key"
export AWS_REGION=us-west-2

for script in \
  "$root/infra/gpu/files/boot.sh" \
  "$root/infra/gpu/files/gpu-watchdog.sh" \
  "$root/infra/gpu/files/gpu-vpn-remote.sh" \
  "$root/infra/gpu/files/gpu-vpn-health.sh" \
  "$root/infra/gpu/files/gpu-wait-vpn.sh" \
  "$root/infra/gpu/files/gpu-sshd-bind.sh" \
  "$root/scripts/gpu-api-key.sh" \
  "$root/scripts/gpu-preflight.sh" \
  "$root/scripts/gpu-ssm-exists.sh" \
  "$root/scripts/gpu-tf-vars.sh" \
  "$root/scripts/gpu-console-ready.sh"
do
  bash -n "$script" || fail "syntax $script"
done

if grep -R -n -- '--with-decryption' \
  "$root/.github/workflows" \
  "$root/scripts/gpu-api-key.sh" \
  "$root/scripts/gpu-preflight.sh" \
  "$root/scripts/gpu-ssm-exists.sh" \
  "$root/scripts/gpu-tf-vars.sh"; then
  fail "workflow path must not decrypt SSM parameters"
fi

if grep -n -- '--api-key' "$root/infra/gpu/files/boot.sh" | grep -v -- '--api-key-file'; then
  fail "the API key must be passed with --api-key-file"
fi
grep -q -- '--api-key-file' "$root/infra/gpu/files/boot.sh" || fail "boot script must use --api-key-file"
grep -q -- '--host' "$root/infra/gpu/files/boot.sh" || fail "API must bind to an address"
grep -q -- '--port 1337' "$root/infra/gpu/files/boot.sh" || fail "API must listen on 1337"
grep -q '/openvpn/gpu/jan-api-key' "$root/infra/gpu/files/boot.sh" || fail "boot script must read the API key parameter"
grep -q 'cudart-llama-' "$root/infra/gpu/files/boot.sh" || fail "boot must install the CUDA runtime archive"
grep -q 'libcudart.so.12' "$root/infra/gpu/files/boot.sh" || fail "boot must require libcudart.so.12"
grep -q 'libcublas.so.12' "$root/infra/gpu/files/boot.sh" || fail "boot must require libcublas.so.12"
grep -q 'libcublasLt.so.12' "$root/infra/gpu/files/boot.sh" || fail "boot must require libcublasLt.so.12"
grep -q -- '--list-devices' "$root/infra/gpu/files/boot.sh" || fail "boot must check that llama-server sees a CUDA device"
grep -q -- '--parallel ${N_PARALLEL}' "$root/infra/gpu/files/boot.sh" || fail "boot must pass the parallel slot count"
grep -q -- '--cont-batching' "$root/infra/gpu/files/boot.sh" || fail "boot must enable continuous batching"
grep -q -- '--no-kv-unified' "$root/infra/gpu/files/boot.sh" || fail "boot must keep the KV cache split across slots"
grep -q -- '--cache-type-k q8_0' "$root/infra/gpu/files/boot.sh" || fail "boot must quantize the K cache to q8_0"
grep -q -- '--cache-type-v q8_0' "$root/infra/gpu/files/boot.sh" || fail "boot must quantize the V cache to q8_0"
grep -q -- '--flash-attn on' "$root/infra/gpu/files/boot.sh" || fail "boot must turn flash attention on"
if grep -q -- '--parallel 1' "$root/infra/gpu/files/boot.sh"; then
  fail "boot must not pin llama-server to one slot"
fi
if grep -q -- '--threads' "$root/infra/gpu/files/boot.sh"; then
  fail "llama-server thread count stays at the b12977 physical-core default for 8 vCPU"
fi
grep -q 'default     = "g6e.2xlarge"' "$root/infra/gpu/variables.tf" || fail "instance type must default to g6e.2xlarge"
grep -q 'var.instance_type == "g6e.2xlarge"' "$root/infra/gpu/variables.tf" || fail "instance type validation must allow only g6e.2xlarge"
grep -q 'default     = "1.00"' "$root/infra/gpu/variables.tf" || fail "spot bid default must be 1.00"
grep -q 'tonumber(var.spot_max_price) <= 2.5' "$root/infra/gpu/variables.tf" || fail "spot bid upper bound must stay 2.50"
if grep -n -E 'g6e\.xlarge([^.]|$)|1\.90|1\.86' \
  "$root/infra/gpu/variables.tf" \
  "$root/infra/gpu/files/boot.sh" \
  "$root/infra/README.md" \
  "$root/README.md" \
  "$root/.github/workflows/gpu-up.yml" \
  "$root/.github/workflows/gpu-down.yml" \
  "$root/scripts/gpu-tf-vars.sh"; then
  fail "old g6e.xlarge size or spot price is still documented"
fi
grep -q 'qwen2.5-coder-32b-instruct-q5_k_m.gguf' "$root/infra/gpu/variables.tf" || fail "default model must be the coder Q5_K_M file"
grep -q 'default     = "qwen2.5-coder-32b-instruct"' "$root/infra/gpu/variables.tf" || fail "default model id must be qwen2.5-coder-32b-instruct"
grep -q 'qwen2.5-coder-32b-instruct' "$root/README.md" || fail "README must name the coder model id"
if grep -q 'qwen2.5-32b-instruct' "$root/infra/gpu/variables.tf" "$root/README.md"; then
  fail "the instruct 32B model id is still the default"
fi
if grep -q 'CUDA 12.8 libraries were not on the image' "$root/infra/gpu/files/boot.sh"; then
  fail "boot must not treat a toolkit directory as the CUDA runtime"
fi
grep -q 'ec2:CancelSpotInstanceRequests' "$root/infra/bootstrap/iam_infra.tf" || fail "deploy role must cancel spot requests"
grep -q 'TerminateThisGpu' "$root/infra/gpu/iam.tf" || fail "gpu role must terminate its own instance"
grep -q 'terminate-instances' "$root/infra/gpu/files/gpu-watchdog.sh" || fail "watchdog must terminate the instance"
grep -q 'X-aws-ec2-metadata-token' "$root/infra/gpu/files/gpu-watchdog.sh" || fail "watchdog must use IMDSv2"
if grep -q 'instance_initiated_shutdown_behavior *=' "$root/infra/gpu/instance.tf"; then
  fail "spot must not set instance initiated shutdown behavior"
fi
if grep -R -n -E 'BEGIN (OPENSSH |RSA |EC )?PRIVATE KEY' "$root/infra/gpu" "$root/.github/workflows/gpu-up.yml" "$root/.github/workflows/gpu-down.yml"; then
  fail "a private key was committed"
fi

set +e
bash -x "$root/scripts/gpu-api-key.sh" >"$tmp/xtrace.out" 2>&1
xtrace_code=$?
set -e
[ "$xtrace_code" -ne 0 ] || fail "set -x should be refused"
grep -q "set -x" "$tmp/xtrace.out" || fail "set -x refusal text"
if grep -q 'openssl rand' "$tmp/xtrace.out"; then
  fail "set -x ran far enough to generate a key"
fi

: >"$FAKE_KEY_OUT"
FAKE_MODE=no-key bash "$root/scripts/gpu-api-key.sh" >"$tmp/create.out" 2>"$tmp/create.err"
python3 - "$FAKE_KEY_OUT" "$tmp/create.out" "$tmp/create.err" <<'PY'
import pathlib
import sys

value = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
out = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8") + pathlib.Path(sys.argv[3]).read_text(encoding="utf-8")
if not value or "\n" in value:
    sys.stderr.write("test-gpu: generated key was empty or contained a newline\n")
    sys.exit(1)
mask = "::add-mask::" + value
if mask not in out:
    sys.stderr.write("test-gpu: mask directive missing\n")
    sys.exit(1)
if value in out.replace(mask, "", 1):
    sys.stderr.write("test-gpu: api key appeared outside the mask directive\n")
    sys.exit(1)
PY
grep -q "Created /openvpn/gpu/jan-api-key" "$tmp/create.out" || fail "create message"
grep -q "was not printed" "$tmp/create.out" || fail "create message should say the value was not printed"

FAKE_MODE=ready bash "$root/scripts/gpu-api-key.sh" >"$tmp/again.out" 2>"$tmp/again.err"
python3 - "$FAKE_KEY_OUT" "$tmp/again.out" "$tmp/again.err" <<'PY'
import pathlib
import sys

value = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
out = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8") + pathlib.Path(sys.argv[3]).read_text(encoding="utf-8")
if value in out:
    sys.stderr.write("test-gpu: existing api key was printed\n")
    sys.exit(1)
PY
grep -q "already exists" "$tmp/again.out" || fail "second run should leave the key"

if FAKE_MODE=no-vpn bash "$root/scripts/gpu-preflight.sh" >"$tmp/novpn.out" 2>"$tmp/novpn.err"; then
  fail "missing VPN server should fail"
fi
grep -q "not running" "$tmp/novpn.err" || fail "VPN message"
grep -q "Infra up" "$tmp/novpn.err" || fail "VPN message should name Infra up"
grep -q "GPU Infra up" "$tmp/novpn.err" || fail "VPN message should name GPU Infra up"

if FAKE_MODE=no-client bash "$root/scripts/gpu-preflight.sh" >"$tmp/noclient.out" 2>"$tmp/noclient.err"; then
  fail "missing client should fail"
fi
grep -q "not active" "$tmp/noclient.err" || fail "client message"
grep -q "10.8.0.14" "$tmp/noclient.err" || fail "client message should name the address"

FAKE_MODE=ready bash "$root/scripts/gpu-preflight.sh" >"$tmp/ready.out" 2>"$tmp/ready.err"
grep -q "VPN server is running" "$tmp/ready.out" || fail "ready should see the VPN"
grep -q "Its key was not read" "$tmp/ready.out" || fail "ready should not claim to read the key"

vars="$(env -u GPU_USE_SPOT -u GPU_RETAIN_MODEL_CACHE -u GPU_MODEL_URL -u GPU_MAX_RUNTIME_HOURS -u GPU_IDLE_SHUTDOWN_MINUTES -u GPU_SPOT_MAX_PRICE -u GPU_N_PARALLEL -u GPU_N_CTX bash "$root/scripts/gpu-tf-vars.sh" 2>"$tmp/vars.err")"
printf '%s\n' "$vars" | grep -qx 'TF_VAR_retain_model_cache=false' || fail "default retain"
if printf '%s\n' "$vars" | grep -q 'TF_VAR_use_spot'; then
  fail "use_spot must not be passed"
fi
if printf '%s\n' "$vars" | grep -q 'TF_VAR_n_parallel\|TF_VAR_n_ctx'; then
  fail "parallel and context stay at the stack default when unset"
fi
grep -q "spot-only" "$tmp/vars.err" || fail "spot-only message"
grep -q "stack default" "$tmp/vars.err" || fail "default model message"
grep -q "parallel slots are the stack default" "$tmp/vars.err" || fail "default parallel message"
grep -q "context pool is the stack default" "$tmp/vars.err" || fail "default context message"

if GPU_USE_SPOT=false bash "$root/scripts/gpu-tf-vars.sh" >/dev/null 2>"$tmp/usespot.err"; then
  fail "GPU_USE_SPOT should be rejected"
fi
grep -q "spot-only" "$tmp/usespot.err" || fail "GPU_USE_SPOT error text"

vars="$(GPU_RETAIN_MODEL_CACHE=true GPU_MAX_RUNTIME_HOURS=4 GPU_N_PARALLEL=4 GPU_N_CTX=65536 bash "$root/scripts/gpu-tf-vars.sh" 2>/dev/null)"
printf '%s\n' "$vars" | grep -qx 'TF_VAR_retain_model_cache=true' || fail "retain on"
printf '%s\n' "$vars" | grep -qx 'TF_VAR_max_runtime_hours=4' || fail "runtime"
printf '%s\n' "$vars" | grep -qx 'TF_VAR_n_parallel=4' || fail "parallel"
printf '%s\n' "$vars" | grep -qx 'TF_VAR_n_ctx=65536' || fail "context"

if GPU_MODEL_URL='http://example.com/model.gguf' bash "$root/scripts/gpu-tf-vars.sh" >/dev/null 2>"$tmp/url.err"; then
  fail "http model URL should fail"
fi
grep -q "https://" "$tmp/url.err" || fail "http model URL error"
if GPU_MODEL_URL='https://user:pass@example.com/model.gguf' bash "$root/scripts/gpu-tf-vars.sh" >/dev/null 2>"$tmp/cred.err"; then
  fail "model URL with credentials should fail"
fi
if GPU_MODEL_URL='https://example.com/model.gguf?token=secret' bash "$root/scripts/gpu-tf-vars.sh" >/dev/null 2>"$tmp/token.err"; then
  fail "model URL with a token query should fail"
fi
if GPU_MAX_RUNTIME_HOURS='8h' bash "$root/scripts/gpu-tf-vars.sh" >/dev/null 2>"$tmp/hours.err"; then
  fail "runtime must be a whole number"
fi
grep -q "whole number" "$tmp/hours.err" || fail "runtime error text"
if GPU_N_PARALLEL='8x' bash "$root/scripts/gpu-tf-vars.sh" >/dev/null 2>"$tmp/parallel.err"; then
  fail "parallel slots must be a whole number"
fi
grep -q "whole number" "$tmp/parallel.err" || fail "parallel error text"
if GPU_N_CTX='16k' bash "$root/scripts/gpu-tf-vars.sh" >/dev/null 2>"$tmp/ctx.err"; then
  fail "context pool must be a whole number"
fi
grep -q "whole number" "$tmp/ctx.err" || fail "context error text"

if grep -n -E 'use_spot|GPU_USE_SPOT|on-demand|start-session' \
  "$root/infra/gpu/instance.tf" \
  "$root/infra/gpu/variables.tf" \
  "$root/infra/gpu/outputs.tf" \
  "$root/.github/workflows/gpu-up.yml" \
  "$root/.github/workflows/gpu-down.yml"; then
  fail "GPU stack still has an on-demand switch or Session Manager"
fi
grep -q 'instance_market_type = "spot"' "$root/infra/gpu/locals.tf" || fail "market type must be spot"
grep -q 'market_type *= *local.instance_market_type' "$root/infra/gpu/instance.tf" || fail "instance must use the spot market type"
grep -q 'instance_market_type == "spot"' "$root/infra/gpu/instance.tf" || fail "spot precondition missing"
grep -q 'instance_lifecycle == "spot"' "$root/infra/gpu/instance.tf" || fail "spot postcondition missing"
gpu_readme="$(awk '/^## GPU model server$/,/^## Pull requests$/' "$root/README.md")"
if printf '%s\n' "$gpu_readme" | grep -E -q 'on-demand|GPU_USE_SPOT|start-session'; then
  fail "GPU README section still mentions on-demand or Session Manager"
fi
grep -q 'gpu: API is ready' "$root/infra/gpu/files/boot.sh" || fail "boot script must report ready"
grep -q '/dev/console' "$root/infra/gpu/files/boot.sh" || fail "ready line must reach the serial console"

FAKE_CONSOLE=$'boot line\ngpu: API is ready on 10.8.0.14:1337\n' \
  GPU_READY_TIMEOUT_SECONDS=5 \
  bash "$root/scripts/gpu-console-ready.sh" i-0123456789abcdef0 >"$tmp/ready-console.out" 2>"$tmp/ready-console.err"
grep -q 'gpu: API is ready on 10.8.0.14:1337' "$tmp/ready-console.out" || fail "console ready line"
if grep -q 'boot line' "$tmp/ready-console.out"; then
  fail "raw console was printed"
fi

if FAKE_CONSOLE='still booting' GPU_READY_TIMEOUT_SECONDS=0 \
  bash "$root/scripts/gpu-console-ready.sh" i-0123456789abcdef0 >"$tmp/wait-console.out" 2>"$tmp/wait-console.err"; then
  fail "missing ready line should fail"
fi
grep -q 'http://10.8.0.14:1337/health' "$tmp/wait-console.err" || fail "health curl hint"
grep -q 'ssh ubuntu@10.8.0.14' "$tmp/wait-console.err" || fail "ssh hint"

echo "test-gpu: ok"
