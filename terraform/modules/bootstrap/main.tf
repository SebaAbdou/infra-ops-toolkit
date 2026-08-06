#############################################################
#  Module: bootstrap
#  Renders the cloud-init user-data that installs the
#  infra-ops-toolkit on a fresh VM and runs the requested
#  installers. Produces no AWS resources — it is pure
#  template rendering, so it can feed EC2, libvirt, Proxmox,
#  or anything else that accepts a cloud-config document.
#############################################################

locals {
  # Package names differ per family; resolve once here rather than in the
  # template, where the branching would be unreadable.
  base_packages = {
    rhel   = ["git", "curl", "policycoreutils-python-utils", "firewalld", "chrony"]
    debian = ["git", "curl", "ca-certificates", "ufw", "chrony"]
  }

  packages = concat(
    lookup(local.base_packages, var.os_family, local.base_packages["debian"]),
    var.extra_packages,
  )

  user_data = templatefile("${path.module}/templates/cloud-init.yaml.tftpl", {
    hostname             = var.hostname
    os_family            = var.os_family
    packages             = local.packages
    toolkit_repo         = var.toolkit_repo
    toolkit_ref          = var.toolkit_ref
    toolkit_path         = var.toolkit_path
    installers           = var.installers
    admin_user           = var.admin_user
    ssh_authorized_keys  = var.ssh_authorized_keys
    ssh_port             = var.ssh_port
    enable_metrics       = var.enable_metrics
    metrics_textfile_dir = var.metrics_textfile_dir
    enable_auto_updates  = var.enable_automatic_updates
    timezone             = var.timezone
    extra_runcmd         = var.extra_runcmd
    extra_write_files    = var.extra_write_files
  })
}
