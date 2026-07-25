# ---------------------------------------------------------------------------
# Task security group
#
# Ingress: the load balancer's security group only, on the container port. Not
# a CIDR -- referencing the security group means the rule stays correct if the
# load balancer's addresses change, and it cannot accidentally match anything
# else in the same subnet.
#
# Egress: explicitly enumerated. The AWS default of "all traffic to anywhere"
# is the difference between a compromised container that can be used to
# exfiltrate data and one that can only talk to the endpoints it needs.
#
# This module also writes the load balancer's egress rule, because it holds
# both security group IDs. The convention across these modules is that the
# module owning the *destination* writes both sides of the pair, which keeps
# the module graph acyclic.
# ---------------------------------------------------------------------------

resource "aws_security_group" "app" {
  name        = "${var.name_prefix}-app-tasks"
  description = "Application tasks for ${var.name_prefix}"
  vpc_id      = var.vpc_id

  tags = merge(local.tags, { Name = "${var.name_prefix}-sg-app-tasks" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "app_from_alb" {
  security_group_id            = aws_security_group.app.id
  description                  = "Application traffic from the load balancer"
  ip_protocol                  = "tcp"
  from_port                    = var.container_port
  to_port                      = var.container_port
  referenced_security_group_id = var.alb_security_group_id

  tags = merge(local.tags, { Name = "${var.name_prefix}-app-ingress-alb" })
}

# There is deliberately no SSH rule, from any source. Shell access is ECS Exec
# over SSM: IAM-authorised, encrypted, audited, and requiring no open port and
# no key material to distribute or rotate.

resource "aws_vpc_security_group_egress_rule" "alb_to_app" {
  security_group_id            = var.alb_security_group_id
  description                  = "Forward to application tasks on the container port"
  ip_protocol                  = "tcp"
  from_port                    = var.container_port
  to_port                      = var.container_port
  referenced_security_group_id = aws_security_group.app.id

  tags = merge(local.tags, { Name = "${var.name_prefix}-alb-egress-app" })
}

# ---------------------------------------------------------------------------
# Task egress
# ---------------------------------------------------------------------------

# Container image pulls, AWS APIs, and third-party payment provider endpoints.
resource "aws_vpc_security_group_egress_rule" "app_https" {
  for_each = toset(var.https_egress_cidrs)

  security_group_id = aws_security_group.app.id
  description       = "HTTPS to ${each.key}"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = each.key

  tags = merge(local.tags, { Name = "${var.name_prefix}-app-egress-https" })
}

# Easy to forget, and everything fails without it. The VPC resolver lives at the
# VPC base address plus two, so DNS egress must be allowed to the VPC CIDR --
# a task that can reach 443 but not 53 cannot resolve the name to connect to.
resource "aws_vpc_security_group_egress_rule" "app_dns_udp" {
  security_group_id = aws_security_group.app.id
  description       = "DNS (UDP) to the VPC resolver"
  ip_protocol       = "udp"
  from_port         = 53
  to_port           = 53
  cidr_ipv4         = var.vpc_cidr

  tags = merge(local.tags, { Name = "${var.name_prefix}-app-egress-dns-udp" })
}

# TCP as well: responses larger than 512 bytes, which includes many of the
# multi-record answers AWS service endpoints return, fall back to TCP.
resource "aws_vpc_security_group_egress_rule" "app_dns_tcp" {
  security_group_id = aws_security_group.app.id
  description       = "DNS (TCP) to the VPC resolver, for truncated responses"
  ip_protocol       = "tcp"
  from_port         = 53
  to_port           = 53
  cidr_ipv4         = var.vpc_cidr

  tags = merge(local.tags, { Name = "${var.name_prefix}-app-egress-dns-tcp" })
}

resource "aws_vpc_security_group_egress_rule" "app_extra" {
  for_each = var.extra_egress_rules

  security_group_id            = aws_security_group.app.id
  description                  = each.value.description
  ip_protocol                  = each.value.ip_protocol
  from_port                    = each.value.from_port
  to_port                      = each.value.to_port
  cidr_ipv4                    = each.value.cidr_ipv4
  prefix_list_id               = each.value.prefix_list_id
  referenced_security_group_id = each.value.referenced_security_group_id

  tags = merge(local.tags, { Name = "${var.name_prefix}-app-egress-${each.key}" })
}

# The task -> database rule pair is created by the rds-postgres module, which
# owns the destination security group.