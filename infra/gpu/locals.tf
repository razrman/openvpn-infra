locals {
  # Hardcoded so a plan fails if this is changed to anything else.
  instance_market_type = "spot"

  # Snapshot size of the AMI root volume. The instance refuses to launch
  # with a smaller disk. ebs is a single nested block on this data source.
  ami_root_device = one([
    for mapping in data.aws_ami.dlami.block_device_mappings : mapping
    if mapping.device_name == data.aws_ami.dlami.root_device_name
  ])
  ami_root_gb = tonumber(local.ami_root_device.ebs.volume_size)

  model_volume_id = try(aws_ebs_volume.model_cache[0].id, "")

  # b12977: n_ctx_seq = n_ctx / n_parallel, then padded up to a multiple
  # of 256, when the KV cache is not unified. The slot share has to
  # already be that multiple, and it has to hold the long prompt.
  # 32768 is the trained window of Qwen2.5-Coder-32B without YaRN.
  n_ctx_slot = floor(var.n_ctx / var.n_parallel)

  user_data_script = templatefile("${path.module}/templates/user-data.sh.tftpl", {
    boot_script           = file("${path.module}/files/boot.sh")
    watchdog_script       = file("${path.module}/files/gpu-watchdog.sh")
    vpn_remote_script     = file("${path.module}/files/gpu-vpn-remote.sh")
    vpn_health_script     = file("${path.module}/files/gpu-vpn-health.sh")
    wait_vpn_script       = file("${path.module}/files/gpu-wait-vpn.sh")
    sshd_bind_script      = file("${path.module}/files/gpu-sshd-bind.sh")
    vpn_ip                = var.vpn_ip
    client_name           = var.client_name
    aws_region            = var.aws_region
    model_url             = var.model_url
    model_alias           = var.model_alias
    n_ctx                 = var.n_ctx
    n_parallel            = var.n_parallel
    llama_cpp_build       = var.llama_cpp_build
    idle_shutdown_minutes = var.idle_shutdown_minutes
    max_runtime_hours     = var.max_runtime_hours
    retain_model_cache    = var.retain_model_cache
    model_volume_id       = local.model_volume_id
    ssh_authorized_keys   = var.ssh_authorized_keys
  })

  # The shell script is larger than EC2's 16KB user-data limit. The
  # instance receives a gzip wrapper and unpacks it at boot. The wrapper
  # does not contain certificates or the API key.
  user_data = join("", [
    "#!/bin/bash\n",
    "set -euo pipefail\n",
    "base64 -d <<'GPU_USER_DATA_GZ' | gunzip | bash\n",
    base64gzip(local.user_data_script),
    "\nGPU_USER_DATA_GZ\n",
  ])
}
