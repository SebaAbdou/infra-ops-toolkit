#############################################################
#  Example: multi-tier cluster across two availability zones
#
#  - Web tier   : 2 instances in private subnets behind an ALB
#  - Jenkins    : 1 controller in a private subnet
#  - Salt master: 1 instance in a private subnet
#
#  Nothing is directly reachable from the internet except the
#  load balancer. Operator access is SSM Session Manager only,
#  so there is no bastion and no inbound SSH anywhere.
#############################################################

terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.60, < 7.0"
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project     = "infra-ops-toolkit"
      Environment = var.environment
      Owner       = var.owner
      ManagedBy   = "terraform"
    }
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  name = var.name

  common_bootstrap = {
    os_family                = "debian"
    admin_user               = var.admin_user
    ssh_authorized_keys      = var.ssh_public_keys
    toolkit_ref              = var.toolkit_ref
    enable_metrics           = true
    enable_automatic_updates = true
  }
}

#############################################################
#  Network
#############################################################

module "network" {
  source = "../../modules/network"

  name               = "${local.name}-net"
  vpc_cidr           = var.vpc_cidr
  availability_zones = data.aws_availability_zones.available.names
  az_count           = 2

  enable_nat_gateway = true
  # One NAT gateway per AZ: losing an AZ must not take outbound connectivity
  # away from the surviving one.
  single_nat_gateway = false
  enable_flow_logs   = true
}

#############################################################
#  Web tier
#############################################################

module "web_bootstrap" {
  source = "../../modules/bootstrap"

  hostname   = "${local.name}-web"
  os_family  = local.common_bootstrap.os_family
  admin_user = local.common_bootstrap.admin_user

  ssh_authorized_keys      = local.common_bootstrap.ssh_authorized_keys
  toolkit_ref              = local.common_bootstrap.toolkit_ref
  enable_metrics           = local.common_bootstrap.enable_metrics
  enable_automatic_updates = local.common_bootstrap.enable_automatic_updates

  installers = [
    { script = "install_nginx.sh", args = "--type static ${var.site_domain}" },
  ]
}

module "web" {
  source = "../../modules/compute"

  name       = "${local.name}-web"
  role       = "web"
  vpc_id     = module.network.vpc_id
  subnet_ids = module.network.private_subnet_ids

  instance_count = var.web_instance_count
  instance_type  = var.web_instance_type
  user_data      = module.web_bootstrap.user_data

  # Only the load balancer's security group may reach the web tier.
  ingress_rules = [
    { from_port = 80, to_port = 80, protocol = "tcp", cidr = module.network.vpc_cidr, description = "HTTP from the VPC (ALB)" },
  ]

  enable_ssm       = true
  root_volume_size = 30
}

#############################################################
#  Jenkins controller
#############################################################

module "jenkins_bootstrap" {
  source = "../../modules/bootstrap"

  hostname   = "${local.name}-jenkins"
  os_family  = local.common_bootstrap.os_family
  admin_user = local.common_bootstrap.admin_user

  ssh_authorized_keys      = local.common_bootstrap.ssh_authorized_keys
  toolkit_ref              = local.common_bootstrap.toolkit_ref
  enable_metrics           = local.common_bootstrap.enable_metrics
  enable_automatic_updates = local.common_bootstrap.enable_automatic_updates

  installers = [
    { script = "install_jenkins.sh", args = "--port 8080 --heap 2g" },
  ]
}

module "jenkins" {
  source = "../../modules/compute"

  name       = "${local.name}-jenkins"
  role       = "jenkins"
  vpc_id     = module.network.vpc_id
  subnet_ids = [module.network.private_subnet_ids[0]]

  instance_count = 1
  # Jenkins wants memory more than cores; 2 GiB of heap needs headroom above it.
  instance_type = var.jenkins_instance_type
  user_data     = module.jenkins_bootstrap.user_data

  ingress_rules = [
    { from_port = 8080, to_port = 8080, protocol = "tcp", cidr = var.vpc_cidr, description = "Jenkins UI from inside the VPC" },
  ]

  enable_ssm       = true
  root_volume_size = 60
}

#############################################################
#  Salt master
#############################################################

module "salt_bootstrap" {
  source = "../../modules/bootstrap"

  hostname   = "${local.name}-salt"
  os_family  = local.common_bootstrap.os_family
  admin_user = local.common_bootstrap.admin_user

  ssh_authorized_keys      = local.common_bootstrap.ssh_authorized_keys
  toolkit_ref              = local.common_bootstrap.toolkit_ref
  enable_metrics           = local.common_bootstrap.enable_metrics
  enable_automatic_updates = local.common_bootstrap.enable_automatic_updates

  installers = [
    { script = "install_salt.sh", args = "--salt-version 3007" },
  ]
}

module "salt_master" {
  source = "../../modules/compute"

  name       = "${local.name}-salt"
  role       = "salt_master"
  vpc_id     = module.network.vpc_id
  subnet_ids = [module.network.private_subnet_ids[1]]

  instance_count = 1
  instance_type  = var.salt_instance_type
  user_data      = module.salt_bootstrap.user_data

  ingress_rules = [
    { from_port = 4505, to_port = 4506, protocol = "tcp", cidr = var.vpc_cidr, description = "Salt publish/request from minions" },
  ]

  enable_ssm       = true
  root_volume_size = 40
}

#############################################################
#  Application load balancer
#############################################################

resource "aws_security_group" "alb" {
  name_prefix = "${local.name}-alb-"
  description = "Public entry point for ${local.name}"
  vpc_id      = module.network.vpc_id

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  security_group_id = aws_security_group.alb.id
  description       = "HTTP from the internet"
  cidr_ipv4         = "0.0.0.0/0"
  from_port         = 80
  to_port           = 80
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "alb_to_web" {
  security_group_id = aws_security_group.alb.id
  description       = "Forward to the web tier"
  cidr_ipv4         = module.network.vpc_cidr
  from_port         = 80
  to_port           = 80
  ip_protocol       = "tcp"
}

resource "aws_lb" "this" {
  name               = "${local.name}-alb"
  load_balancer_type = "application"
  subnets            = module.network.public_subnet_ids
  security_groups    = [aws_security_group.alb.id]

  # Terraform will happily delete a production load balancer. This is the
  # cheapest guard against that; remove it deliberately when tearing down.
  enable_deletion_protection = var.enable_deletion_protection
  drop_invalid_header_fields = true

  tags = { Name = "${local.name}-alb" }
}

resource "aws_lb_target_group" "web" {
  name     = "${local.name}-web"
  port     = 80
  protocol = "HTTP"
  vpc_id   = module.network.vpc_id

  health_check {
    enabled             = true
    path                = "/"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    interval            = 15
    timeout             = 5
    matcher             = "200-399"
  }

  # Give in-flight requests time to finish before an instance is removed.
  deregistration_delay = 30
}

resource "aws_lb_target_group_attachment" "web" {
  count = var.web_instance_count

  target_group_arn = aws_lb_target_group.web.arn
  target_id        = module.web.instance_ids[count.index]
  port             = 80
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }
}
