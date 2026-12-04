# On-demand GPU model server. State is in the same bucket as infra/vpn,
# under a different key, locked with OpenTofu's S3 lockfile. Destroying
# this stack does not destroy the VPN server, the client certificate, or
# the API key parameter. There is no Elastic IP.

terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.72.0"
    }
  }

  backend "s3" {
    bucket       = "openvpn-tfstate-457504029722"
    key          = "gpu/terraform.tfstate"
    region       = "us-west-2"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region              = var.aws_region
  allowed_account_ids = [var.account_id]

  default_tags {
    tags = {
      Project   = "openvpn"
      Stack     = "gpu"
      ManagedBy = "opentofu"
    }
  }
}
