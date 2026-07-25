# ---------------------------------------------------------------------------
# Routing
#
# The routing tables are where "private" is actually enforced. Security groups
# control who may connect; routes control whether a path to the internet exists
# at all.
#
#   public       0.0.0.0/0 -> internet gateway
#   private-app  0.0.0.0/0 -> NAT gateway in the same AZ (outbound only)
#   private-db   no default route whatsoever
#
# The database tier has no 0.0.0.0/0 entry. Even if someone attaches a
# permissive security group to RDS by mistake, there is no route for a packet
# to leave the VPC or for a response to return to an internet client.
# ---------------------------------------------------------------------------

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  tags = merge(local.tags, {
    Name = "${var.name_prefix}-rt-public"
    Tier = "public"
  })
}

resource "aws_route" "public_default" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.this.id
}

resource "aws_route_table_association" "public" {
  for_each = aws_subnet.public

  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

# One route table per AZ so that each AZ can point at its own NAT gateway.
# A single shared table would force all egress through one AZ.
resource "aws_route_table" "app" {
  for_each = aws_subnet.app

  vpc_id = aws_vpc.this.id

  tags = merge(local.tags, {
    Name = "${var.name_prefix}-rt-private-app-${each.key}"
    Tier = "private-app"
  })
}

resource "aws_route" "app_default" {
  for_each = aws_route_table.app

  route_table_id         = each.value.id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = local.nat_gateway_id_for_az[each.key]
}

resource "aws_route_table_association" "app" {
  for_each = aws_subnet.app

  subnet_id      = each.value.id
  route_table_id = aws_route_table.app[each.key].id
}

# A single table is enough for the database tier because it holds no routes
# beyond the implicit local one -- there is nothing to differentiate per AZ.
resource "aws_route_table" "db" {
  vpc_id = aws_vpc.this.id

  tags = merge(local.tags, {
    Name = "${var.name_prefix}-rt-private-db"
    Tier = "private-db"
    Note = "intentionally has no default route"
  })
}

resource "aws_route_table_association" "db" {
  for_each = aws_subnet.db

  subnet_id      = each.value.id
  route_table_id = aws_route_table.db.id
}
