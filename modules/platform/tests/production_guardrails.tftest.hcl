# Proves the production guard rails actually fire.
#
# This matters more since pre-production was added. The entire argument for that
# environment is `is_production = true` in environments/preprod/main.tf -- if the
# preconditions behind that flag did not engage, pre-production would silently be
# a second staging while every document claimed otherwise.
#
# Preconditions are evaluated at plan, not validate, so `terraform validate`
# cannot prove any of this. mock_provider runs a real plan with no AWS
# credentials, which can.
#
# Run: terraform test  (from modules/platform)

mock_provider "aws" {
  # Mocked data sources return random strings by default, which several
  # resources reject before any precondition is reached. These four need
  # realistic shapes:
  #
  #   policy_document  aws_iam_role rejects a non-JSON assume_role_policy
  #   availability_zones  the network module slices this to az_count, which
  #                       fails against the empty default list
  #   partition        used to build managed-policy ARNs, which are validated
  #   caller_identity  account IDs appear in ARNs and must be 12 digits
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }

  mock_data "aws_availability_zones" {
    defaults = {
      names = ["eu-west-1a", "eu-west-1b", "eu-west-1c"]
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition = "aws"
    }
  }

  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "111111111111"
    }
  }

  mock_data "aws_region" {
    defaults = {
      name = "eu-west-1"
    }
  }
}

mock_provider "random" {}

variables {
  environment = "preprod"

  tags = {
    Project     = "merchant-platform"
    Environment = "preprod"
    Owner       = "platform-engineering"
    CostCentre  = "ENG-001"
    ManagedBy   = "terraform"
  }

  network = {
    vpc_cidr                   = "10.40.0.0/16"
    nat_gateway_mode           = "per_az"
    enable_flow_logs           = true
    enable_interface_endpoints = true
  }

  load_balancer = {
    certificate_arn            = "arn:aws:acm:eu-west-1:111111111111:certificate/00000000-0000-0000-0000-000000000000"
    enable_deletion_protection = true
  }

  compute = {
    container_image          = "111111111111.dkr.ecr.eu-west-1.amazonaws.com/app:1.0.0"
    min_capacity             = 2
    enable_execute_command   = false
    readonly_root_filesystem = true
  }

  database = {
    multi_az                = true
    deletion_protection     = true
    skip_final_snapshot     = false
    backup_retention_period = 7
    apply_immediately       = false
  }

  alerting = {
    critical_emails = ["platform-preprod-alerts@example.com"]
  }
}

# The configuration pre-production actually ships must be accepted.
run "preproduction_configuration_is_accepted" {
  command = plan

  variables {
    is_production = true
  }
}

# ---------------------------------------------------------------------------
# Each guard rail, violated one at a time. If any of these stops failing, a
# protection has been silently removed.
# ---------------------------------------------------------------------------

run "production_rejects_single_az_database" {
  command = plan

  variables {
    is_production = true
    database = {
      multi_az                = false # the violation
      deletion_protection     = true
      skip_final_snapshot     = false
      backup_retention_period = 7
      apply_immediately       = false
    }
  }

  expect_failures = [terraform_data.production_guard_rails]
}

run "production_rejects_single_nat_gateway" {
  command = plan

  variables {
    is_production = true
    network = {
      vpc_cidr                   = "10.40.0.0/16"
      nat_gateway_mode           = "single" # the violation
      enable_flow_logs           = true
      enable_interface_endpoints = true
    }
  }

  expect_failures = [terraform_data.production_guard_rails]
}

run "production_rejects_skippable_final_snapshot" {
  command = plan

  variables {
    is_production = true
    database = {
      multi_az                = true
      deletion_protection     = true
      skip_final_snapshot     = true # the violation
      backup_retention_period = 7
      apply_immediately       = false
    }
  }

  expect_failures = [terraform_data.production_guard_rails]
}

run "production_rejects_missing_critical_alert_subscriber" {
  command = plan

  variables {
    is_production = true
    alerting = {
      critical_emails = [] # the violation: alarms nobody receives
    }
  }

  expect_failures = [terraform_data.production_guard_rails]
}

run "production_rejects_single_task_minimum_capacity" {
  command = plan

  variables {
    is_production = true
    compute = {
      container_image          = "111111111111.dkr.ecr.eu-west-1.amazonaws.com/app:1.0.0"
      min_capacity             = 1 # the violation
      enable_execute_command   = false
      readonly_root_filesystem = true
    }
  }

  expect_failures = [terraform_data.production_guard_rails]
}

run "production_rejects_disabled_flow_logs" {
  command = plan

  variables {
    is_production = true
    network = {
      vpc_cidr                   = "10.40.0.0/16"
      nat_gateway_mode           = "per_az"
      enable_flow_logs           = false # the violation
      enable_interface_endpoints = true
    }
  }

  expect_failures = [terraform_data.production_guard_rails]
}

# The same relaxations must remain legal in a non-production environment --
# otherwise staging could not be cheap, and the flag would be pointless.
run "staging_may_relax_the_same_settings" {
  command = plan

  variables {
    is_production = false

    network = {
      vpc_cidr                   = "10.30.0.0/16"
      nat_gateway_mode           = "single"
      enable_flow_logs           = false
      enable_interface_endpoints = false
    }

    database = {
      multi_az                = false
      deletion_protection     = false
      skip_final_snapshot     = true
      backup_retention_period = 7
      apply_immediately       = true
    }

    alerting = {
      critical_emails = []
    }
  }
}