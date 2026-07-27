# Guard tests for the ecs-service module.
#
# These exist because of a Terraform behaviour that is easy to get wrong:
# a validation block that references ANOTHER variable is not evaluated by
# `terraform validate` -- only at plan time. So the credential-free CI job that
# runs `validate` cannot catch the ECS Exec / read-only filesystem conflict,
# and the guard would have looked present while never firing until a real plan.
#
# `mock_provider` runs a real plan with a fake AWS provider, so these assertions
# execute the validation logic with no credentials and no AWS account. That
# makes the guard testable in CI alongside fmt and validate.
#
# Run: terraform test  (from modules/ecs-service)

mock_provider "aws" {
  # Without this, the mocked aws_iam_policy_document data sources return a
  # random string for `json`, and aws_iam_role rejects it as not-a-JSON-object
  # before any variable validation is reached. The policy content is irrelevant
  # to these tests -- only that it parses.
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
}

variables {
  name_prefix             = "test"
  vpc_id                  = "vpc-00000000000000000"
  vpc_cidr                = "10.0.0.0/16"
  subnet_ids              = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
  alb_security_group_id   = "sg-00000000000000000"
  alb_arn_suffix          = "app/test-alb/0000000000000000"
  target_group_arn        = "arn:aws:elasticloadbalancing:eu-west-1:111111111111:targetgroup/test/0000000000000000"
  target_group_arn_suffix = "targetgroup/test/0000000000000000"
  container_image         = "111111111111.dkr.ecr.eu-west-1.amazonaws.com/app:1.0.0"
  kms_key_arn             = "arn:aws:kms:eu-west-1:111111111111:key/00000000-0000-0000-0000-000000000000"
}

# AWS does not support the SSM agent on a read-only root filesystem. Enabling
# both produces a task that starts but whose ExecuteCommandAgent never reaches
# RUNNING -- a silent failure found at the moment somebody needs a shell.
run "rejects_ecs_exec_with_readonly_root_filesystem" {
  command = plan

  variables {
    enable_execute_command   = true
    readonly_root_filesystem = true
  }

  expect_failures = [var.enable_execute_command]
}

# The hardened production combination must remain valid.
run "accepts_hardened_production_combination" {
  command = plan

  variables {
    enable_execute_command   = false
    readonly_root_filesystem = true
  }
}

# The staging combination, where Exec is available, must also remain valid.
run "accepts_debuggable_staging_combination" {
  command = plan

  variables {
    enable_execute_command   = true
    readonly_root_filesystem = false
  }
}

# A mutable tag makes the deployed version unknowable and rollback impossible.
run "rejects_latest_image_tag" {
  command = plan

  variables {
    container_image = "111111111111.dkr.ecr.eu-west-1.amazonaws.com/app:latest"
  }

  expect_failures = [var.container_image]
}

# One task means every deployment and every AZ event is an outage.
run "rejects_single_task_desired_count" {
  command = plan

  variables {
    desired_count = 1
  }

  expect_failures = [var.desired_count]
}