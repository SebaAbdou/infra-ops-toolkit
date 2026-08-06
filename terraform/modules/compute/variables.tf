variable "name" {
  description = "Name prefix for the instances and their security group."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,30}[a-z0-9]$", var.name))
    error_message = "name must be 3-32 lowercase alphanumerics or hyphens, starting with a letter."
  }
}

variable "role" {
  description = "Free-form role tag, e.g. web, jenkins, salt-master. Used for inventory and targeting."
  type        = string
  default     = "generic"
}

variable "vpc_id" {
  description = "VPC the instances are launched into."
  type        = string
}

variable "subnet_ids" {
  description = "Subnets to distribute instances across, round-robin."
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) > 0
    error_message = "At least one subnet is required."
  }
}

variable "instance_count" {
  description = "How many instances to create."
  type        = number
  default     = 1

  validation {
    condition     = var.instance_count >= 0 && var.instance_count <= 50
    error_message = "instance_count must be between 0 and 50."
  }
}

variable "instance_type" {
  description = "EC2 instance type."
  type        = string
  default     = "t3.small"
}

variable "architecture" {
  description = "CPU architecture for the AMI lookup: x86_64 or arm64."
  type        = string
  default     = "x86_64"

  validation {
    condition     = contains(["x86_64", "arm64"], var.architecture)
    error_message = "architecture must be x86_64 or arm64."
  }
}

variable "ami_id" {
  description = <<-EOT
    Explicit AMI ID. Leave null to look one up from ami_name_filter, but pin
    it in production — a lookup with most_recent = true means an upstream
    image release changes what your next apply builds.
  EOT
  type        = string
  default     = null
}

variable "ami_owner" {
  description = "AWS account that owns the AMI. Canonical = 099720109477, Rocky = 792107900819, Amazon = amazon."
  type        = string
  default     = "099720109477"
}

variable "ami_name_filter" {
  description = "Name glob for the AMI lookup. Default tracks Ubuntu 24.04 LTS."
  type        = string
  default     = "ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"
}

variable "key_name" {
  description = "EC2 key pair name. Optional when SSM Session Manager is the access path."
  type        = string
  default     = null
}

variable "user_data" {
  description = "cloud-init payload — normally the user_data output of the bootstrap module."
  type        = string
  default     = null
  sensitive   = true
}

variable "user_data_replace_on_change" {
  description = <<-EOT
    Replace the instance when user_data changes. True is the honest default
    for immutable infrastructure: cloud-init only runs on first boot, so an
    edited payload that does not replace the instance has no effect at all.
  EOT
  type        = bool
  default     = true
}

variable "ssh_port" {
  description = "Port the SSH ingress rule opens."
  type        = number
  default     = 22
}

variable "ssh_allowed_cidrs" {
  description = <<-EOT
    CIDRs allowed to reach the SSH port. Empty means no SSH ingress at all,
    which is the right answer when access goes through SSM Session Manager.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = !contains(var.ssh_allowed_cidrs, "0.0.0.0/0")
    error_message = "Refusing to open SSH to 0.0.0.0/0. Use a bastion, a VPN CIDR, or SSM Session Manager."
  }
}

variable "ingress_rules" {
  description = "Additional inbound rules."
  type = list(object({
    from_port   = number
    to_port     = number
    protocol    = string
    cidr        = string
    description = optional(string)
  }))
  default = []
}

variable "allow_all_egress" {
  description = "Allow unrestricted outbound traffic. Needed while instances install packages at first boot."
  type        = bool
  default     = true
}

variable "egress_rules" {
  description = "Outbound rules used when allow_all_egress is false."
  type = list(object({
    from_port   = number
    to_port     = number
    protocol    = string
    cidr        = string
    description = optional(string)
  }))
  default = []
}

variable "additional_security_group_ids" {
  description = "Existing security groups to attach alongside the one this module creates."
  type        = list(string)
  default     = []
}

variable "associate_public_ip" {
  description = "Assign an auto-assigned public IP. Private subnets should leave this false."
  type        = bool
  default     = false
}

variable "assign_elastic_ip" {
  description = "Attach a static Elastic IP to each instance."
  type        = bool
  default     = false
}

variable "root_volume_size" {
  description = "Root volume size in GiB."
  type        = number
  default     = 30

  validation {
    condition     = var.root_volume_size >= 8
    error_message = "root_volume_size must be at least 8 GiB."
  }
}

variable "root_volume_type" {
  description = "Root volume type. gp3 gives baseline IOPS without paying for size."
  type        = string
  default     = "gp3"

  validation {
    condition     = contains(["gp2", "gp3", "io1", "io2"], var.root_volume_type)
    error_message = "root_volume_type must be gp2, gp3, io1 or io2."
  }
}

variable "root_volume_iops" {
  description = "Provisioned IOPS for gp3 root volumes."
  type        = number
  default     = 3000
}

variable "root_volume_throughput" {
  description = "Throughput in MiB/s for gp3 root volumes."
  type        = number
  default     = 125
}

variable "kms_key_arn" {
  description = "KMS key for root volume encryption. Null uses the AWS-managed EBS key."
  type        = string
  default     = null
}

variable "metadata_hop_limit" {
  description = <<-EOT
    IMDS PUT response hop limit. 1 keeps metadata unreachable from containers
    on the host; raise to 2 only if pods genuinely need instance credentials.
  EOT
  type        = number
  default     = 1

  validation {
    condition     = var.metadata_hop_limit >= 1 && var.metadata_hop_limit <= 64
    error_message = "metadata_hop_limit must be between 1 and 64."
  }
}

variable "create_instance_profile" {
  description = "Create an IAM role and instance profile for these instances."
  type        = bool
  default     = true
}

variable "instance_profile_name" {
  description = "Existing instance profile to attach when create_instance_profile is false."
  type        = string
  default     = null
}

variable "enable_ssm" {
  description = "Attach AmazonSSMManagedInstanceCore so Session Manager works without inbound SSH."
  type        = bool
  default     = true
}

variable "enable_cloudwatch_agent" {
  description = "Attach CloudWatchAgentServerPolicy for metric and log shipping."
  type        = bool
  default     = false
}

variable "additional_policy_arns" {
  description = "Extra managed policy ARNs to attach to the instance role."
  type        = list(string)
  default     = []
}

variable "detailed_monitoring" {
  description = "Enable 1-minute CloudWatch metrics instead of the free 5-minute resolution."
  type        = bool
  default     = false
}

variable "enable_nitro_enclaves" {
  description = "Enable Nitro Enclaves. Only valid on supported instance types."
  type        = bool
  default     = false
}

variable "tags" {
  description = "Tags merged into every resource."
  type        = map(string)
  default     = {}
}
