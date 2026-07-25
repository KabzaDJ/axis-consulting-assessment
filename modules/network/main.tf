# ---------------------------------------------------------------------------
# VPC and the three subnet tiers
#
# Address plan (assuming a /16 VPC and subnet_newbits = 4, giving /20 subnets):
#
#   offset 0..3    public         ALB and NAT gateways only
#   offset 4..7    private-app    Fargate tasks, VPC interface endpoints
#   offset 8..11   private-db     RDS. No route to the internet at all.
#   offset 12..15  reserved       future tiers (cache, internal NLB, EKS pods)
#
# The tiers are deliberately over-provisioned. Re-CIDR-ing a live VPC is a
# migration, not a change, so the cheap move is to reserve address space now.
# ---------------------------------------------------------------------------

data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  azs = slice(
    length(var.availability_zones) > 0 ? var.availability_zones : data.aws_availability_zones.available.names,
    0,
    var.az_count,
  )

  # AZ name is used as the for_each key rather than the index, so adding a
  # fourth AZ later cannot renumber and therefore recreate existing subnets.
  az_index = { for i, az in local.azs : az => i }

  tier_offset = {
    public = 0
    app    = 4
    db     = 8
  }

  public_subnet_cidrs = { for az, i in local.az_index : az => cidrsubnet(var.vpc_cidr, var.subnet_newbits, local.tier_offset.public + i) }
  app_subnet_cidrs    = { for az, i in local.az_index : az => cidrsubnet(var.vpc_cidr, var.subnet_newbits, local.tier_offset.app + i) }
  db_subnet_cidrs     = { for az, i in local.az_index : az => cidrsubnet(var.vpc_cidr, var.subnet_newbits, local.tier_offset.db + i) }

  tags = merge(var.tags, { Component = "network" })
}

resource "aws_vpc" "this" {
  cidr_block = var.vpc_cidr

  # Both are required for RDS endpoint resolution and for private DNS on
  # interface endpoints to work.
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = merge(local.tags, { Name = "${var.name_prefix}-vpc" })
}

# Every VPC ships with a default security group that allows all traffic between
# its members. Nothing should use it, so it is emptied rather than left as an
# accidental "allow all" waiting to be attached to something.
resource "aws_default_security_group" "this" {
  vpc_id = aws_vpc.this.id

  tags = merge(local.tags, { Name = "${var.name_prefix}-default-do-not-use" })
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id

  tags = merge(local.tags, { Name = "${var.name_prefix}-igw" })
}

# ---------------------------------------------------------------------------
# Public subnets: load balancers and NAT gateways only
# ---------------------------------------------------------------------------

resource "aws_subnet" "public" {
  for_each = local.public_subnet_cidrs

  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = each.value

  # Nothing in this tier should ever receive an automatic public IP. The ALB
  # brings its own managed addresses and NAT gateways use explicit EIPs, so
  # auto-assign would only help something land here by mistake.
  map_public_ip_on_launch = false

  tags = merge(local.tags, {
    Name = "${var.name_prefix}-public-${each.key}"
    Tier = "public"
    Role = "load-balancer"
  })
}

# ---------------------------------------------------------------------------
# Private application subnets: Fargate tasks
# ---------------------------------------------------------------------------

resource "aws_subnet" "app" {
  for_each = local.app_subnet_cidrs

  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = each.value

  tags = merge(local.tags, {
    Name = "${var.name_prefix}-private-app-${each.key}"
    Tier = "private-app"
    Role = "application"
  })
}

# ---------------------------------------------------------------------------
# Private database subnets: RDS
# ---------------------------------------------------------------------------

resource "aws_subnet" "db" {
  for_each = local.db_subnet_cidrs

  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = each.value

  tags = merge(local.tags, {
    Name               = "${var.name_prefix}-private-db-${each.key}"
    Tier               = "private-db"
    Role               = "database"
    DataClassification = "confidential"
  })
}