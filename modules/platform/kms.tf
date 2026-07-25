# ---------------------------------------------------------------------------
# Encryption keys
#
# Two customer-managed keys per environment, split by audience rather than by
# service:
#
#   logs  CloudWatch log groups, the ECS Exec channel, SNS topics. Read by many
#         engineers, routinely, during normal operations.
#   data  RDS storage, Performance Insights, credential secrets. Read by a
#         handful of principals and by AWS services on their behalf.
#
# One key for both would work and cost a dollar less per month, but it would
# also mean the key is not a meaningful access boundary: anyone who can decrypt
# a log group could decrypt a database snapshot. Splitting them keeps
# "can read logs" and "can read customer data" as separate grants.
#
# Customer-managed rather than AWS-managed keys, because AWS-managed keys cannot
# have a key policy, cannot be shared cross-account for snapshot copies to a
# disaster-recovery account, and their rotation is not under our control.
# ---------------------------------------------------------------------------

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

data "aws_region" "current" {}

locals {
  account_id  = data.aws_caller_identity.current.account_id
  partition   = data.aws_partition.current.partition
  region      = data.aws_region.current.name
  account_arn = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"
}

# ---------------------------------------------------------------------------
# Logs key
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "logs_key" {
  # Required. A key policy without account delegation is unmanageable, and AWS
  # warns on its absence.
  statement {
    sid       = "AllowAccountIAMDelegation"
    effect    = "Allow"
    actions   = ["kms:*"]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = [local.account_arn]
    }
  }

  # CloudWatch Logs encrypts on its own behalf, not on behalf of the caller, so
  # an IAM policy on the writer is not sufficient -- the service principal needs
  # an explicit grant here. The encryption-context condition confines that grant
  # to log groups in this account and region.
  statement {
    sid    = "AllowCloudWatchLogs"
    effect = "Allow"
    actions = [
      "kms:Encrypt*",
      "kms:Decrypt*",
      "kms:ReEncrypt*",
      "kms:GenerateDataKey*",
      "kms:Describe*",
    ]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["logs.${local.region}.amazonaws.com"]
    }

    condition {
      test     = "ArnLike"
      variable = "kms:EncryptionContext:aws:logs:arn"
      values   = ["arn:${local.partition}:logs:${local.region}:${local.account_id}:log-group:*"]
    }
  }

  # WAF request logs are written by the log-delivery service, which is a
  # different principal from CloudWatch Logs itself.
  statement {
    sid    = "AllowLogDelivery"
    effect = "Allow"
    actions = [
      "kms:Encrypt*",
      "kms:Decrypt*",
      "kms:ReEncrypt*",
      "kms:GenerateDataKey*",
      "kms:Describe*",
    ]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["delivery.logs.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }

  # Publishing to a CMK-encrypted SNS topic requires the publishing service to
  # be able to generate a data key. Without this, alarms fire and the
  # notification silently fails to deliver -- which is the worst possible
  # failure mode for an alerting path.
  statement {
    sid    = "AllowSnsPublishers"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey*",
    ]
    resources = ["*"]

    principals {
      type = "Service"
      identifiers = [
        "cloudwatch.amazonaws.com",
        "events.amazonaws.com",
        "rds.amazonaws.com",
        "sns.amazonaws.com",
      ]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_kms_key" "logs" {
  description             = "${local.name_prefix} log and alerting encryption"
  policy                  = data.aws_iam_policy_document.logs_key.json
  enable_key_rotation     = true
  deletion_window_in_days = var.kms_deletion_window_days

  tags = merge(var.tags, {
    Name      = "${local.name_prefix}-logs"
    Component = "security"
    KeyScope  = "logs-and-alerting"
  })
}

resource "aws_kms_alias" "logs" {
  name          = "alias/${local.name_prefix}-logs"
  target_key_id = aws_kms_key.logs.key_id
}

# ---------------------------------------------------------------------------
# Data key
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "data_key" {
  statement {
    sid       = "AllowAccountIAMDelegation"
    effect    = "Allow"
    actions   = ["kms:*"]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = [local.account_arn]
    }
  }

  # RDS and Secrets Manager act via grants created on behalf of the calling
  # principal, so account delegation above covers them. This statement exists
  # for the case that cannot use a grant: AWS Backup or a disaster-recovery
  # account copying an encrypted snapshot. It is scoped with ViaService so the
  # permission only applies through those services, not to direct API calls.
  statement {
    sid    = "AllowServiceUseViaRdsAndSecretsManager"
    effect = "Allow"
    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:ReEncrypt*",
      "kms:GenerateDataKey*",
      "kms:CreateGrant",
      "kms:DescribeKey",
    ]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = [local.account_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values = [
        "rds.${local.region}.amazonaws.com",
        "secretsmanager.${local.region}.amazonaws.com",
      ]
    }
  }
}

resource "aws_kms_key" "data" {
  description             = "${local.name_prefix} database and credential encryption"
  policy                  = data.aws_iam_policy_document.data_key.json
  enable_key_rotation     = true
  deletion_window_in_days = var.kms_deletion_window_days

  tags = merge(var.tags, {
    Name               = "${local.name_prefix}-data"
    Component          = "security"
    KeyScope           = "database-and-secrets"
    DataClassification = "confidential"
  })
}

resource "aws_kms_alias" "data" {
  name          = "alias/${local.name_prefix}-data"
  target_key_id = aws_kms_key.data.key_id
}