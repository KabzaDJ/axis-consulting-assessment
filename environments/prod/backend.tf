terraform {
  # State lives in the bucket created by bootstrap/, under a key prefix unique
  # to this environment. One state file per environment means a mistake while
  # applying staging cannot corrupt or lock production state.
  #
  # `use_lockfile = true` uses S3-native conditional writes for locking
  # (Terraform 1.10+). This replaces the DynamoDB lock table: one less resource
  # to create, pay for, and forget to provision before a first apply.
  #
  # Values are hardcoded rather than variable because a backend block cannot
  # interpolate. Replace them with the bootstrap stack's outputs, or supply them
  # with `-backend-config` from CI.
  backend "s3" {
    bucket       = "merchant-platform-tfstate-111111111111" # REPLACE: bootstrap output state_bucket_name
    key          = "env/prod/terraform.tfstate"
    region       = "eu-west-1"
    encrypt      = true
    kms_key_id   = "alias/terraform-state" # REPLACE if the alias differs
    use_lockfile = true
  }
}