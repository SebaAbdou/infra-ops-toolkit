#############################################################
#  Example: a single toolkit-provisioned VM
#
#  Builds a VPC, launches one instance in a public subnet,
#  and has cloud-init clone the toolkit and run the Nginx
#  installer. Access is over SSM Session Manager, so nothing
#  inbound is opened by default.
#
#      terraform init
#      terraform plan  -var-file=terraform.tfvars
#      terraform apply -var-file=terraform.tfvars
#############################################################

terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.60, < 7.0"
    }
  }

  # Uncomment and fill in for shared state. Local state is fine for a demo and
  # wrong for anything a second person will touch.
  # backend "s3" {
  #   bucket       = "my-terraform-state"
  #   key          = "infra-ops-toolkit/single-vm.tfstate"
  #   region       = "eu-west-3"
  #   encrypt      = true
  #   use_lockfile = true   # S3-native locking; DynamoDB is no longer needed
  # }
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

module "network" {
  source = "../../modules/network"

  name               = "${var.name}-net"
  vpc_cidr           = "10.20.0.0/16"
  availability_zones = data.aws_availability_zones.available.names
  az_count           = 2

  # One instance in a public subnet does not need a NAT gateway, and a NAT
  # gateway is the most expensive thing in a small demo VPC.
  enable_nat_gateway = false
  enable_flow_logs   = true

  tags = { Example = "single-vm" }
}

module "bootstrap" {
  source = "../../modules/bootstrap"

  hostname   = var.name
  os_family  = "debian"
  admin_user = var.admin_user

  ssh_authorized_keys = var.ssh_public_keys
  toolkit_ref         = var.toolkit_ref

  installers = [
    {
      script = "install_nginx.sh"
      args   = "--type static ${var.site_domain}"
    },
  ]

  enable_metrics           = true
  enable_automatic_updates = true
}

module "web" {
  source = "../../modules/compute"

  name       = var.name
  role       = "web"
  vpc_id     = module.network.vpc_id
  subnet_ids = module.network.public_subnet_ids

  instance_count = 1
  instance_type  = var.instance_type

  associate_public_ip = true
  user_data           = module.bootstrap.user_data

  # No SSH ingress: reach the box with
  #   aws ssm start-session --target <instance-id>
  ssh_allowed_cidrs = var.ssh_allowed_cidrs

  ingress_rules = [
    { from_port = 80, to_port = 80, protocol = "tcp", cidr = "0.0.0.0/0", description = "HTTP" },
    { from_port = 443, to_port = 443, protocol = "tcp", cidr = "0.0.0.0/0", description = "HTTPS" },
  ]

  enable_ssm       = true
  root_volume_size = 30

  tags = { Example = "single-vm" }
}
