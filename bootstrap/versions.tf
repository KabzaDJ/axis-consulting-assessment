terraform {
  # 1.10 is the floor because the environment backends use S3-native state
  # locking (`use_lockfile`), which removes the DynamoDB lock table entirely.
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.70"
    }
  }

  # Bootstrap deliberately starts with local state: it creates the bucket that
  # every other state file lives in. See bootstrap/README.md for the one-time
  # `terraform init -migrate-state` step that moves this state into the bucket
  # it just created.
}
