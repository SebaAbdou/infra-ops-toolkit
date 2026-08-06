output "instance_ids" {
  description = "IDs of the created instances."
  value       = aws_instance.this[*].id
}

output "instance_names" {
  description = "Name tags of the created instances."
  value       = [for i in range(var.instance_count) : local.name_for[i]]
}

output "private_ips" {
  description = "Private IPv4 addresses."
  value       = aws_instance.this[*].private_ip
}

output "public_ips" {
  description = "Public IPv4 addresses (Elastic IPs when assign_elastic_ip is set, otherwise auto-assigned)."
  value       = var.assign_elastic_ip ? aws_eip.this[*].public_ip : aws_instance.this[*].public_ip
}

output "availability_zones" {
  description = "Availability zone each instance landed in."
  value       = aws_instance.this[*].availability_zone
}

output "security_group_id" {
  description = "ID of the security group this module created."
  value       = aws_security_group.this.id
}

output "iam_role_arn" {
  description = "ARN of the instance role (null when create_instance_profile is false)."
  value       = try(aws_iam_role.this[0].arn, null)
}

output "ami_id" {
  description = "AMI the instances were launched from."
  value       = local.ami_id
}

output "ansible_inventory" {
  description = <<-EOT
    Instances rendered as an Ansible inventory group, ready to merge into a
    static inventory or emit from a local_file resource.
  EOT
  value = {
    (var.role) = {
      hosts = {
        for i in range(var.instance_count) : local.name_for[i] => {
          ansible_host = var.associate_public_ip || var.assign_elastic_ip ? (
            var.assign_elastic_ip ? aws_eip.this[i].public_ip : aws_instance.this[i].public_ip
          ) : aws_instance.this[i].private_ip
          ansible_port = var.ssh_port
        }
      }
    }
  }
}
