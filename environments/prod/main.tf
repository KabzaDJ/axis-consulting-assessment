# ---------------------------------------------------------------------------
# Production environment
#
# This directory is deliberately thin: a backend, a provider, tag construction,
# and one module call. All of the wiring lives in modules/platform. Adding a
# component means editing one composition module rather than every environment
# and hoping they stay in step.
#
# The forwarded variables are typed `any` here. The schema is defined once, in
# modules/platform/variables.tf, with optional() defaults and validation. Copying
# those object types into every environment would be three places to keep in
# sync, and they would eventually diverge.
# ---------------------------------------------------------------------------

locals {
  # The organisation-wide tag contract. Applied via provider default_tags, and
  # passed to the platform module so the contract is validated rather than
  # merely intended.
  common_tags = {
    Project     = "merchant-platform"
    Environment = "prod"
    Owner       = var.owner
    CostCentre  = var.cost_centre
    ManagedBy   = "terraform"
    Repository  = var.repository
    StatePath   = "env/prod/terraform.tfstate"
  }
}

module "platform" {
  source = "../../modules/platform"

  project       = "merchant-platform"
  environment   = "prod"
  is_production = true

  network       = var.network
  load_balancer = var.load_balancer
  compute       = var.compute
  database      = var.database
  alerting      = var.alerting

  iam_permissions_boundary_arn = var.iam_permissions_boundary_arn
  tags                         = local.common_tags
}