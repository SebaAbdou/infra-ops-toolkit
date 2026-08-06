#############################################################
#  Module: compute
#  EC2 instances provisioned with the infra-ops-toolkit
#  cloud-init payload, an encrypted root volume, IMDSv2
#  enforced, and an instance profile scoped to SSM + CloudWatch.
#############################################################

locals {
  tags = merge(var.tags, {
    Module    = "infra-ops-toolkit/compute"
    ManagedBy = "terraform"
  })

  # Spread instances round-robin across the supplied subnets so a two-instance
  # deployment lands in two AZs rather than doubling up in one.
  subnet_for = { for i in range(var.instance_count) : i => var.subnet_ids[i % length(var.subnet_ids)] }

  name_for = { for i in range(var.instance_count) : i => format("%s-%02d", var.name, i + 1) }
}

#############################################################
#  AMI lookup
#############################################################

data "aws_ami" "selected" {
  count = var.ami_id == null ? 1 : 0

  most_recent = true
  owners      = [var.ami_owner]

  filter {
    name   = "name"
    values = [var.ami_name_filter]
  }

  filter {
    name   = "architecture"
    values = [var.architecture]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }

  filter {
    name   = "root-device-type"
    values = ["ebs"]
  }
}

locals {
  # `most_recent = true` means a new upstream AMI release silently replaces
  # every instance on the next apply. Pass ami_id explicitly to pin.
  ami_id = coalesce(var.ami_id, try(data.aws_ami.selected[0].id, null))
}

#############################################################
#  Security group
#############################################################

resource "aws_security_group" "this" {
  name_prefix = "${var.name}-"
  description = "infra-ops-toolkit managed instances: ${var.name}"
  vpc_id      = var.vpc_id
  tags        = merge(local.tags, { Name = var.name })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "ssh" {
  for_each = toset(var.ssh_allowed_cidrs)

  security_group_id = aws_security_group.this.id
  description       = "SSH from ${each.value}"
  cidr_ipv4         = each.value
  from_port         = var.ssh_port
  to_port           = var.ssh_port
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "extra" {
  for_each = { for r in var.ingress_rules : "${r.protocol}-${r.from_port}-${r.cidr}" => r }

  security_group_id = aws_security_group.this.id
  description       = coalesce(each.value.description, "managed by infra-ops-toolkit")
  cidr_ipv4         = each.value.cidr
  from_port         = each.value.from_port
  to_port           = each.value.to_port
  ip_protocol       = each.value.protocol
}

# Egress is unrestricted by default because package installation, certificate
# issuance and the toolkit's own git clone all need it. Narrow it once the
# image is baked, not while it is still being provisioned.
resource "aws_vpc_security_group_egress_rule" "all" {
  count = var.allow_all_egress ? 1 : 0

  security_group_id = aws_security_group.this.id
  description       = "All outbound"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_vpc_security_group_egress_rule" "restricted" {
  for_each = var.allow_all_egress ? {} : { for r in var.egress_rules : "${r.protocol}-${r.from_port}-${r.cidr}" => r }

  security_group_id = aws_security_group.this.id
  description       = coalesce(each.value.description, "managed by infra-ops-toolkit")
  cidr_ipv4         = each.value.cidr
  from_port         = each.value.from_port
  to_port           = each.value.to_port
  ip_protocol       = each.value.protocol
}

#############################################################
#  Instance profile
#############################################################

resource "aws_iam_role" "this" {
  count = var.create_instance_profile ? 1 : 0

  name_prefix = "${var.name}-"
  tags        = local.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# SSM Session Manager instead of a bastion: no inbound port, sessions are
# logged in CloudTrail, and access is revoked by changing IAM rather than by
# rotating a key on every host.
resource "aws_iam_role_policy_attachment" "ssm" {
  count = var.create_instance_profile && var.enable_ssm ? 1 : 0

  role       = aws_iam_role.this[0].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy_attachment" "cloudwatch" {
  count = var.create_instance_profile && var.enable_cloudwatch_agent ? 1 : 0

  role       = aws_iam_role.this[0].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/CloudWatchAgentServerPolicy"
}

resource "aws_iam_role_policy_attachment" "additional" {
  for_each = var.create_instance_profile ? toset(var.additional_policy_arns) : toset([])

  role       = aws_iam_role.this[0].name
  policy_arn = each.value
}

resource "aws_iam_instance_profile" "this" {
  count = var.create_instance_profile ? 1 : 0

  name_prefix = "${var.name}-"
  role        = aws_iam_role.this[0].name
  tags        = local.tags

  lifecycle {
    create_before_destroy = true
  }
}

#############################################################
#  Instances
#############################################################

resource "aws_instance" "this" {
  count = var.instance_count

  ami           = local.ami_id
  instance_type = var.instance_type
  subnet_id     = local.subnet_for[count.index]
  key_name      = var.key_name

  vpc_security_group_ids = concat([aws_security_group.this.id], var.additional_security_group_ids)
  iam_instance_profile   = var.create_instance_profile ? aws_iam_instance_profile.this[0].name : var.instance_profile_name

  associate_public_ip_address = var.associate_public_ip
  user_data                   = var.user_data
  user_data_replace_on_change = var.user_data_replace_on_change

  monitoring    = var.detailed_monitoring
  ebs_optimized = true

  root_block_device {
    volume_size           = var.root_volume_size
    volume_type           = var.root_volume_type
    iops                  = var.root_volume_type == "gp3" ? var.root_volume_iops : null
    throughput            = var.root_volume_type == "gp3" ? var.root_volume_throughput : null
    encrypted             = true
    kms_key_id            = var.kms_key_arn
    delete_on_termination = true
    tags                  = merge(local.tags, { Name = "${local.name_for[count.index]}-root" })
  }

  # IMDSv2 only. IMDSv1's unauthenticated GET is what turns a server-side
  # request forgery bug in an application into stolen instance credentials.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = var.metadata_hop_limit
    instance_metadata_tags      = "enabled"
  }

  # Nitro-backed instance types get memory encryption for free; asking for it
  # on an unsupported type fails the launch, hence the toggle.
  dynamic "enclave_options" {
    for_each = var.enable_nitro_enclaves ? [1] : []
    content {
      enabled = true
    }
  }

  tags = merge(local.tags, {
    Name = local.name_for[count.index]
    Role = var.role
  })

  volume_tags = merge(local.tags, { Name = local.name_for[count.index] })

  lifecycle {
    # An AMI refresh should be a deliberate act, not a side effect of an
    # unrelated apply. Remove this to let AMI updates roll instances.
    ignore_changes = [ami]
  }
}

resource "aws_eip" "this" {
  count = var.assign_elastic_ip ? var.instance_count : 0

  domain   = "vpc"
  instance = aws_instance.this[count.index].id
  tags     = merge(local.tags, { Name = local.name_for[count.index] })
}

data "aws_partition" "current" {}
