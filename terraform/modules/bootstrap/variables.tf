variable "hostname" {
  description = "Hostname to set on the instance (RFC 1123)."
  type        = string

  validation {
    condition     = can(regex("^[a-zA-Z0-9]([a-zA-Z0-9.-]{0,61}[a-zA-Z0-9])?$", var.hostname))
    error_message = "hostname must be a valid RFC 1123 name of 1-63 characters."
  }
}

variable "os_family" {
  description = "Target distribution family: rhel or debian. Selects package names and the sudo group."
  type        = string
  default     = "debian"

  validation {
    condition     = contains(["rhel", "debian"], var.os_family)
    error_message = "os_family must be either \"rhel\" or \"debian\"."
  }
}

variable "toolkit_repo" {
  description = "Git URL the toolkit is cloned from."
  type        = string
  default     = "https://github.com/SebaAbdou/infra-ops-toolkit.git"
}

variable "toolkit_ref" {
  description = <<-EOT
    Branch or tag to check out. Pin this to a tag in production: tracking a
    branch means a VM built today and one built next month are not the same
    machine, which is the opposite of what immutable infrastructure buys you.
  EOT
  type        = string
  default     = "main"
}

variable "toolkit_path" {
  description = "Where the toolkit is cloned on the instance."
  type        = string
  default     = "/opt/infra-ops-toolkit-src"
}

variable "installers" {
  description = <<-EOT
    Installers to run at first boot, in order. Each entry names a script in
    installation_scripts/ and the arguments to pass it, e.g.

      installers = [
        { script = "install_nginx.sh",  args = "--type static example.com" },
        { script = "install_jenkins.sh", args = "--port 8080" },
      ]
  EOT
  type = list(object({
    script = string
    args   = optional(string, "")
  }))
  default = []

  validation {
    condition = alltrue([
      for i in var.installers : can(regex("^install_[a-z0-9_]+\\.sh$", i.script))
    ])
    error_message = "Each installer script must match install_<name>.sh."
  }

  validation {
    # The value is interpolated into a shell command line, so anything that
    # could terminate the command must be rejected here rather than executed.
    condition = alltrue([
      for i in var.installers : !can(regex("[;&|`$><\n]", i.args))
    ])
    error_message = "installer args must not contain shell metacharacters."
  }
}

variable "admin_user" {
  description = "Unprivileged account created with passwordless sudo and the supplied SSH keys."
  type        = string
  default     = "opsadmin"
}

variable "ssh_authorized_keys" {
  description = "Public keys authorised for admin_user. Password authentication is disabled, so an empty list locks you out."
  type        = list(string)

  validation {
    condition     = length(var.ssh_authorized_keys) > 0
    error_message = "At least one SSH public key is required: password authentication is disabled."
  }

  validation {
    condition = alltrue([
      for k in var.ssh_authorized_keys : can(regex("^(ssh-(rsa|ed25519)|ecdsa-sha2-nistp[0-9]+|sk-ssh-ed25519@openssh\\.com|sk-ecdsa-sha2-nistp256@openssh\\.com) ", k))
    ])
    error_message = "Each entry must be an OpenSSH public key line (ssh-ed25519, ssh-rsa, ecdsa-sha2-*, or an sk-* FIDO key)."
  }
}

variable "ssh_port" {
  description = "Port sshd listens on. Moving it off 22 cuts log noise; it is not a security control."
  type        = number
  default     = 22

  validation {
    condition     = var.ssh_port >= 1 && var.ssh_port <= 65535
    error_message = "ssh_port must be between 1 and 65535."
  }
}

variable "enable_metrics" {
  description = "Install the infra-ops-metrics systemd timer that feeds node_exporter's textfile collector."
  type        = bool
  default     = true
}

variable "metrics_textfile_dir" {
  description = "node_exporter textfile collector directory."
  type        = string
  default     = "/var/lib/node_exporter/textfile_collector"
}

variable "enable_automatic_updates" {
  description = "Enable dnf-automatic (RHEL) or unattended-upgrades (Debian) for security patches."
  type        = bool
  default     = true
}

variable "timezone" {
  description = "System timezone. UTC everywhere makes correlating logs across a fleet possible."
  type        = string
  default     = "UTC"
}

variable "extra_packages" {
  description = "Additional packages to install at first boot."
  type        = list(string)
  default     = []
}

variable "extra_runcmd" {
  description = "Extra cloud-init runcmd entries appended after the toolkit steps."
  type        = list(string)
  default     = []
}

variable "extra_write_files" {
  description = "Extra files to write at first boot."
  type = list(object({
    path        = string
    content     = string
    permissions = optional(string, "0644")
    owner       = optional(string, "root:root")
  }))
  default = []
}
