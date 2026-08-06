variable "name" {
  description = "Name prefix applied to every resource in this module."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,30}[a-z0-9]$", var.name))
    error_message = "name must be 3-32 lowercase alphanumerics or hyphens, starting with a letter."
  }
}

variable "vpc_cidr" {
  description = "IPv4 CIDR block for the VPC. Must be at least a /20 to fit the derived subnets."
  type        = string
  default     = "10.0.0.0/16"

  validation {
    condition     = can(cidrnetmask(var.vpc_cidr)) && tonumber(split("/", var.vpc_cidr)[1]) <= 20
    error_message = "vpc_cidr must be a valid IPv4 CIDR of /20 or larger (smaller prefix number)."
  }
}

variable "availability_zones" {
  description = "Availability zones to draw from. The first az_count entries are used."
  type        = list(string)

  validation {
    condition     = length(var.availability_zones) >= 1
    error_message = "At least one availability zone is required."
  }
}

variable "az_count" {
  description = "How many availability zones to span. Two is the minimum for any HA claim."
  type        = number
  default     = 2

  validation {
    condition     = var.az_count >= 1 && var.az_count <= 6
    error_message = "az_count must be between 1 and 6."
  }
}

variable "enable_nat_gateway" {
  description = "Give private subnets outbound internet access through a NAT gateway."
  type        = bool
  default     = true
}

variable "single_nat_gateway" {
  description = <<-EOT
    Route every private subnet through one NAT gateway instead of one per AZ.
    Cheaper, but the loss of that AZ takes outbound connectivity down for the
    whole VPC. Set to false for anything you are on call for.
  EOT
  type        = bool
  default     = true
}

variable "map_public_ip_on_launch" {
  description = <<-EOT
    Auto-assign a public IP to instances launched into public subnets.
    Off by default: reachability should be an explicit decision per instance,
    not a property inherited from the subnet.
  EOT
  type        = bool
  default     = false
}

variable "enable_flow_logs" {
  description = "Capture VPC flow logs to CloudWatch Logs."
  type        = bool
  default     = true
}

variable "flow_logs_retention_days" {
  description = "CloudWatch Logs retention for flow logs, in days."
  type        = number
  default     = 30

  validation {
    condition = contains(
      [0, 1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653],
      var.flow_logs_retention_days
    )
    error_message = "flow_logs_retention_days must be one of the retention periods CloudWatch Logs accepts."
  }
}

variable "flow_logs_kms_key_arn" {
  description = "Optional KMS key ARN for encrypting the flow log group at rest."
  type        = string
  default     = null
}

variable "tags" {
  description = "Tags merged into every resource."
  type        = map(string)
  default     = {}
}
