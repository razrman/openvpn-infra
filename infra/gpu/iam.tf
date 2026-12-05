data "aws_iam_policy_document" "gpu_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "gpu" {
  name                 = "openvpn-gpu"
  description          = "GPU model server. Session Manager, its own VPN client material, and the Jan API key."
  assume_role_policy   = data.aws_iam_policy_document.gpu_assume.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.gpu.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "gpu" {
  name   = "openvpn-gpu"
  role   = aws_iam_role.gpu.id
  policy = data.aws_iam_policy_document.gpu.json
}

resource "aws_iam_instance_profile" "gpu" {
  name = "openvpn-gpu"
  role = aws_iam_role.gpu.name
}

data "aws_iam_policy_document" "gpu" {
  # This client's certificate and key, the CA certificate, the shared
  # tls-crypt key, and the API key. Not the CA key, and not any other
  # client's key. The VPN instance role cannot read these secrets either.
  statement {
    sid    = "GpuMaterial"
    effect = "Allow"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
    ]
    resources = [
      "arn:aws:ssm:${var.aws_region}:${var.account_id}:parameter/openvpn/clients/${var.client_name}/ip",
      "arn:aws:ssm:${var.aws_region}:${var.account_id}:parameter/openvpn/clients/${var.client_name}/status",
      "arn:aws:ssm:${var.aws_region}:${var.account_id}:parameter/openvpn/gpu/jan-api-key",
      "arn:aws:ssm:${var.aws_region}:${var.account_id}:parameter/openvpn/pki/ca.crt",
      "arn:aws:ssm:${var.aws_region}:${var.account_id}:parameter/openvpn/pki/tls-crypt.key",
      "arn:aws:ssm:${var.aws_region}:${var.account_id}:parameter/openvpn/secrets/clients/${var.client_name}/cert",
      "arn:aws:ssm:${var.aws_region}:${var.account_id}:parameter/openvpn/secrets/clients/${var.client_name}/key",
    ]
  }

  statement {
    sid    = "SsmKms"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:DescribeKey",
    ]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${var.aws_region}.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [var.account_id]
    }
  }

  # The client config is pointed at the VPN server's current private
  # address. DescribeInstances cannot be limited to one instance id.
  statement {
    sid       = "FindVpnServer"
    effect    = "Allow"
    actions   = ["ec2:DescribeInstances"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.aws_region]
    }
  }

  # Spot will not accept instance_initiated_shutdown_behavior, so a
  # guest shutdown would only stop the instance and leave the root disk.
  # The watchdog calls TerminateInstances on this instance. Name and
  # Stack are the tags this stack sets. The VPN instance is Name=openvpn
  # and Stack=vpn, so this statement does not cover it.
  statement {
    sid     = "TerminateThisGpu"
    effect  = "Allow"
    actions = ["ec2:TerminateInstances"]
    resources = [
      "arn:aws:ec2:${var.aws_region}:${var.account_id}:instance/*",
    ]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Name"
      values   = ["openvpn-gpu"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Stack"
      values   = ["gpu"]
    }
  }
}
