#!/bin/bash
# Bring up the OpenVPN client and llama-server. Certificates, the client
# key, and the API key are fetched from SSM into mode 0600 files. They are
# not written to this script and not echoed. Do not run under set -x.
set -euo pipefail
umask 077

if [[ $- == *x* ]] || [[ "${SHELLOPTS:-}" == *xtrace* ]]; then
  echo "gpu: refusing to run under set -x" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1091
. /etc/gpu/boot.env
set +a

if ! [[ "$CLIENT_NAME" =~ ^[a-z][a-z0-9-]{0,31}$ ]]; then
  echo "gpu: client name is not valid" >&2
  exit 1
fi
prefix="${VPN_IP%.*}"
octet="${VPN_IP##*.}"
case "$octet" in
  ''|*[!0-9]*)
    echo "gpu: VPN address is not valid" >&2
    exit 1
    ;;
esac
if [ "$prefix" != "10.8.0" ] || [ "$octet" -lt 10 ] || [ "$octet" -gt 199 ]; then
  echo "gpu: VPN address is outside 10.8.0.10-199" >&2
  exit 1
fi
case "$N_CTX" in
  ''|*[!0-9]*)
    echo "gpu: context size is not a whole number" >&2
    exit 1
    ;;
esac
case "$N_PARALLEL" in
  ''|*[!0-9]*)
    echo "gpu: parallel slots is not a whole number" >&2
    exit 1
    ;;
esac
if [ "$N_PARALLEL" -lt 1 ] || [ "$N_PARALLEL" -gt 16 ]; then
  echo "gpu: parallel slots must be from 1 through 16" >&2
  exit 1
fi
if [ "$N_CTX" -lt 8192 ] || [ "$N_CTX" -gt 131072 ] || [ $((N_CTX % 256)) -ne 0 ]; then
  echo "gpu: context size must be a multiple of 256 from 8192 through 131072" >&2
  exit 1
fi
if [ $((N_CTX % N_PARALLEL)) -ne 0 ]; then
  echo "gpu: context size must divide evenly across the parallel slots" >&2
  exit 1
fi
n_ctx_slot=$((N_CTX / N_PARALLEL))
if [ $((n_ctx_slot % 256)) -ne 0 ] || [ "$n_ctx_slot" -lt 8192 ] || [ "$n_ctx_slot" -gt 32768 ]; then
  echo "gpu: per-slot context must be a multiple of 256 from 8192 through 32768" >&2
  exit 1
fi
if ! [[ "$LLAMA_CPP_BUILD" =~ ^b[0-9]+$ ]]; then
  echo "gpu: llama.cpp build must look like b12977" >&2
  exit 1
fi
case "$MODEL_ALIAS" in
  *[!A-Za-z0-9._-]*)
    echo "gpu: model alias has a character that cannot go in the unit file" >&2
    exit 1
    ;;
esac
case "$MODEL_URL" in
  https://*) ;;
  *)
    echo "gpu: model URL must be https" >&2
    exit 1
    ;;
esac
case "$MODEL_URL" in
  *[[:space:]]*|*"'"*)
    echo "gpu: model URL must not contain spaces or quotes" >&2
    exit 1
    ;;
esac
case "$RETAIN_MODEL_CACHE" in
  true|false) ;;
  *)
    echo "gpu: RETAIN_MODEL_CACHE must be true or false" >&2
    exit 1
    ;;
esac
case "$MODEL_VOLUME_ID" in
  ""|vol-*) ;;
  *)
    echo "gpu: model volume id is not valid" >&2
    exit 1
    ;;
esac
case "$MAX_RUNTIME_HOURS" in
  ''|*[!0-9]*)
    echo "gpu: max runtime is not a whole number" >&2
    exit 1
    ;;
esac
case "$IDLE_SHUTDOWN_MINUTES" in
  ''|*[!0-9]*)
    echo "gpu: idle limit is not a whole number" >&2
    exit 1
    ;;
esac

echo "gpu: starting watchdog before package installs and the model download"
cat > /etc/systemd/system/gpu-watchdog.service <<'EOF'
[Unit]
Description=Idle and max-runtime check for the GPU instance

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/gpu-watchdog
EOF
cat > /etc/systemd/system/gpu-watchdog.timer <<'EOF'
[Unit]
Description=Stop the GPU instance after idle time or max runtime

[Timer]
OnBootSec=1min
OnUnitActiveSec=5min
AccuracySec=30s
Unit=gpu-watchdog.service

[Install]
WantedBy=timers.target
EOF
chmod 0644 /etc/systemd/system/gpu-watchdog.service /etc/systemd/system/gpu-watchdog.timer
systemctl daemon-reload
systemctl enable --now gpu-watchdog.timer

echo "gpu: packages"
export DEBIAN_FRONTEND=noninteractive
installed=0
attempt=1
while [ "$attempt" -le 6 ]; do
  if apt-get update -y && apt-get install -y openvpn iptables curl ca-certificates openssl xfsprogs libgomp1 python3; then
    installed=1
    break
  fi
  echo "gpu: apt failed, retry ${attempt}" >&2
  attempt=$((attempt + 1))
  sleep 10
done
if [ "$installed" -ne 1 ]; then
  echo "gpu: package install failed" >&2
  exit 1
fi
if ! command -v aws >/dev/null 2>&1; then
  apt-get install -y awscli
fi

if ! systemctl cat openvpn-client@.service >/dev/null 2>&1; then
  echo "gpu: openvpn-client@.service is missing" >&2
  exit 1
fi

echo "gpu: waiting for the NVIDIA driver"
nvidia_ok=0
for _ in $(seq 1 30); do
  if nvidia-smi >/dev/null 2>&1; then
    nvidia_ok=1
    break
  fi
  sleep 2
done
if [ "$nvidia_ok" -ne 1 ]; then
  echo "gpu: nvidia-smi did not succeed" >&2
  nvidia-smi >&2 || true
  exit 1
fi

install_counter() {
  local port="$1"
  local comment="$2"
  if iptables -C INPUT -i tun0 -p tcp --dport "$port" -m comment --comment "$comment" -j ACCEPT >/dev/null 2>&1; then
    return 0
  fi
  iptables -I INPUT 1 -i tun0 -p tcp --dport "$port" -m comment --comment "$comment" -j ACCEPT
}
install_counter 1337 gpu-watch-api
install_counter 22 gpu-watch-ssh

echo "gpu: checking client ${CLIENT_NAME}"
status="$(aws ssm get-parameter --region "$AWS_REGION" \
  --name "/openvpn/clients/${CLIENT_NAME}/status" \
  --query 'Parameter.Value' --output text)"
if [ "$status" != "active" ]; then
  echo "gpu: client ${CLIENT_NAME} is not active" >&2
  exit 1
fi
assigned="$(aws ssm get-parameter --region "$AWS_REGION" \
  --name "/openvpn/clients/${CLIENT_NAME}/ip" \
  --query 'Parameter.Value' --output text)"
if [ "$assigned" != "$VPN_IP" ]; then
  echo "gpu: client ${CLIENT_NAME} is assigned ${assigned}, this stack expects ${VPN_IP}" >&2
  exit 1
fi

ssm_file() {
  local name="$1"
  local dest="$2"
  aws ssm get-parameter --region "$AWS_REGION" --name "$name" --with-decryption --output json \
    | python3 -c 'import json,sys; value=json.load(sys.stdin)["Parameter"]["Value"]; text=value if value.endswith("\n") else value+"\n"; handle=open(sys.argv[1],"w",encoding="utf-8"); handle.write(text); handle.close()' "$dest"
  chmod 0600 "$dest"
  if [ ! -s "$dest" ]; then
    echo "gpu: ${name} was empty" >&2
    exit 1
  fi
}

install -d -m 0700 /etc/openvpn/client /etc/gpu
ssm_file /openvpn/pki/ca.crt /etc/openvpn/client/ca.crt
ssm_file /openvpn/pki/tls-crypt.key /etc/openvpn/client/tls-crypt.key
ssm_file "/openvpn/secrets/clients/${CLIENT_NAME}/cert" "/etc/openvpn/client/${CLIENT_NAME}.crt"
ssm_file "/openvpn/secrets/clients/${CLIENT_NAME}/key" "/etc/openvpn/client/${CLIENT_NAME}.key"
ssm_file /openvpn/gpu/jan-api-key /etc/gpu/jan-api-key

cat > /etc/openvpn/client/gpu.conf <<EOF
client
dev tun
proto udp
remote 127.0.0.1 1194 udp
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
verify-x509-name openvpn-server name
tls-version-min 1.2
auth SHA256
data-ciphers AES-256-GCM:CHACHA20-POLY1305
verb 3
auth-nocache
ca /etc/openvpn/client/ca.crt
cert /etc/openvpn/client/${CLIENT_NAME}.crt
key /etc/openvpn/client/${CLIENT_NAME}.key
tls-crypt /etc/openvpn/client/tls-crypt.key
EOF
chmod 0600 /etc/openvpn/client/gpu.conf

echo "gpu: joining the VPN"
/usr/local/sbin/gpu-vpn-remote
systemctl enable openvpn-client@gpu.service
systemctl restart openvpn-client@gpu.service

cat > /etc/systemd/system/gpu-vpn-health.service <<'EOF'
[Unit]
Description=Keep the GPU OpenVPN client pointed at the VPN server

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/gpu-vpn-health
EOF
cat > /etc/systemd/system/gpu-vpn-health.timer <<'EOF'
[Unit]
Description=Reconnect the GPU OpenVPN client

[Timer]
OnBootSec=2min
OnUnitActiveSec=2min
AccuracySec=30s
Unit=gpu-vpn-health.service

[Install]
WantedBy=timers.target
EOF
chmod 0644 /etc/systemd/system/gpu-vpn-health.service /etc/systemd/system/gpu-vpn-health.timer
systemctl daemon-reload
systemctl enable --now gpu-vpn-health.timer

if [ -s /etc/gpu/authorized_keys ]; then
  if ! id "$SSH_USER" >/dev/null 2>&1; then
    echo "gpu: user ${SSH_USER} does not exist, so SSH keys cannot be installed" >&2
    exit 1
  fi
  home="$(getent passwd "$SSH_USER" | cut -d: -f6)"
  install -d -m 0700 -o "$SSH_USER" -g "$SSH_USER" "${home}/.ssh"
  install -m 0600 -o "$SSH_USER" -g "$SSH_USER" /etc/gpu/authorized_keys "${home}/.ssh/authorized_keys"
  cat > /etc/systemd/system/gpu-sshd.service <<'EOF'
[Unit]
Description=Bind sshd to the VPN address
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/gpu-sshd-bind
EOF
  chmod 0644 /etc/systemd/system/gpu-sshd.service
  systemctl daemon-reload
  systemctl enable gpu-sshd.service
  systemctl start --no-block gpu-sshd.service
  echo "gpu: SSH keys installed for ${SSH_USER}. sshd binds to ${VPN_IP} once the tunnel is up."
else
  echo "gpu: no SSH public keys. sshd is unchanged."
fi

echo "gpu: installing llama.cpp ${LLAMA_CPP_BUILD}"
# libggml-cuda.so is built with RUNPATH $ORIGIN. It needs
# libcudart.so.12, libcublas.so.12, and libcublasLt.so.12 in the same
# directory. Those three files are not in the binary archive. The
# release ships them in the cudart-llama archive for exactly this.
# Pointing LD_LIBRARY_PATH at a toolkit directory is not a substitute:
# the script used to accept the first directory that existed, and
# llama-server still starts, answers /health, and runs the model on
# CPU when the CUDA backend cannot load.
release="https://github.com/ggml-org/llama.cpp/releases/download/${LLAMA_CPP_BUILD}"
archive="$(mktemp)"
curl -fL --retry 8 --retry-all-errors --retry-delay 5 --connect-timeout 20 \
  -o "$archive" \
  "${release}/llama-${LLAMA_CPP_BUILD}-bin-ubuntu-cuda-12.8-x64.tar.gz"
unpack="$(mktemp -d)"
tar -xzf "$archive" -C "$unpack"
rm -f "$archive"
bin="$(find "$unpack" -type f -name llama-server -perm -0100 -print -quit)"
if [ -z "$bin" ]; then
  echo "gpu: the llama.cpp archive has no llama-server binary" >&2
  exit 1
fi
rm -rf /opt/llama.cpp
mkdir -p /opt/llama.cpp
cp -a "$(dirname "$bin")/." /opt/llama.cpp/
rm -rf "$unpack"
chmod 0755 /opt/llama.cpp/llama-server

cudart="$(mktemp)"
curl -fL --retry 8 --retry-all-errors --retry-delay 5 --connect-timeout 20 \
  -o "$cudart" \
  "${release}/cudart-llama-${LLAMA_CPP_BUILD}-bin-ubuntu-cuda-12.8-x64.tar.gz"
rt="$(mktemp -d)"
tar -xzf "$cudart" -C "$rt"
rm -f "$cudart"
for lib in libcudart.so.12 libcublas.so.12 libcublasLt.so.12; do
  src="$(find "$rt" -type f -name "$lib" -print -quit)"
  if [ -z "$src" ]; then
    echo "gpu: CUDA runtime archive has no ${lib}" >&2
    exit 1
  fi
  cp -a "$src" "/opt/llama.cpp/${lib}"
  chmod 0644 "/opt/llama.cpp/${lib}"
done
rm -rf "$rt"

export LD_LIBRARY_PATH="/opt/llama.cpp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
if ! /opt/llama.cpp/llama-server --version; then
  echo "gpu: llama-server --version failed" >&2
  exit 1
fi
if ! ldd /opt/llama.cpp/libggml-cuda.so | grep -F 'libcudart.so.12 => /opt/llama.cpp/libcudart.so.12' >/dev/null; then
  echo "gpu: libggml-cuda.so did not resolve the bundled CUDA runtime" >&2
  ldd /opt/llama.cpp/libggml-cuda.so >&2 || true
  exit 1
fi
devices="$(/opt/llama.cpp/llama-server --list-devices 2>&1 || true)"
printf '%s\n' "$devices"
if ! printf '%s\n' "$devices" | grep -Eq 'CUDA[0-9]'; then
  echo "gpu: llama-server does not see a CUDA device. Refusing to serve on the CPU." >&2
  exit 1
fi

echo "gpu: model storage"
if [ "$RETAIN_MODEL_CACHE" = "true" ]; then
  if [ -z "$MODEL_VOLUME_ID" ]; then
    echo "gpu: retain_model_cache is set but no volume id was provided" >&2
    exit 1
  fi
  token="${MODEL_VOLUME_ID//-/}"
  link="/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${token}"
  found=0
  for _ in $(seq 1 60); do
    if [ -e "$link" ]; then
      found=1
      break
    fi
    sleep 2
  done
  if [ "$found" -ne 1 ]; then
    echo "gpu: cache volume ${MODEL_VOLUME_ID} did not appear" >&2
    exit 1
  fi
  if ! blkid "$link" >/dev/null 2>&1; then
    mkfs.xfs -L gpu-models "$link"
  fi
  install -d -m 0755 /var/lib/gpu-models
  if ! mountpoint -q /var/lib/gpu-models; then
    mount "$link" /var/lib/gpu-models
  fi
  if ! grep -q '[[:space:]]/var/lib/gpu-models[[:space:]]' /etc/fstab; then
    printf '%s /var/lib/gpu-models xfs defaults,nofail 0 2\n' "$link" >> /etc/fstab
  fi
else
  install -d -m 0755 /var/lib/gpu-models
fi

df -h /var/lib/gpu-models

dest=/var/lib/gpu-models/model.gguf
url_file=/var/lib/gpu-models/model.url
url_now="$(mktemp)"
printf '%s\n' "$MODEL_URL" >"$url_now"
if [ -f "$dest" ] && [ -f "$url_file" ] && cmp -s "$url_file" "$url_now"; then
  echo "gpu: model already matches the configured URL"
  rm -f "$url_now"
else
  echo "gpu: downloading the model"
  rm -f "$dest" "${dest}.partial"
  if ! curl -fL --retry 8 --retry-all-errors --retry-delay 10 --connect-timeout 20 -C - \
    -o "${dest}.partial" "$MODEL_URL"; then
    rm -f "${dest}.partial"
    curl -fL --retry 8 --retry-all-errors --retry-delay 10 --connect-timeout 20 \
      -o "${dest}.partial" "$MODEL_URL"
  fi
  mv "${dest}.partial" "$dest"
  mv "$url_now" "$url_file"
  chmod 0600 "$dest" "$url_file"
fi

# b12977 splits --ctx-size across --parallel when the cache is not
# unified, then pads each slot up to a multiple of 256. The defaults
# are 131072 / 8 = 16384, already aligned, so the pool stays 131072.
# Qwen2.5-Coder-32B KV is 64 layers, 8 heads, head dim 128. q8_0 is
# 136 KiB per token, 17 GiB for that pool, about 39.5 GiB with the
# 21.7 GiB Q5_K_M file. A quantized V cache requires flash attention.
# Generation threads stay at b12977's physical-core default. g6e.2xlarge
# is 8 vCPU, 4 cores, 2 threads per core, so that default is 4. The
# L40S does the matmul. Sibling threads stay free for the tunnel.
cat > /etc/systemd/system/gpu-api.service <<EOF
[Unit]
Description=OpenAI-compatible API on the VPN address
After=network-online.target openvpn-client@gpu.service
Wants=openvpn-client@gpu.service

[Service]
Type=simple
Environment=LD_LIBRARY_PATH=/opt/llama.cpp
ExecStartPre=/usr/local/sbin/gpu-wait-vpn
ExecStart=/opt/llama.cpp/llama-server --model /var/lib/gpu-models/model.gguf --alias ${MODEL_ALIAS} --host ${VPN_IP} --port 1337 --api-key-file /etc/gpu/jan-api-key --ctx-size ${N_CTX} --parallel ${N_PARALLEL} --cont-batching --no-kv-unified --n-gpu-layers all --flash-attn on --cache-type-k q8_0 --cache-type-v q8_0 --no-webui
Restart=on-failure
RestartSec=15

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/gpu-api.service
systemctl daemon-reload
systemctl enable gpu-api.service
systemctl restart gpu-api.service || true

echo "gpu: waiting for the API on ${VPN_IP}:1337"
deadline=$((SECONDS + 1200))
until curl -fsS --max-time 2 "http://${VPN_IP}:1337/health" >/dev/null 2>&1; do
  if [ "$SECONDS" -ge "$deadline" ]; then
    echo "gpu: the API did not become ready. journalctl -u gpu-api shows why. The watchdog still shuts the instance down." >&2
    if [ -c /dev/console ]; then
      echo "gpu: the API did not become ready" >/dev/console || true
    fi
    exit 1
  fi
  sleep 5
done
# /dev/console is what EC2 get-console-output returns. Cloud-init's own
# log is not. The line has no key material.
ready="gpu: API is ready on ${VPN_IP}:1337"
printf '%s\n' "$ready"
if [ -c /dev/console ]; then
  printf '%s\n' "$ready" >/dev/console || true
fi
