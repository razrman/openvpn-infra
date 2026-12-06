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
  description = "GPU instance type. g6e.2xlarge (1x L40S 48 GB, 8 vCPU, 64 GB RAM). The account spot quota is 8 vCPU, which this uses fully, so never launch a second one."
  default     = "g6e.2xlarge"

  validation {
    condition     = var.instance_type == "g6e.2xlarge"
    error_message = "instance_type must be g6e.2xlarge."
  }
}

variable "spot_max_price" {
  type        = string
  description = "Maximum spot price per hour. g6e.2xlarge spot in us-west-2a was about 0.59 on 2026-12-06. The default bid is 1.00. Above the cap, the launch fails. This stack does not launch any other way."
  default     = "1.00"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]{1,4})?$", var.spot_max_price)) && tonumber(var.spot_max_price) > 0 && tonumber(var.spot_max_price) <= 2.5
    error_message = "spot_max_price must be a price per hour from just above 0 through 2.50. g6e.2xlarge spot in us-west-2a was about 0.59 on 2026-12-06, and the default bid is 1.00."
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
  description = "HTTPS URL of one GGUF file. The default is the official Qwen Qwen2.5-Coder-32B-Instruct Q5_K_M, qwen2.5-coder-32b-instruct-q5_k_m.gguf, 23262156992 bytes. GPU Infra up reads GPU_MODEL_URL when that repository variable is set."
  default     = "https://huggingface.co/Qwen/Qwen2.5-Coder-32B-Instruct-GGUF/resolve/main/qwen2.5-coder-32b-instruct-q5_k_m.gguf"

  validation {
    condition     = can(regex("^https://[A-Za-z0-9._~:/?#\\[\\]!$&'()*+,;=%-]+$", var.model_url)) && !strcontains(var.model_url, "@") && !strcontains(var.model_url, " ") && !strcontains(lower(var.model_url), "token=") && !strcontains(lower(var.model_url), "sig=")
    error_message = "model_url must be an https URL without spaces or embedded credentials."
  }
}

variable "model_alias" {
  type        = string
  description = "Model id returned by /v1/models and accepted by /v1/chat/completions."
  default     = "qwen2.5-coder-32b-instruct"

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]{1,64}$", var.model_alias))
    error_message = "model_alias must be 1 to 64 characters of letters, digits, dot, underscore, or hyphen."
  }
}

variable "n_parallel" {
  type        = number
  description = "llama-server slot count (--parallel). The default is 8, with continuous batching, so concurrent requests share one decode batch. b12977 splits n_ctx across these slots when the KV cache is not unified. GPU Infra up reads GPU_N_PARALLEL when that repository variable is set."
  default     = 8

  validation {
    condition     = var.n_parallel >= 1 && var.n_parallel <= 16 && floor(var.n_parallel) == var.n_parallel
    error_message = "n_parallel must be a whole number from 1 through 16."
  }
}

variable "n_ctx" {
  type        = number
  description = "Total llama-server KV pool (--ctx-size), shared across n_parallel slots. b12977 gives each slot n_ctx / n_parallel when the cache is not unified, then pads that share to a multiple of 256. The default 131072 is 8 slots of 16384. Qwen2.5-Coder-32B KV is 64 layers, 8 heads, head dim 128: f16 is 256 KiB per token and q8_0 is 136 KiB. 131072 tokens of q8_0 is 17 GiB, about 39.5 GiB with the 21.7 GiB Q5_K_M file and the CUDA workspace, inside the L40S 46 GB. GPU Infra up reads GPU_N_CTX when that repository variable is set."
  default     = 131072

  validation {
    condition     = var.n_ctx >= 8192 && var.n_ctx <= 131072 && floor(var.n_ctx) == var.n_ctx && floor(var.n_ctx / 256) * 256 == var.n_ctx
    error_message = "n_ctx must be a multiple of 256 from 8192 through 131072."
  }
}

variable "llama_cpp_build" {
  type        = string
  description = "llama.cpp release tag. Boot installs llama-<build>-bin-ubuntu-cuda-12.8-x64.tar.gz and the matching cudart-llama archive (libcudart.so.12, libcublas.so.12, libcublasLt.so.12) beside the binary. b12977 is the build the project's latest release pointed at on 2026-12-04. The 13.5 build is not used."
  default     = "b12977"

  validation {
    condition     = can(regex("^b[0-9]+$", var.llama_cpp_build))
    error_message = "llama_cpp_build must look like b12977."
  }
}

variable "root_volume_gb" {
  type        = number
  description = "Root gp3 size. It is deleted with the instance. It must be at least the AMI snapshot, and 40 GB larger than that when the model is stored on the root disk. The default leaves room for a Deep Learning AMI snapshot plus the default 23 GB model."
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
  description = "Terminate the instance this many hours after boot, including model download. 0 disables the limit. The watchdog calls TerminateInstances. GPU Infra up reads GPU_MAX_RUNTIME_HOURS when that repository variable is set."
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
