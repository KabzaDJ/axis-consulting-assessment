# ---------------------------------------------------------------------------
# Outbound internet access for private workloads
#
# Application tasks need egress for container image pulls, OS/package mirrors,
# and third-party APIs (payment providers, in a merchant platform). They must
# not be reachable from the internet, so egress goes through NAT gateways in
# the public tier: outbound-only by construction, with no inbound path.
#
# nat_gateway_mode is the cost/reliability dial:
#
#   per_az  one NAT gateway per AZ. Egress for AZ B survives the loss of AZ A,
#           and there is no cross-AZ data transfer charge on egress.
#           ~$32/month per gateway plus data processing.
#   single  one NAT gateway shared by every AZ. Cheaper, but it is both a
#           single point of failure for all outbound traffic and a cross-AZ
#           data transfer charge for every AZ that is not hosting it.
#
# Production uses per_az. Non-production uses single.
# ---------------------------------------------------------------------------

locals {
  nat_azs = var.nat_gateway_mode == "per_az" ? local.azs : slice(local.azs, 0, 1)

  # In single mode every AZ routes to the one gateway; in per_az mode each AZ
  # routes to its own.
  nat_gateway_id_for_az = {
    for az in local.azs : az => (
      var.nat_gateway_mode == "per_az"
      ? aws_nat_gateway.this[az].id
      : aws_nat_gateway.this[local.azs[0]].id
    )
  }
}

resource "aws_eip" "nat" {
  for_each = toset(local.nat_azs)

  domain = "vpc"

  tags = merge(local.tags, { Name = "${var.name_prefix}-nat-eip-${each.key}" })

  # These EIPs are the platform's stable outbound addresses -- the ones payment
  # providers allow-list. They are intentionally NOT marked prevent_destroy:
  # lifecycle blocks cannot be made conditional on a variable, so doing so here
  # would also block `terraform destroy` in non-production. The protection
  # belongs at the environment level instead (see environments/prod/README.md).
}

resource "aws_nat_gateway" "this" {
  for_each = toset(local.nat_azs)

  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id

  tags = merge(local.tags, { Name = "${var.name_prefix}-nat-${each.key}" })

  # A NAT gateway created before the IGW attachment finishes comes up without
  # a working path out.
  depends_on = [aws_internet_gateway.this]
}