# ---------------------------------------------------------------------------
# GitHub Actions -> AWS via OIDC
#
# No long-lived access keys anywhere. GitHub exchanges a short-lived OIDC token
# for temporary credentials, and the trust policy pins *which* workflow context
# may do so.
#
# Two roles, deliberately asymmetric:
#   plan  - assumable from any pull request. Read-only, plus write on its own
#           state lock. Broad read is unavoidable for a useful plan, so the
#           data plane (secret values, object contents) is explicitly denied.
#   apply - assumable only from a protected GitHub Environment, so the approval
#           gate is GitHub's required-reviewer check rather than a branch name
#           anyone with push access could create.
# ---------------------------------------------------------------------------

locals {
  github_enabled = var.enable_github_oidc && var.github_repository != null

  oidc_provider_arn = var.enable_github_oidc ? (
    var.create_github_oidc_provider
    ? one(aws_iam_openid_connect_provider.github[*].arn)
    : var.github_oidc_provider_arn
  ) : null

  # Regions the apply role may touch. Defaults to the bootstrap region when the
  # caller does not pin an explicit list.
  ci_regions = length(var.ci_managed_regions) > 0 ? var.ci_managed_regions : [var.aws_region]

  # IAM resources the apply role is allowed to manage, derived from the naming
  # patterns the platform modules use. Every role, policy and instance profile
  # they create is prefixed "<project>-<environment>-", so a pattern scope is
  # both tight and stable.
  #
  # Scoping matters more here than anywhere else in this policy: iam:PassRole,
  # iam:UpdateAssumeRolePolicy and iam:PutRolePermissionsBoundary on "*" are
  # each sufficient on their own to escalate to administrator.
  workload_role_arns = [
    for p in var.workload_iam_name_patterns :
    "arn:${local.partition}:iam::${local.account_id}:role/${p}"
  ]

  workload_policy_arns = [
    for p in var.workload_iam_name_patterns :
    "arn:${local.partition}:iam::${local.account_id}:policy/${p}"
  ]

  workload_instance_profile_arns = [
    for p in var.workload_iam_name_patterns :
    "arn:${local.partition}:iam::${local.account_id}:instance-profile/${p}"
  ]
}

resource "aws_iam_openid_connect_provider" "github" {
  count = var.enable_github_oidc && var.create_github_oidc_provider ? 1 : 0

  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]

  # AWS validates GitHub's certificate chain against its own trust store, so
  # these values are no longer security-critical -- but the argument is still
  # required. Both current GitHub intermediates are listed so a rotation on
  # their side does not break the provider.
  thumbprint_list = [
    "6938fd4d98bab03faadb97b34396831e3780aea1",
    "1c58a3a8518e8759bf075b76b750d4f2df264fcd",
  ]

  tags = {
    Name      = "github-actions-oidc"
    Component = "ci-identity"
  }
}

# ---------------------------------------------------------------------------
# Shared: access to remote state
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "state_access" {
  statement {
    sid       = "ListStateBucket"
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.state.arn]
  }

  # Write is required even for `plan`: S3-native locking creates and deletes a
  # .tflock object alongside the state file.
  statement {
    sid    = "ReadWriteStateObjects"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
    ]
    resources = ["${aws_s3_bucket.state.arn}/env/*"]
  }

  statement {
    sid    = "UseStateKey"
    effect = "Allow"
    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:GenerateDataKey",
      "kms:DescribeKey",
    ]
    resources = [aws_kms_key.state.arn]
  }
}

resource "aws_iam_policy" "state_access" {
  count = local.github_enabled ? 1 : 0

  name        = "terraform-ci-state-access"
  description = "Read/write Terraform state objects and use the state KMS key"
  policy      = data.aws_iam_policy_document.state_access.json

  tags = {
    Name      = "terraform-ci-state-access"
    Component = "ci-identity"
  }
}

# ---------------------------------------------------------------------------
# Plan role
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "plan_trust" {
  count = local.github_enabled ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Pinned to this repository. Without the sub condition, *any* GitHub
    # repository on the internet could assume the role.
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values = [
        "repo:${var.github_repository}:pull_request",
        "repo:${var.github_repository}:ref:refs/heads/main",
      ]
    }
  }
}

resource "aws_iam_role" "plan" {
  count = local.github_enabled ? 1 : 0

  name                 = "terraform-ci-plan"
  description          = "Read-only role used by GitHub Actions to run terraform plan on pull requests"
  assume_role_policy   = one(data.aws_iam_policy_document.plan_trust[*].json)
  max_session_duration = 3600

  tags = {
    Name      = "terraform-ci-plan"
    Component = "ci-identity"
    Privilege = "read-only"
  }
}

resource "aws_iam_role_policy_attachment" "plan_readonly" {
  count = local.github_enabled ? 1 : 0

  role       = aws_iam_role.plan[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role_policy_attachment" "plan_state" {
  count = local.github_enabled ? 1 : 0

  role       = aws_iam_role.plan[0].name
  policy_arn = aws_iam_policy.state_access[0].arn
}

# ReadOnlyAccess is broader than "describe infrastructure": it also grants
# s3:GetObject, secretsmanager:GetSecretValue and DynamoDB reads. A plan needs
# none of those, and a compromised PR workflow would. Deny them explicitly,
# carving out only the state bucket/key the plan genuinely needs.
data "aws_iam_policy_document" "plan_deny_data_plane" {
  statement {
    sid    = "DenySecretAndParameterValues"
    effect = "Deny"
    actions = [
      "secretsmanager:GetSecretValue",
      "secretsmanager:BatchGetSecretValue",
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
    ]

    # NOT resources = ["*"]. Two reasons, one functional and one honest.
    #
    # Functional: Terraform refreshes aws_secretsmanager_secret_version during
    # plan, and that refresh calls GetSecretValue. A blanket deny makes every
    # plan fail on refresh -- the gate would block itself, and ignore_changes
    # does not help because refresh happens before diffing.
    #
    # Honest: a blanket deny would not have bought what it appeared to. The plan
    # role can already read Terraform state and decrypt it with the state key,
    # and the application password is in that state. Denying the API while
    # leaving the state path open was security theatre. The deny is therefore
    # scoped to everything EXCEPT this platform's own secrets, which is what it
    # was actually achieving, stated plainly.
    #
    # The real fix is to stop putting the password in state at all -- IAM
    # database authentication. Tracked in docs/improvements.md.
    not_resources = var.plan_readable_secret_arn_patterns
  }

  statement {
    sid    = "DenyObjectAndItemReadsOutsideState"
    effect = "Deny"
    actions = [
      "s3:GetObject",
      "s3:GetObjectVersion",
      "dynamodb:GetItem",
      "dynamodb:BatchGetItem",
      "dynamodb:Query",
      "dynamodb:Scan",
      "rds-data:ExecuteStatement",
      "rds-data:BatchExecuteStatement",
    ]
    not_resources = ["${aws_s3_bucket.state.arn}/env/*"]
  }

  statement {
    sid           = "DenyDecryptOutsideStateKey"
    effect        = "Deny"
    actions       = ["kms:Decrypt"]
    not_resources = [aws_kms_key.state.arn]
  }
}

resource "aws_iam_role_policy" "plan_deny_data_plane" {
  count = local.github_enabled ? 1 : 0

  name   = "deny-data-plane-reads"
  role   = aws_iam_role.plan[0].id
  policy = data.aws_iam_policy_document.plan_deny_data_plane.json
}

# ---------------------------------------------------------------------------
# Permissions boundary for workload roles
#
# The apply role may create IAM roles (ECS task roles, RDS monitoring roles,
# flow-log roles). Without a boundary, "can create a role" is equivalent to
# "is an administrator": create a role with AdministratorAccess, assume it,
# done. The boundary caps whatever the created role can ever do, and the apply
# role is only allowed to create roles that carry it.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "workload_boundary" {
  statement {
    sid    = "AllowWorkloadRuntimeServices"
    effect = "Allow"
    actions = [
      "logs:*",
      "ecr:Get*",
      "ecr:BatchGet*",
      "ecr:BatchCheckLayerAvailability",
      "ecr:DescribeImages",
      "secretsmanager:GetSecretValue",
      "secretsmanager:DescribeSecret",
      "kms:Decrypt",
      "kms:GenerateDataKey",
      "ssmmessages:*",
      "ssm:UpdateInstanceInformation",
      "cloudwatch:PutMetricData",
      "xray:Put*",
      "s3:GetObject",
      "s3:PutObject",
      "s3:ListBucket",
      "sqs:*",
      "sns:Publish",
      "rds-db:connect",
    ]
    resources = ["*"]
  }

  # A role that can rewrite IAM, or drop its own boundary, is not bounded.
  statement {
    sid    = "DenyIdentityAndBoundaryEscape"
    effect = "Deny"
    actions = [
      "iam:*",
      "organizations:*",
      "account:*",
      "sts:AssumeRole",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "workload_boundary" {
  name        = "workload-permissions-boundary"
  description = "Ceiling on what any Terraform-created workload role can do"
  policy      = data.aws_iam_policy_document.workload_boundary.json

  tags = {
    Name      = "workload-permissions-boundary"
    Component = "iam-guardrail"
  }
}

# ---------------------------------------------------------------------------
# Apply role
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "apply_trust" {
  count = local.github_enabled ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # environment: rather than ref: -- GitHub Environments support required
    # reviewers and wait timers, so approval is enforced by GitHub before the
    # token is ever minted.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = [for env in var.github_apply_environments : "repo:${var.github_repository}:environment:${env}"]
    }
  }
}

resource "aws_iam_role" "apply" {
  count = local.github_enabled ? 1 : 0

  name                 = "terraform-ci-apply"
  description          = "Role used by GitHub Actions to apply infrastructure changes from a protected environment"
  assume_role_policy   = one(data.aws_iam_policy_document.apply_trust[*].json)
  max_session_duration = 3600

  tags = {
    Name      = "terraform-ci-apply"
    Component = "ci-identity"
    Privilege = "mutating"
  }
}

resource "aws_iam_role_policy_attachment" "apply_state" {
  count = local.github_enabled ? 1 : 0

  role       = aws_iam_role.apply[0].name
  policy_arn = aws_iam_policy.state_access[0].arn
}

# Scoped by *service* and *region* rather than by resource ARN. Resource-level
# scoping is impossible for the Create* calls that make up most of an apply --
# the ARN does not exist yet. The controls that do bite are: only these
# services, only these regions, plus the explicit denies below.
data "aws_iam_policy_document" "apply_infrastructure" {
  statement {
    sid    = "ManageBaselineInfrastructure"
    effect = "Allow"
    actions = [
      "acm:Describe*",
      "acm:List*",
      "application-autoscaling:*",
      "cloudwatch:*",
      "ec2:*",
      "ecr:*",
      "ecs:*",
      "elasticloadbalancing:*",
      "kms:*",
      "logs:*",
      "rds:*",
      "route53:*",
      "s3:*",
      "secretsmanager:*",
      "servicediscovery:*",
      "sns:*",
      "wafv2:*",
    ]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = local.ci_regions
    }
  }

  # Global services have no region in the request context, so they need their
  # own statement. Kept to the read/describe and tagging calls a plan or apply
  # of this stack actually makes.
  statement {
    sid    = "GlobalReadAndTagging"
    effect = "Allow"
    actions = [
      "iam:Get*",
      "iam:List*",
      "iam:Tag*",
      "iam:Untag*",
      "sts:GetCallerIdentity",
      "tag:Get*",
    ]
    resources = ["*"]
  }

  # PassRole is separated out and scoped, because `iam:PassRole` on "*" is one
  # of the most direct privilege escalation paths in AWS: hand an existing
  # administrator role to a service you control and inherit its permissions.
  # Restricted to roles matching the workload naming pattern, and further to the
  # services those roles are actually built for.
  statement {
    sid       = "PassWorkloadRolesToTheirServices"
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = local.workload_role_arns

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values = [
        "ecs-tasks.amazonaws.com",
        "ecs.amazonaws.com",
        "monitoring.rds.amazonaws.com",
        "vpc-flow-logs.amazonaws.com",
        "application-autoscaling.amazonaws.com",
      ]
    }
  }

  statement {
    sid    = "ManageServiceLinkedRoles"
    effect = "Allow"
    actions = [
      "iam:CreateServiceLinkedRole",
      "iam:DeleteServiceLinkedRole",
    ]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values = [
        "ecs.amazonaws.com",
        "rds.amazonaws.com",
        "elasticloadbalancing.amazonaws.com",
        "ecs.application-autoscaling.amazonaws.com",
        "wafv2.amazonaws.com",
      ]
    }
  }

  # Workload roles may be created, and have their boundary set, only when that
  # boundary is the workload boundary.
  #
  # PutRolePermissionsBoundary belongs HERE rather than in the lifecycle
  # statement below. Unconditioned, it would undo the whole scheme: create a
  # role with the correct boundary, then swap the boundary for a permissive
  # policy. The condition makes the boundary the only boundary this role can
  # ever set.
  statement {
    sid    = "ManageBoundedWorkloadRoles"
    effect = "Allow"
    actions = [
      "iam:CreateRole",
      "iam:PutRolePolicy",
      "iam:AttachRolePolicy",
      "iam:PutRolePermissionsBoundary",
    ]
    resources = local.workload_role_arns

    condition {
      test     = "StringEquals"
      variable = "iam:PermissionsBoundary"
      values   = [aws_iam_policy.workload_boundary.arn]
    }
  }

  # Scoped to the workload naming pattern rather than "*". UpdateAssumeRolePolicy
  # on any role is an escalation path in its own right -- rewrite the trust
  # policy of a privileged role to trust you, then assume it. Confining these
  # actions to roles this pipeline created closes that.
  statement {
    sid    = "ManageWorkloadRoleLifecycle"
    effect = "Allow"
    actions = [
      "iam:DeleteRole",
      "iam:DeleteRolePolicy",
      "iam:DetachRolePolicy",
      "iam:UpdateAssumeRolePolicy",
      "iam:DeleteRolePermissionsBoundary",
      "iam:CreateInstanceProfile",
      "iam:DeleteInstanceProfile",
      "iam:AddRoleToInstanceProfile",
      "iam:RemoveRoleFromInstanceProfile",
    ]
    resources = concat(local.workload_role_arns, local.workload_instance_profile_arns)
  }

  statement {
    sid    = "ManageWorkloadCustomerPolicies"
    effect = "Allow"
    actions = [
      "iam:CreatePolicy",
      "iam:DeletePolicy",
      "iam:CreatePolicyVersion",
      "iam:DeletePolicyVersion",
    ]
    resources = local.workload_policy_arns
  }
}

resource "aws_iam_policy" "apply_infrastructure" {
  count = local.github_enabled ? 1 : 0

  name        = "terraform-ci-apply-infrastructure"
  description = "Service- and region-scoped permissions for the Terraform apply role"
  policy      = data.aws_iam_policy_document.apply_infrastructure.json

  tags = {
    Name      = "terraform-ci-apply-infrastructure"
    Component = "ci-identity"
  }
}

resource "aws_iam_role_policy_attachment" "apply_infrastructure" {
  count = local.github_enabled ? 1 : 0

  role       = aws_iam_role.apply[0].name
  policy_arn = aws_iam_policy.apply_infrastructure[0].arn
}

# Blast-radius limits on the apply role. Two things matter here: it must not be
# able to escalate by editing its own permissions, and it must not be able to
# destroy the state bucket or state key that everything else depends on.
data "aws_iam_policy_document" "apply_guardrails" {
  count = local.github_enabled ? 1 : 0

  statement {
    sid    = "DenySelfModification"
    effect = "Deny"
    actions = [
      "iam:*",
    ]
    resources = [
      aws_iam_role.apply[0].arn,
      aws_iam_role.plan[0].arn,
      aws_iam_policy.workload_boundary.arn,
      aws_iam_policy.apply_infrastructure[0].arn,
      aws_iam_policy.state_access[0].arn,
    ]
  }

  statement {
    sid    = "ProtectStateBackend"
    effect = "Deny"
    actions = [
      "s3:DeleteBucket",
      "s3:DeleteBucketPolicy",
      "s3:PutBucketVersioning",
      "s3:PutEncryptionConfiguration",
    ]
    resources = [aws_s3_bucket.state.arn]
  }

  statement {
    sid    = "DenyKeyDestruction"
    effect = "Deny"
    actions = [
      "kms:ScheduleKeyDeletion",
      "kms:DisableKey",
      "kms:PutKeyPolicy",
    ]
    resources = [aws_kms_key.state.arn]
  }

  statement {
    sid    = "DenyIdentityAndOrgChanges"
    effect = "Deny"
    actions = [
      "iam:CreateUser",
      "iam:CreateAccessKey",
      "iam:CreateLoginProfile",
      "iam:UpdateLoginProfile",
      "iam:DeactivateMFADevice",
      "iam:CreateSAMLProvider",
      "iam:UpdateSAMLProvider",
      "iam:CreateOpenIDConnectProvider",
      "iam:UpdateOpenIDConnectProviderThumbprint",
      "organizations:*",
      "account:*",
      "cloudtrail:DeleteTrail",
      "cloudtrail:StopLogging",
      "guardduty:DeleteDetector",
      "config:DeleteConfigRule",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "apply_guardrails" {
  count = local.github_enabled ? 1 : 0

  name   = "apply-guardrails"
  role   = aws_iam_role.apply[0].id
  policy = one(data.aws_iam_policy_document.apply_guardrails[*].json)
}