# ---------------------------------------------------------------------------
# ECS cluster
#
# Fargate rather than EKS or an EC2 Auto Scaling Group. The reasoning is in
# modules/ecs-service/README.md; in short, this platform starts small and the
# team's time is better spent on the product than on patching nodes or running
# a Kubernetes control plane.
# ---------------------------------------------------------------------------

locals {
  tags = merge(var.tags, { Component = "compute" })
}

resource "aws_ecs_cluster" "this" {
  name = "${var.name_prefix}-cluster"

  setting {
    name  = "containerInsights"
    value = var.enable_container_insights ? "enabled" : "disabled"
  }

  # ECS Exec traffic is encrypted with the platform key and every session is
  # recorded. This is what makes "no SSH" workable in practice: engineers still
  # need to get into a container to diagnose a problem, and this gives them a
  # path that is authorised by IAM and auditable after the fact.
  configuration {
    execute_command_configuration {
      kms_key_id = var.kms_key_arn
      logging    = "OVERRIDE"

      log_configuration {
        cloud_watch_encryption_enabled = true
        cloud_watch_log_group_name     = aws_cloudwatch_log_group.exec.name
      }
    }
  }

  tags = merge(local.tags, { Name = "${var.name_prefix}-cluster" })
}

# Retained far longer than application logs: this is the record of who opened a
# shell in production and what they typed.
resource "aws_cloudwatch_log_group" "exec" {
  name              = "/aws/ecs/${var.name_prefix}/exec-audit"
  retention_in_days = var.exec_log_retention_days
  kms_key_id        = var.kms_key_arn

  tags = merge(local.tags, {
    Name               = "${var.name_prefix}-ecs-exec-audit"
    DataClassification = "audit"
  })
}

resource "aws_cloudwatch_log_group" "app" {
  name              = "/aws/ecs/${var.name_prefix}/${var.container_name}"
  retention_in_days = var.log_retention_days
  kms_key_id        = var.kms_key_arn

  tags = merge(local.tags, { Name = "${var.name_prefix}-app-logs" })
}

# Both capacity providers are registered even when the Spot weight is zero, so
# shifting load onto Spot later is a variable change rather than a cluster
# change.
resource "aws_ecs_cluster_capacity_providers" "this" {
  cluster_name       = aws_ecs_cluster.this.name
  capacity_providers = ["FARGATE", "FARGATE_SPOT"]

  default_capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
    base              = var.fargate_base
  }
}