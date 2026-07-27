# ---------------------------------------------------------------------------
# Pre-production environment
#
# The last gate before production, and the only environment that is
# architecturally identical to it.
#
# is_production = true. That is the whole point of this environment and the most
# important line in this file. It engages the same plan-time guard rails
# production runs under -- Multi-AZ, per-AZ NAT, deletion protection, final
# snapshots, minimum task count, flow logs, an alert subscriber, no
# apply_immediately. A pre-production environment that is allowed to relax those
# is not a pre-production environment; it is a second staging that gives false
# confidence.
#
# What this closes: three risks recorded in docs/discussion-questions.md were all
# variants of "staging cannot test this because staging is cheaper".
#
#   RDS Multi-AZ failover      staging is single-AZ, so failover was only ever
#                              exercised in production, by a real incident.
#   Read-only root filesystem  staging runs writable so ECS Exec works, so the
#                              hardened filesystem was never validated.
#   WAF in Block mode          staging runs Count, so the first real Block was
#                              always going to be against live merchants.
#
# Pre-production tests all three before production sees them.
#
# The differences from production are limited to *quantity* -- fewer tasks, less
# storage, shorter retention. Nothing that changes the shape of the
# architecture, because a difference in shape is a difference that will not be
# caught here.
# ---------------------------------------------------------------------------

locals {
  common_tags = {
    Project     = "merchant-platform"
    Environment = "preprod"
    Owner       = var.owner
    CostCentre  = var.cost_centre
    ManagedBy   = "terraform"
    Repository  = var.repository
    StatePath   = "env/preprod/terraform.tfstate"
  }
}

module "platform" {
  source = "../../modules/platform"

  project     = "merchant-platform"
  environment = "preprod"

  # Not a copy-paste artefact. See the header comment.
  is_production = true

  network       = var.network
  load_balancer = var.load_balancer
  compute       = var.compute
  database      = var.database
  alerting      = var.alerting

  iam_permissions_boundary_arn = var.iam_permissions_boundary_arn
  tags                         = local.common_tags
}