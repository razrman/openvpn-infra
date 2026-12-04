# Deep Learning Base GPU AMI, x86_64, Ubuntu 24.04. Amazon publishes the
# NVIDIA driver and CUDA on this image, including G6e. Ubuntu 24.04 is
# the glibc the published llama.cpp CUDA 12.8 binary needs. Amazon Linux
# 2023 is too old for that binary. The id is not a secret.
#
# A Packer image is not built. The AMI already has the driver and CUDA.
# The long part of boot is the model download, and the model is a
# variable, so it does not belong in an image that would keep costing
# snapshot storage while the GPU is off. The optional model volume is
# how a later boot skips that download.

data "aws_ami" "dlami" {
  owners      = ["amazon"]
  most_recent = true

  filter {
    name   = "name"
    values = ["Deep Learning Base OSS Nvidia Driver GPU AMI (Ubuntu 24.04) *"]
  }

  filter {
    name   = "architecture"
    values = ["x86_64"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }

  filter {
    name   = "root-device-type"
    values = ["ebs"]
  }

  filter {
    name   = "state"
    values = ["available"]
  }
}
