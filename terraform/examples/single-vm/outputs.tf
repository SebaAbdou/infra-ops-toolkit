output "instance_id" {
  description = "EC2 instance ID."
  value       = one(module.web.instance_ids)
}

output "public_ip" {
  description = "Public IPv4 address."
  value       = one(module.web.public_ips)
}

output "ssm_session_command" {
  description = "Open a shell without any inbound port."
  value       = "aws ssm start-session --region ${var.region} --target ${one(module.web.instance_ids)}"
}

output "site_url" {
  description = "URL the Nginx installer serves on."
  value       = "http://${one(module.web.public_ips)}"
}

output "cloud_init_status_command" {
  description = "Check that first-boot provisioning finished."
  value       = "cloud-init status --wait && cat /etc/infra-ops-toolkit-release"
}

output "user_data_size_bytes" {
  description = "Rendered cloud-config size — EC2 caps user-data at 16 KiB."
  value       = module.bootstrap.user_data_size_bytes
}
