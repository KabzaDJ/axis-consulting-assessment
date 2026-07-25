provider "aws" {
  region = var.aws_region

  # Guard rail: fail fast if credentials point at the wrong account. Without
  # this, a mis-set AWS_PROFILE silently creates a second state bucket.
  allowed_account_ids = [var.aws_account_id]

  default_tags {
    tags = var.tags
  }
}