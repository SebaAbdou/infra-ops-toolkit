variable "region" {
  description = "AWS region."
  type        = string
  default     = "eu-west-3"
}

variable "name" {
  description = "Name prefix for everything this example creates."
  type        = string
  default     = "iot-demo"
}

variable "environment" {
  description = "Environment tag."
  type        = string
  default     = "demo"
}

variable "owner" {
  description = "Owner tag — who to ask before deleting this."
  type        = string
  default     = "unassigned"
}

variable "instance_type" {
  description = "EC2 instance type."
  type        = string
  default     = "t3.small"
}

variable "admin_user" {
  description = "Unprivileged admin account created by cloud-init."
  type        = string
  default     = "opsadmin"
}

variable "ssh_public_keys" {
  description = "SSH public keys authorised for admin_user."
  type        = list(string)
}

variable "ssh_allowed_cidrs" {
  description = "CIDRs allowed to reach SSH. Leave empty and use SSM Session Manager instead."
  type        = list(string)
  default     = []
}

variable "site_domain" {
  description = "Domain the Nginx installer provisions a virtual host for."
  type        = string
  default     = "demo.example.com"
}

variable "toolkit_ref" {
  description = "Git ref of the toolkit to check out. Pin to a tag for reproducible builds."
  type        = string
  default     = "main"
}
