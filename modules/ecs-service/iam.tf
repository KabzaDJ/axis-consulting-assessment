# ---------------------------------------------------------------------------
# Task IAM
#
# Two roles with genuinely different jobs, which is why ECS separates them:
#
#   execution role  used by the ECS *agent*, before the container starts. Pulls
#                   the image, creates log streams, resolves secrets. The
#                   application code never holds these credentials.
#   task role       assumed by the application itself at runtime. This is what
#                   an application compromise gets access to, so it starts empty
#                   and grows only by explicit input.
#
# AmazonECSTaskExecutionRolePolicy, the managed policy normally attached here,
# grants logs:CreateLogStream and logs:PutLogEvents on "*" and ECR reads on
# every repository. The equivalent scoped policy below is written out instead:
# specific log group, specific repositories, specific secrets, specific key.
# ---------------------------------------------------------------------------

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

data "aws_region" "current" {}

locals {
  secrets_kms_key_arn = coalesce(var.secrets_kms_key_arn, var.kms_key_arn)

  ecr_resources = length(var.ecr_repository_arns) > 0 ? var.ecr_repository_arns : [
    "arn:${data.aws_partition.current.partition}:ecr:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:repository/*"
  ]

  # secret_references may point at a specific JSON key using the
  # arn:...:secret:name-abc123:password:: form. IAM matches on the secret ARN,
  # so the key/version-stage suffix has to be stripped before use in a policy.
  secret_arns = distinct([
    for arn in values(var.secret_references) :
    length(split(":", arn)) > 7 ? join(":", slice(split(":", arn), 0, 7)) : arn
  ])
}

data "aws_iam_policy_document" "task_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }

    # Without these, any ECS task in any account could in principle be used to
    # assume this role via the shared service principal.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:${data.aws_partition.current.partition}:ecs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:*"]
    }
  }
}

# ---------------------------------------------------------------------------
# Execution role
# ---------------------------------------------------------------------------

resource "aws_iam_role" "execution" {
  name                 = "${var.name_prefix}-ecs-execution"
  description          = "Used by the ECS agent to pull images, write logs and resolve secrets"
  assume_role_policy   = data.aws_iam_policy_document.task_assume.json
  permissions_boundary = var.iam_permissions_boundary_arn

  tags = merge(local.tags, { Name = "${var.name_prefix}-ecs-execution" })
}

data "aws_iam_policy_document" "execution" {
  # GetAuthorizationToken vends a registry token and takes no resource, so "*"
  # is the only valid form. It is a token request, not data access.
  statement {
    sid       = "EcrAuthToken"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid    = "EcrPullSpecificRepositories"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:GetDownloadUrlForLayer",
      "ecr:BatchGetImage",
    ]
    resources = local.ecr_resources
  }

  statement {
    sid    = "WriteApplicationLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = ["${aws_cloudwatch_log_group.app.arn}:*"]
  }

  # Only the secrets this task actually references.
  dynamic "statement" {
    for_each = length(local.secret_arns) > 0 ? [1] : []

    content {
      sid    = "ResolveTaskSecrets"
      effect = "Allow"
      actions = [
        "secretsmanager:GetSecretValue",
      ]
      resources = local.secret_arns
    }
  }

  # Needed to decrypt the CMK-encrypted secrets above. Writing to the log group
  # does not require this: CloudWatch Logs encrypts server-side using its own
  # grant on the key, not the caller's permissions.
  dynamic "statement" {
    for_each = length(local.secret_arns) > 0 ? [1] : []

    content {
      sid       = "DecryptSecrets"
      effect    = "Allow"
      actions   = ["kms:Decrypt"]
      resources = [local.secrets_kms_key_arn]
    }
  }
}

resource "aws_iam_role_policy" "execution" {
  name   = "ecs-execution"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.execution.json
}

# ---------------------------------------------------------------------------
# Task role
# ---------------------------------------------------------------------------

resource "aws_iam_role" "task" {
  name                 = "${var.name_prefix}-ecs-task"
  description          = "Assumed by the application at runtime"
  assume_role_policy   = data.aws_iam_policy_document.task_assume.json
  permissions_boundary = var.iam_permissions_boundary_arn

  tags = merge(local.tags, { Name = "${var.name_prefix}-ecs-task" })
}

# The only default grant is the SSM channel plumbing for ECS Exec. Session
# Manager requires "*" on these four actions -- the channel does not exist as a
# resource until it is opened -- but authorisation to open a session is still
# gated on ecs:ExecuteCommand against the specific cluster, which this role does
# not hold. Engineers get that permission through their own SSO role.
data "aws_iam_policy_document" "task_exec_channel" {
  count = var.enable_execute_command ? 1 : 0

  statement {
    sid    = "SsmSessionChannel"
    effect = "Allow"
    actions = [
      "ssmmessages:CreateControlChannel",
      "ssmmessages:CreateDataChannel",
      "ssmmessages:OpenControlChannel",
      "ssmmessages:OpenDataChannel",
    ]
    resources = ["*"]
  }

  statement {
    sid    = "EncryptExecSession"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey",
    ]
    resources = [var.kms_key_arn]
  }

  # Required by the *task* role, not the execution role, when the cluster is
  # configured with logging = OVERRIDE to a CloudWatch log group. Without these
  # the session still opens but nothing is recorded -- which is the worst
  # outcome, because the audit trail is the entire justification for allowing
  # shell access to production at all.
  #
  # DescribeLogGroups cannot be resource-scoped: it is a list operation, and AWS
  # documents it against "*" for exactly this purpose.
  statement {
    sid       = "DiscoverExecAuditLogGroup"
    effect    = "Allow"
    actions   = ["logs:DescribeLogGroups"]
    resources = ["*"]
  }

  statement {
    sid    = "WriteExecAuditLog"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:DescribeLogStreams",
      "logs:PutLogEvents",
    ]
    resources = ["${aws_cloudwatch_log_group.exec.arn}:*"]
  }
}

resource "aws_iam_role_policy" "task_exec_channel" {
  count = var.enable_execute_command ? 1 : 0

  name   = "ecs-exec-channel"
  role   = aws_iam_role.task.id
  policy = one(data.aws_iam_policy_document.task_exec_channel[*].json)
}

# The application's own AWS access, supplied explicitly by the caller so it is
# reviewed as a deliberate change rather than accumulating on a shared role.
resource "aws_iam_role_policy" "task_additional" {
  count = var.additional_task_role_policy_json != null ? 1 : 0

  name   = "application-permissions"
  role   = aws_iam_role.task.id
  policy = var.additional_task_role_policy_json
}