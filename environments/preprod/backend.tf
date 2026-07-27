terraform {
  # Same bucket, its own key prefix. A mistake while applying pre-production
  # cannot lock or corrupt production state, and vice versa.
  backend "s3" {
    bucket       = "merchant-platform-tfstate-111111111111" # REPLACE: bootstrap output state_bucket_name
    key          = "env/preprod/terraform.tfstate"
    region       = "eu-west-1"
    encrypt      = true
    kms_key_id   = "alias/terraform-state" # REPLACE if the alias differs
    use_lockfile = true
  }
}