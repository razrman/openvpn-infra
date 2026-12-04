# The account default VPC. This stack does not create a VPC, a subnet,
# an internet gateway, a route table, or an Elastic IP. The instance
# gets a subnet public address so it can reach SSM, apt, GitHub, and
# Hugging Face. That address is released when the instance is terminated.
data "aws_vpc" "default" {
  id = var.default_vpc_id
}

data "aws_subnets" "default_public" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }

  filter {
    name   = "availability-zone"
    values = [var.instance_az]
  }
}

# No ingress. The API and SSH listen on the tunnel interface, which is
# decrypted inside the guest. The security group never sees those
# packets. The client dials the VPN server, and the stateful group
# allows the return traffic.
resource "aws_security_group" "gpu" {
  name                   = "openvpn-gpu"
  description            = "GPU model server. No public ingress. API and SSH are on the VPN interface only."
  vpc_id                 = data.aws_vpc.default.id
  revoke_rules_on_delete = true

  egress {
    description = "Outbound to SSM, apt, the VPN server private address, GitHub, and Hugging Face. No NAT gateway."
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "openvpn-gpu"
  }

  timeouts {
    delete = "20m"
  }

  lifecycle {
    precondition {
      condition     = data.aws_vpc.default.cidr_block == "172.31.0.0/16"
      error_message = "Refusing to use ${data.aws_vpc.default.id}: its CIDR is ${data.aws_vpc.default.cidr_block}, not 172.31.0.0/16."
    }

    precondition {
      condition     = length(data.aws_subnets.default_public.ids) > 0
      error_message = "The default VPC has no subnet in ${var.instance_az}."
    }
  }
}
