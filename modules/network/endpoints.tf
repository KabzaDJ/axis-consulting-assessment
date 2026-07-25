# ---------------------------------------------------------------------------
# VPC endpoints
#
# Two distinct motivations, worth separating because they justify different
# defaults:
#
# S3 gateway endpoint (always on): free, and it moves ECR layer downloads --
# which are S3 GETs and by volume the largest thing a Fargate task pulls -- off
# the NAT gateway. NAT bills per GB processed, so this is a straight saving with
# no downside.
#
# Interface endpoints (opt-in): each costs roughly $7.50/month per AZ, so the
# default seven-service set across two AZs is around $105/month. That buys the
# ability for the application tier to reach AWS control-plane APIs without any
# route to the internet, which is a real security improvement and a
# prerequisite for eventually dropping NAT entirely. Enabled in production,
# left off in non-production where NAT egress is acceptable.
# ---------------------------------------------------------------------------

data "aws_region" "current" {}

resource "aws_vpc_endpoint" "s3" {
  count = var.enable_s3_gateway_endpoint ? 1 : 0

  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${data.aws_region.current.name}.s3"
  vpc_endpoint_type = "Gateway"

  # Application tier only. The database tier is deliberately excluded: RDS for
  # PostgreSQL needs no S3 access, and adding the endpoint's prefix list to the
  # database route table would mean punching a matching hole in the restrictive
  # database NACL for no benefit.
  route_table_ids = [for rt in aws_route_table.app : rt.id]

  tags = merge(local.tags, { Name = "${var.name_prefix}-vpce-s3" })
}

# Interface endpoints terminate as ENIs in the application subnets, so they need
# a security group. Only 443 from inside the VPC.
resource "aws_security_group" "endpoints" {
  count = var.enable_interface_endpoints ? 1 : 0

  name        = "${var.name_prefix}-vpc-endpoints"
  description = "HTTPS from within the VPC to interface VPC endpoints"
  vpc_id      = aws_vpc.this.id

  tags = merge(local.tags, { Name = "${var.name_prefix}-sg-vpc-endpoints" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "endpoints_https" {
  count = var.enable_interface_endpoints ? 1 : 0

  security_group_id = aws_security_group.endpoints[0].id
  description       = "HTTPS from within the VPC"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = var.vpc_cidr

  tags = merge(local.tags, { Name = "${var.name_prefix}-vpce-ingress-https" })
}

# No egress rules. An endpoint ENI only ever responds to established inbound
# connections, so an egress allowance would serve no purpose.

resource "aws_vpc_endpoint" "interface" {
  for_each = var.enable_interface_endpoints ? toset(var.interface_endpoint_services) : toset([])

  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${data.aws_region.current.name}.${each.key}"
  vpc_endpoint_type = "Interface"

  subnet_ids         = [for s in aws_subnet.app : s.id]
  security_group_ids = [aws_security_group.endpoints[0].id]

  # Private DNS makes the endpoint transparent: the SDK keeps calling
  # secretsmanager.<region>.amazonaws.com and resolves to the ENI. Without it,
  # every caller would need an explicit endpoint URL.
  private_dns_enabled = true

  tags = merge(local.tags, { Name = "${var.name_prefix}-vpce-${each.key}" })
}