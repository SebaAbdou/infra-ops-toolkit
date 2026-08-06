# Native Terraform tests for the bootstrap module.
#
#   cd terraform/modules/bootstrap && terraform test
#
# The module creates no infrastructure, so every run is a plan-only unit test:
# no credentials, no cost, safe in CI.

variables {
  hostname   = "test-host"
  admin_user = "opsadmin"
  ssh_authorized_keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyForUnitTestsOnly test@example.com",
  ]
}

run "renders_debian_payload" {
  command = plan

  variables {
    os_family = "debian"
    installers = [
      { script = "install_nginx.sh", args = "--type static example.com" },
    ]
  }

  assert {
    condition     = can(regex("#cloud-config", nonsensitive(output.user_data)))
    error_message = "Rendered payload must start with the cloud-config header, or cloud-init ignores it entirely."
  }

  assert {
    condition     = can(regex("hostname: test-host", nonsensitive(output.user_data)))
    error_message = "The hostname variable must reach the rendered document."
  }

  assert {
    condition     = can(regex("install_nginx\\.sh\" --type static example\\.com", nonsensitive(output.user_data)))
    error_message = "The requested installer and its arguments must appear in runcmd."
  }

  assert {
    condition     = can(regex("PasswordAuthentication no", nonsensitive(output.user_data)))
    error_message = "SSH password authentication must be disabled in the generated sshd drop-in."
  }

  assert {
    condition     = can(regex("groups: \\[sudo, adm\\]", nonsensitive(output.user_data)))
    error_message = "Debian hosts must place the admin user in the sudo group."
  }

  assert {
    condition     = contains(output.packages, "ufw")
    error_message = "Debian package set must include ufw."
  }

  assert {
    # EC2 rejects user-data over 16 KiB outright.
    condition     = output.user_data_size_bytes < 16384
    error_message = "Rendered user-data exceeds the 16 KiB EC2 limit."
  }
}

run "renders_rhel_payload" {
  command = plan

  variables {
    os_family = "rhel"
    installers = [
      { script = "install_jenkins.sh", args = "--port 8080" },
    ]
  }

  assert {
    condition     = can(regex("groups: \\[wheel\\]", nonsensitive(output.user_data)))
    error_message = "RHEL hosts must place the admin user in the wheel group, not sudo."
  }

  assert {
    condition     = contains(output.packages, "policycoreutils-python-utils")
    error_message = "RHEL package set must include the SELinux tooling."
  }

  assert {
    condition     = can(regex("dnf-automatic", nonsensitive(output.user_data)))
    error_message = "RHEL automatic updates must use dnf-automatic, not unattended-upgrades."
  }
}

run "metrics_can_be_disabled" {
  command = plan

  variables {
    os_family      = "debian"
    enable_metrics = false
  }

  assert {
    condition     = !can(regex("infra-ops-metrics.timer", nonsensitive(output.user_data)))
    error_message = "Disabling metrics must remove the timer installation from runcmd."
  }
}

run "custom_ssh_port_is_applied" {
  command = plan

  variables {
    os_family = "debian"
    ssh_port  = 2222
  }

  assert {
    condition     = can(regex("Port 2222", nonsensitive(output.user_data)))
    error_message = "A custom SSH port must reach the sshd drop-in."
  }
}
