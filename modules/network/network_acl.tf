# ---------------------------------------------------------------------------
# Database subnet network ACL
#
# Defence in depth, not the primary control. The RDS security group already
# permits only the application security group on 5432. This NACL adds a second,
# independent boundary at the subnet level, so a security group edit alone
# cannot open the database to the rest of the VPC.
#
# NACLs are stateless, so responses need explicit egress rules. What the tier
# is allowed to do:
#
#   in   5432 from each application subnet          client connections
#   out  1024-65535 to each application subnet      responses to those clients
#   in/out all between database subnets             Multi-AZ replication
#
# Everything else is denied by the implicit final rule. Note that nothing needs
# outbound internet access: RDS features such as Enhanced Monitoring,
# Performance Insights and log exports are driven by the AWS control plane, not
# through the customer subnet's routes.
# ---------------------------------------------------------------------------

locals {
  # Deterministic rule numbers derived from the AZ index, so adding an AZ
  # appends rules instead of renumbering existing ones.
  app_cidr_rules = { for az, i in local.az_index : az => 100 + (i * 10) }
  db_cidr_rules  = { for az, i in local.az_index : az => 200 + (i * 10) }
}

resource "aws_network_acl" "db" {
  count = var.enable_db_network_acl ? 1 : 0

  vpc_id     = aws_vpc.this.id
  subnet_ids = [for s in aws_subnet.db : s.id]

  tags = merge(local.tags, {
    Name = "${var.name_prefix}-nacl-private-db"
    Tier = "private-db"
  })
}

resource "aws_network_acl_rule" "db_ingress_postgres_from_app" {
  for_each = var.enable_db_network_acl ? local.app_cidr_rules : {}

  network_acl_id = aws_network_acl.db[0].id
  rule_number    = each.value
  egress         = false
  protocol       = "tcp"
  rule_action    = "allow"
  cidr_block     = local.app_subnet_cidrs[each.key]
  from_port      = var.db_port
  to_port        = var.db_port
}

resource "aws_network_acl_rule" "db_egress_ephemeral_to_app" {
  for_each = var.enable_db_network_acl ? local.app_cidr_rules : {}

  network_acl_id = aws_network_acl.db[0].id
  rule_number    = each.value
  egress         = true
  protocol       = "tcp"
  rule_action    = "allow"
  cidr_block     = local.app_subnet_cidrs[each.key]
  from_port      = 1024
  to_port        = 65535
}

# Multi-AZ synchronous replication and failover happen between the database
# subnets themselves.
resource "aws_network_acl_rule" "db_ingress_intra_tier" {
  for_each = var.enable_db_network_acl ? local.db_cidr_rules : {}

  network_acl_id = aws_network_acl.db[0].id
  rule_number    = each.value
  egress         = false
  protocol       = "-1"
  rule_action    = "allow"
  cidr_block     = local.db_subnet_cidrs[each.key]
}

resource "aws_network_acl_rule" "db_egress_intra_tier" {
  for_each = var.enable_db_network_acl ? local.db_cidr_rules : {}

  network_acl_id = aws_network_acl.db[0].id
  rule_number    = each.value
  egress         = true
  protocol       = "-1"
  rule_action    = "allow"
  cidr_block     = local.db_subnet_cidrs[each.key]
}