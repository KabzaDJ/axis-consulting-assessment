terraform {
  # Same bucket, different key. A separate state file per environment means an
  # apply here cannot lock or corrupt production state.
  #
  # In the target multi-account layout this bucket lives in a shared management
  # account and the CI apply role assumes into each workload account -- see the
  # environment separation section of the root README.
  backend "s3" {
    bucket       = "merchant-platform-tfstate-111111111111" # REPLACE: bootstrap output state_bucket_name
    key          = "env/staging/terraform.tfstate"
    region       = "eu-west-1"
    encrypt      = true
    kms_key_id   = "alias/terraform-state" # REPLACE if the alias differs
    use_lockfile = true
  }
}