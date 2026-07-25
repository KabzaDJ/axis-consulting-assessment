# ---------------------------------------------------------------------------
# VPC flow logs
#
# When something goes wrong in a merchant platform, the first questions are
# "what connected to the database" and "did anything reach the internet that
# should not have". Flow logs are the only record that can answer either.
#
# Destination is CloudWatch Logs, chosen for Logs Insights: an on-call engineer
# can answer those questions with a query instead of standing up Athena mid
# incident. The trade-off is ingestion cost, which is why the aggregation
# interval defaults to 600s. At sustained high volume, S3 plus Athena is
# materially cheaper -- see docs/improvements.md.
# ---------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "flow_logs" {
  count = var.enable_flow_logs ? 1 : 0

  name              = "/aws/vpc/${var.name_prefix}/flow-logs"
  retention_in_days = var.flow_log_retention_days
  kms_key_id        = var.kms_key_arn

  tags = merge(local.tags, { Name = "${var.name_prefix}-flow-logs" })
}

data "aws_iam_policy_document" "flow_logs_assume" {
  count = var.enable_flow_logs ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["vpc-flow-logs.amazonaws.com"]
    }

    # Confused-deputy protection: without these, the trust policy would let the
    # flow logs service assume this role on behalf of any account's flow log.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:${data.aws_partition.current.partition}:ec2:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:vpc-flow-log/*"]
    }
  }
}

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

resource "aws_iam_role" "flow_logs" {
  count = var.enable_flow_logs ? 1 : 0

  name                 = "${var.name_prefix}-flow-logs"
  description          = "Allows the VPC flow logs service to write to CloudWatch Logs"
  assume_role_policy   = one(data.aws_iam_policy_document.flow_logs_assume[*].json)
  permissions_boundary = var.iam_permissions_boundary_arn

  tags = merge(local.tags, { Name = "${var.name_prefix}-flow-logs" })
}

# Scoped to this one log group, not logs:* on "*".
data "aws_iam_policy_document" "flow_logs" {
  count = var.enable_flow_logs ? 1 : 0

  statement {
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
      "logs:DescribeLogStreams",
    ]
    resources = [
      aws_cloudwatch_log_group.flow_logs[0].arn,
      "${aws_cloudwatch_log_group.flow_logs[0].arn}:*",
    ]
  }
}

resource "aws_iam_role_policy" "flow_logs" {
  count = var.enable_flow_logs ? 1 : 0

  name   = "write-flow-logs"
  role   = aws_iam_role.flow_logs[0].id
  policy = one(data.aws_iam_policy_document.flow_logs[*].json)
}

resource "aws_flow_log" "this" {
  count = var.enable_flow_logs ? 1 : 0

  vpc_id                   = aws_vpc.this.id
  traffic_type             = var.flow_log_traffic_type
  log_destination_type     = "cloud-watch-logs"
  log_destination          = aws_cloudwatch_log_group.flow_logs[0].arn
  iam_role_arn             = aws_iam_role.flow_logs[0].arn
  max_aggregation_interval = var.flow_log_max_aggregation_interval

  tags = merge(local.tags, { Name = "${var.name_prefix}-flow-log" })
}