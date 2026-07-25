# ---------------------------------------------------------------------------
# Staging environment
#
# Structurally identical to production and calls the same composition module.
# That is the point: staging is only a useful pre-production gate if it is
# built by the same code. What differs is scale and cost, expressed entirely in
# terraform.tfvars -- not in different Terraform.
#
# is_production = false relaxes the guard-rail preconditions in the platform
# module, which is what allows single-NAT, single-AZ database and a skippable
# final snapshot here.
# ---------------------------------------------------------------------------

locals {
  common_tags = {
    Project     = "merchant-platform"
    Environment = "staging"
    Owner       = var.owner
    CostCentre  = var.cost_centre
    ManagedBy   = "terraform"
    Repository  = var.repository
    StatePath   = "env/staging/terraform.tfstate"
  }
}

module "platform" {
  source = "../../modules/platform"

  project       = "merchant-platform"
  environment   = "staging"
  is_production = false

  network       = var.network
  load_balancer = var.load_balancer
  compute       = var.compute
  database      = var.database
  alerting      = var.alerting

  iam_permissions_boundary_arn = var.iam_permissions_boundary_arn
  tags                         = local.common_tags
}