provider "aws" {
  region = var.aws_region

  # Guard rail. Without it, a stale AWS_PROFILE pointing at staging would let a
  # production apply build a second copy of the platform in the wrong account,
  # and the failure would only surface once someone went looking for it.
  allowed_account_ids = [var.aws_account_id]

  # The organisation-wide tag set, applied to everything this provider creates
  # without each resource having to remember. Modules add Name, Component, Tier
  # and DataClassification on top; identical key/value pairs between default_tags
  # and a resource's own tags are a no-op.
  default_tags {
    tags = local.common_tags
  }
}