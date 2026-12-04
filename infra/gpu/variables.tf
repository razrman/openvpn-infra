variable "aws_region" {
  type        = string
  description = "Region for every regional resource. The backend block in versions.tf repeats this."
  default     = "us-west-2"
}

variable "account_id" {
  type        = string
  description = "AWS account. The provider refuses to run anywhere else."
  default     = "457504029722"
}

variable "default_vpc_id" {
  type        = string
  description = "Account default VPC. The instance is placed in a public subnet of this VPC. The stack does not create or delete the VPC."
  default     = "vpc-02297ce9cfb0e105d"
}

variable "instance_az" {
  type        = string
  description = "Availability zone for the instance and, when retained, the model volume. g6e.2xlarge spot in us-west-2a is the capacity this stack is sized for. A retained volume cannot move to another zone without a snapshot."
  default     = "us-west-2a"
}

variable "instance_type" {
  type        = string
  description = "GPU instance type. The account spot quota used here is 8 vCPU, which is exactly one g6e.2xlarge (1x L40S, 48 GB). Do not launch a second one."
  default     = "g6e.2xlarge"

  validation {
    condition     = var.instance_type == "g6e.2xlarge"
    error_message = "instance_type must be g6e.2xlarge. The spot quota is 8 vCPU, which is this size and no larger."
  }
}

variable "use_spot" {
  type        = bool
  description = "Launch a one-time spot instance that terminates on interruption. Set false to pay on-demand instead. GPU Infra up reads GPU_USE_SPOT when that repository variable is set."
  default     = true
}

variable "spot_max_price" {
  type        = string
  description = "Maximum spot price per hour. The us-west-2 price is about 0.65. The default stops a spike from bidding up toward the on-demand price. Empty is not accepted. Set use_spot to false to pay on-demand."
  default     = "1.00"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]{1,4})?$", var.spot_max_price)) && tonumber(var.spot_max_price) > 0 && tonumber(var.spot_max_price) <= 2.5
    error_message = "spot_max_price must be a price per hour from just above 0 through 2.50. On-demand is about 2.24. Set use_spot to false instead of raising this above the spot market."
  }
}

variable "client_name" {
  type        = string
  description = "OpenVPN client name. scripts/openvpn-client.sh add must have created this name before GPU Infra up."
  default     = "gpu-server"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,31}$", var.client_name))
    error_message = "client_name must match the OpenVPN client script: a letter, then lowercase letters, digits, or hyphens, at most 32 characters."
  }
}

variable "vpn_ip" {
  type        = string
  description = "Static tunnel address for client_name. The server pushes it. The API and sshd bind to it."
  default     = "10.8.0.14"

  validation {
    condition     = contains([for n in range(10, 200) : cidrhost("10.8.0.0/24", n)], var.vpn_ip)
    error_message = "vpn_ip must be a static client address from 10.8.0.10 through 10.8.0.199."
  }
}

variable "model_url" {
  type        = string
  description = "HTTPS URL of one GGUF file. The default is Qwen2.5-32B-Instruct Q5_K_M from bartowski, about 22 GB, which fits a 48 GB L40S with context to spare. GPU Infra up reads GPU_MODEL_URL when that repository variable is set."
  default     = "https://huggingface.co/bartowski/Qwen2.5-32B-Instruct-GGUF/resolve/main/Qwen2.5-32B-Instruct-Q5_K_M.gguf"

  validation {
    condition     = can(regex("^https://[A-Za-z0-9._~:/?#\\[\\]!$&'()*+,;=%-]+$", var.model_url)) && !strcontains(var.model_url, "@") && !strcontains(var.model_url, " ") && !strcontains(lower(var.model_url), "token=") && !strcontains(lower(var.model_url), "sig=")
    error_message = "model_url must be an https URL without spaces or embedded credentials."
  }
}

variable "model_alias" {
  type        = string
  description = "Model id returned by /v1/models and accepted by /v1/chat/completions."
  default     = "qwen2.5-32b-instruct"

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]{1,64}$", var.model_alias))
    error_message = "model_alias must be 1 to 64 characters of letters, digits, dot, underscore, or hyphen."
  }
}

variable "n_ctx" {
  type        = number
  description = "llama-server context length. 16384 is about 4 GB of KV cache for the default model, on top of about 22 GB of weights, on a 48 GB GPU."
  default     = 16384

  validation {
    condition     = var.n_ctx >= 512 && var.n_ctx <= 32768 && floor(var.n_ctx) == var.n_ctx
    error_message = "n_ctx must be a whole number from 512 through 32768."
  }
}

variable "llama_cpp_build" {
  type        = string
  description = "llama.cpp release tag whose Ubuntu CUDA 12.8 tarball is installed. b12977 is the build the project's latest release pointed at on 2026-12-04. The asset name is llama-<build>-bin-ubuntu-cuda-12.8-x64.tar.gz. The 12.8 build matches the driver on the Deep Learning Base AMI. The 13.5 build is not used."
  default     = "b12977"

  validation {
    condition     = can(regex("^b[0-9]+$", var.llama_cpp_build))
    error_message = "llama_cpp_build must look like b12977."
  }
}

variable "root_volume_gb" {
  type        = number
  description = "Root gp3 size. It is deleted with the instance. It must be at least the AMI snapshot, and 40 GB larger than that when the model is stored on the root disk. The default leaves room for a Deep Learning AMI snapshot plus the default 22 GB model."
  default     = 200

  validation {
    condition     = var.root_volume_gb >= 100 && var.root_volume_gb <= 2048 && floor(var.root_volume_gb) == var.root_volume_gb
    error_message = "root_volume_gb must be a whole number from 100 through 2048."
  }
}

variable "retain_model_cache" {
  type        = bool
  description = "Keep a separate gp3 volume for the GGUF across GPU Infra down and across spot interruption. The default deletes every disk with the instance. GPU Infra up and GPU Infra down both read GPU_RETAIN_MODEL_CACHE. Down keeps the volume only when this is true."
  default     = false
}

variable "model_volume_gb" {
  type        = number
  description = "Size of the optional model volume. Ignored when retain_model_cache is false. 100 GB holds the default model and one alternate quant."
  default     = 100

  validation {
    condition     = var.model_volume_gb >= 40 && var.model_volume_gb <= 2048 && floor(var.model_volume_gb) == var.model_volume_gb
    error_message = "model_volume_gb must be a whole number from 40 through 2048."
  }
}

variable "max_runtime_hours" {
  type        = number
  description = "Shut the instance down this many hours after boot, including model download. 0 disables the limit. The guest shutdown terminates the instance. GPU Infra up reads GPU_MAX_RUNTIME_HOURS when that repository variable is set."
  default     = 8

  validation {
    condition     = var.max_runtime_hours >= 0 && var.max_runtime_hours <= 72 && floor(var.max_runtime_hours) == var.max_runtime_hours
    error_message = "max_runtime_hours must be a whole number from 0 through 72. 0 disables the limit."
  }
}

variable "idle_shutdown_minutes" {
  type        = number
  description = "After the API is healthy, shut down when tun0 has seen no TCP 1337 or TCP 22 packets, and no established session on those ports, for this many minutes. 0 disables the idle check. The max runtime still applies. GPU Infra up reads GPU_IDLE_SHUTDOWN_MINUTES when that repository variable is set."
  default     = 60

  validation {
    condition     = var.idle_shutdown_minutes >= 0 && var.idle_shutdown_minutes <= 1440 && floor(var.idle_shutdown_minutes) == var.idle_shutdown_minutes
    error_message = "idle_shutdown_minutes must be a whole number from 0 through 1440. 0 disables the idle check."
  }
}

variable "ssh_authorized_keys" {
  type        = string
  description = "OpenSSH public keys for ubuntu, one per line. Empty leaves sshd unchanged. GPU Infra up passes the VPN_SSH_AUTHORIZED_KEYS repository variable, the same keys as the VPN server. Do not commit a private key."
  default     = ""
}
