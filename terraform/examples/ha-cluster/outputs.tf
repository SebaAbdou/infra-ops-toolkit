output "alb_dns_name" {
  description = "Public DNS name of the load balancer."
  value       = aws_lb.this.dns_name
}

output "site_url" {
  description = "URL the web tier is reachable on."
  value       = "http://${aws_lb.this.dns_name}"
}

output "web_instance_ids" {
  description = "Web tier instance IDs."
  value       = module.web.instance_ids
}

output "jenkins_private_ip" {
  description = "Jenkins controller private IP. Reach the UI by port-forwarding through SSM."
  value       = one(module.jenkins.private_ips)
}

output "jenkins_port_forward_command" {
  description = "Open the Jenkins UI on localhost:8080 without exposing it."
  value = join(" ", [
    "aws ssm start-session --region ${var.region}",
    "--target ${one(module.jenkins.instance_ids)}",
    "--document-name AWS-StartPortForwardingSession",
    "--parameters '{\"portNumber\":[\"8080\"],\"localPortNumber\":[\"8080\"]}'",
  ])
}

output "salt_master_private_ip" {
  description = "Salt master private IP — pass this to install_salt_minion.sh on new hosts."
  value       = one(module.salt_master.private_ips)
}

output "nat_public_ips" {
  description = "Addresses outbound traffic from private subnets appears from — allowlist these upstream."
  value       = module.network.nat_public_ips
}

output "ansible_inventory" {
  description = "Every tier as an Ansible inventory structure, ready to write out as YAML."
  value = merge(
    module.web.ansible_inventory,
    module.jenkins.ansible_inventory,
    module.salt_master.ansible_inventory,
  )
}
