terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # Pinned to a minor range, with .terraform.lock.hcl committed. The
      # constraint permits patch and minor upgrades; the lock file is what makes
      # CI and every engineer resolve to the identical provider build, so a plan
      # produced locally matches the plan produced in CI.
      version = "~> 5.70"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}