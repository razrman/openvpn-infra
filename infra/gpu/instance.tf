resource "aws_instance" "gpu" {
  ami           = data.aws_ami.dlami.id
  instance_type = var.instance_type
  subnet_id     = data.aws_subnets.default_public.ids[0]

  vpc_security_group_ids = [aws_security_group.gpu.id]
  iam_instance_profile   = aws_iam_instance_profile.gpu.name

  # A subnet public address, not an Elastic IP. It is released when the
  # instance is terminated, including a spot interruption and the guest
  # shutdown the watchdog uses. Turning the flag off is ForceNew.
  associate_public_ip_address = true
  source_dest_check           = true

  # Do not set instance_initiated_shutdown_behavior. This stack is
  # spot-only. Provider 6.72.0 puts the value on RunInstances and then
  # calls ModifyInstanceAttribute. AWS accepts the launch and rejects
  # the modify for a spot instance, so apply fails after the instance
  # is already running. The watchdog calls TerminateInstances. Omitting
  # the argument leaves that post-create modify untriggered.

  user_data                   = local.user_data
  user_data_replace_on_change = true

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_gb
    encrypted             = true
    delete_on_termination = true
  }

  # Spot only. One-time plus terminate: interruption ends the instance
  # and does not request a replacement. RunInstances accepts this and
  # still records a spot request id. Destroy cancels that request. The
  # older RequestSpotInstances API is not used.
  instance_market_options {
    market_type = local.instance_market_type

    spot_options {
      instance_interruption_behavior = "terminate"
      max_price                      = var.spot_max_price
      spot_instance_type             = "one-time"
    }
  }

  tags = {
    Name = "openvpn-gpu"
  }

  timeouts {
    create = "25m"
    delete = "20m"
  }

  lifecycle {
    # A newer Deep Learning AMI must not replace a box that is already
    # up. The next create, after this instance is replaced or destroyed,
    # reads the data source again.
    ignore_changes = [ami]

    precondition {
      condition     = length(local.user_data) <= 16384
      error_message = "user-data is ${length(local.user_data)} bytes. EC2 accepts 16384."
    }

    precondition {
      condition     = var.root_volume_gb >= local.ami_root_gb
      error_message = "root_volume_gb (${var.root_volume_gb}) is smaller than the DLAMI root snapshot (${local.ami_root_gb} GB)."
    }

    precondition {
      condition     = var.retain_model_cache || var.root_volume_gb >= local.ami_root_gb + 40
      error_message = "The model is stored on the root disk. root_volume_gb must be at least 40 GB larger than the AMI snapshot (${local.ami_root_gb} GB). Raise root_volume_gb, or set retain_model_cache."
    }

    precondition {
      condition     = local.instance_market_type == "spot"
      error_message = "The GPU instance must be spot. This stack has no other launch type."
    }

    precondition {
      condition = (
        local.n_ctx_slot * var.n_parallel == var.n_ctx &&
        local.n_ctx_slot == floor(local.n_ctx_slot / 256) * 256 &&
        local.n_ctx_slot >= 8192 &&
        local.n_ctx_slot <= 32768
      )
      error_message = "Each slot receives n_ctx / n_parallel tokens. That share must be a multiple of 256 from 8192 through 32768, and n_ctx must divide with no remainder. b12977 pads a non-unified slot up to a multiple of 256. 32768 is the trained context of Qwen2.5-Coder-32B without YaRN."
    }

    postcondition {
      condition     = self.instance_lifecycle == "spot"
      error_message = "The GPU instance was not spot. This stack refuses any other launch type."
    }
  }
}

# Survives GPU Infra down only when retain_model_cache is true. The down
# workflow then destroys every other resource and leaves this one. Spot
# interruption also leaves it, because it is not the root volume.
resource "aws_ebs_volume" "model_cache" {
  count = var.retain_model_cache ? 1 : 0

  availability_zone = var.instance_az
  size              = var.model_volume_gb
  type              = "gp3"
  encrypted         = true

  tags = {
    Name = "openvpn-gpu-models"
  }
}

resource "aws_volume_attachment" "model_cache" {
  count = var.retain_model_cache ? 1 : 0

  device_name = "/dev/sdf"
  volume_id   = aws_ebs_volume.model_cache[0].id
  instance_id = aws_instance.gpu.id
}
