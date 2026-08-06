variable "region" {
  description = "AWS region."
  type        = string
  default     = "eu-west-3"
}

variable "name" {
  description = "Name prefix for the cluster."
  type        = string
  default     = "iot-cluster"
}

variable "environment" {
  description = "Environment tag."
  type        = string
  default     = "staging"
}

variable "owner" {
  description = "Owner tag."
  type        = string
  default     = "unassigned"
}

variable "vpc_cidr" {
  description = "VPC CIDR."
  type        = string
  default     = "10.30.0.0/16"
}

variable "web_instance_count" {
  description = "Instances in the web tier. Two is the minimum for an HA claim."
  type        = number
  default     = 2

  validation {
    condition     = var.web_instance_count >= 2
    error_message = "This example exists to demonstrate HA; use the single-vm example for one instance."
  }
}

variable "web_instance_type" {
  description = "Web tier instance type."
  type        = string
  default     = "t3.small"
}

variable "jenkins_instance_type" {
  description = "Jenkins controller instance type. Java heap plus OS overhead needs 4 GiB minimum."
  type        = string
  default     = "t3.medium"
}

variable "salt_instance_type" {
  description = "Salt master instance type."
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

variable "site_domain" {
  description = "Domain the web tier serves."
  type        = string
  default     = "demo.example.com"
}

variable "toolkit_ref" {
  description = "Git ref of the toolkit to check out."
  type        = string
  default     = "main"
}

variable "enable_deletion_protection" {
  description = "Protect the load balancer from accidental terraform destroy."
  type        = bool
  default     = false
}
