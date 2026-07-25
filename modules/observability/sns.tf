# ---------------------------------------------------------------------------
# Alert routing
#
# Two topics, deliberately. A single channel that mixes "customers cannot check
# out" with "disk is at 70%" trains people to ignore both, and the second one is
# the one that matters.
#
#   critical  customer-visible impact. Page someone.
#   warning   needs attention today. Ticket or chat.
#
# Email subscriptions are the starting point because they need no third-party
# integration. Before go-live, point the critical topic at PagerDuty or Opsgenie
# so an alert has an owner and an escalation path rather than an inbox.
# ---------------------------------------------------------------------------

locals {
  tags = merge(var.tags, { Component = "observability" })
}

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

data "aws_region" "current" {}

resource "aws_sns_topic" "critical" {
  name              = "${var.name_prefix}-alerts-critical"
  display_name      = "${var.name_prefix} critical"
  kms_master_key_id = var.kms_key_arn

  tags = merge(local.tags, {
    Name     = "${var.name_prefix}-alerts-critical"
    Severity = "critical"
  })
}

resource "aws_sns_topic" "warning" {
  name              = "${var.name_prefix}-alerts-warning"
  display_name      = "${var.name_prefix} warning"
  kms_master_key_id = var.kms_key_arn

  tags = merge(local.tags, {
    Name     = "${var.name_prefix}-alerts-warning"
    Severity = "warning"
  })
}

# CloudWatch and RDS event notifications need explicit permission to publish;
# the topic's default policy only allows the owning account's IAM principals.
data "aws_iam_policy_document" "topic" {
  for_each = {
    critical = aws_sns_topic.critical.arn
    warning  = aws_sns_topic.warning.arn
  }

  statement {
    sid       = "AllowAwsServicesToPublish"
    effect    = "Allow"
    actions   = ["SNS:Publish"]
    resources = [each.value]

    principals {
      type = "Service"
      identifiers = [
        "cloudwatch.amazonaws.com",
        "events.amazonaws.com",
        "rds.amazonaws.com",
      ]
    }

    # Confused-deputy protection: only alarms and events owned by this account.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "critical" {
  arn    = aws_sns_topic.critical.arn
  policy = data.aws_iam_policy_document.topic["critical"].json
}

resource "aws_sns_topic_policy" "warning" {
  arn    = aws_sns_topic.warning.arn
  policy = data.aws_iam_policy_document.topic["warning"].json
}

resource "aws_sns_topic_subscription" "critical_email" {
  for_each = toset(var.critical_alert_emails)

  topic_arn = aws_sns_topic.critical.arn
  protocol  = "email"
  endpoint  = each.key
}

resource "aws_sns_topic_subscription" "warning_email" {
  for_each = toset(var.warning_alert_emails)

  topic_arn = aws_sns_topic.warning.arn
  protocol  = "email"
  endpoint  = each.key
}

# ---------------------------------------------------------------------------
# RDS event subscription
#
# These are the events CloudWatch metrics cannot tell you about: a failover
# happened, storage autoscaling kicked in, a maintenance action is pending. A
# Multi-AZ failover is invisible in the metrics apart from a brief connection
# blip, and it is exactly the thing you want to know occurred.
# ---------------------------------------------------------------------------

resource "aws_db_event_subscription" "this" {
  name      = "${var.name_prefix}-rds-events"
  sns_topic = aws_sns_topic.critical.arn

  source_type = "db-instance"
  source_ids  = [var.db_instance_id]

  event_categories = [
    "availability",
    "failover",
    "failure",
    "low storage",
    "maintenance",
    "deletion",
  ]

  tags = merge(local.tags, { Name = "${var.name_prefix}-rds-events" })

  depends_on = [aws_sns_topic_policy.critical]
}