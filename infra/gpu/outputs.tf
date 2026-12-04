output "instance_id" {
  description = "Instance id. Readiness is the console line gpu: API is ready, or curl http://10.8.0.14:1337/health from a VPN client. The public address is not a stable endpoint and is not an Elastic IP."
  value       = aws_instance.gpu.id
}

output "vpc_private_ip" {
  description = "Address of the instance in the default VPC. Clients do not use this. They use vpn_ip."
  value       = aws_instance.gpu.private_ip
}

output "public_ip" {
  description = "Subnet public IPv4. It changes on every launch and is released when the instance is terminated. Do not put this in a client profile or a firewall rule."
  value       = aws_instance.gpu.public_ip
}

output "vpn_ip" {
  description = "Static tunnel address. The API and sshd bind here."
  value       = var.vpn_ip
}

output "api_base" {
  description = "OpenAI-compatible base URL, reachable only across the tunnel."
  value       = "http://${var.vpn_ip}:1337/v1"
}

output "model_alias" {
  description = "Model id for /v1/chat/completions."
  value       = var.model_alias
}

output "model_url" {
  description = "GGUF downloaded at boot. Not a secret."
  value       = var.model_url
}

output "jan_api_key_parameter" {
  description = "SSM SecureString holding the bearer token. This output is the name. The value is not in state and is not an output."
  value       = "/openvpn/gpu/jan-api-key"
}

output "client_name" {
  description = "OpenVPN client name this instance presents."
  value       = var.client_name
}

output "ssh_user" {
  description = "Account that receives VPN_SSH_AUTHORIZED_KEYS. The image is Ubuntu."
  value       = "ubuntu"
}

output "ami_id" {
  description = "Deep Learning Base GPU AMI a new instance would use. A running instance ignores a newer image until that instance is replaced."
  value       = data.aws_ami.dlami.id
}

output "security_group_id" {
  description = "Security group. No public ingress."
  value       = aws_security_group.gpu.id
}

output "instance_market_type" {
  description = "Always spot. The instance precondition rejects any other market type."
  value       = local.instance_market_type
}

output "model_volume_id" {
  description = "Model cache volume, or an empty string when retain_model_cache is false."
  value       = local.model_volume_id
}

output "subnet_id" {
  description = "Default-VPC subnet in instance_az."
  value       = data.aws_subnets.default_public.ids[0]
}
