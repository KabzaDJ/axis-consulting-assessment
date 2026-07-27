# ---------------------------------------------------------------------------
# Console mutation guardrail
#
# The problem: anyone with console write access can change infrastructure
# out of band. Terraform then either reverts it on the next apply (surprising
# the person who made the change) or fights it forever as drift. Neither is
# acceptable in a production account, and "we agreed not to use the console"
# is a convention, not a control.
#
# The control: deny mutating API calls to every principal EXCEPT the Terraform
# apply role and an explicitly named break-glass role. Reads stay open, so the
# console remains fully usable for investigation -- which is what people
# actually need it for during an incident.
#
# This document is rendered twice, because where it is enforced determines how
# strong it is:
#
#   As an SCP (correct, requires AWS Organizations)
#     Applies to every principal in the account including the account root.
#     Nobody can remove it from inside the account. The aws:PrincipalArn
#     exemption is what keeps Terraform working.
#     -> see the console_mutation_scp_json output
#
#   As an IAM policy attached to human roles (available today, single account)
#     Only binds the roles it is attached to, and an administrator can detach
#     it. Still worth having: it stops the accidental console change, which is
#     the common case, rather than the determined one.
#     -> see aws_iam_policy.deny_console_mutations
#
# Explicitly NOT denied, because these are what an engineer legitimately needs
# in production and denying them pushes people toward asking for admin:
#   ecs:ExecuteCommand           debug a running task (audited separately)
#   secretsmanager:GetSecretValue fetch master credentials to run a migration
#   rds:CreateDBSnapshot         take a manual snapshot before a risky change
#   logs:StartQuery              Logs Insights
#   everything read-only
# ---------------------------------------------------------------------------

locals {
  # Action patterns that change infrastructure. Deliberately pattern-based
  # rather than an exhaustive list: a new API added by AWS next month is
  # almost certainly called Create*, Modify*, Delete* or Put*, and will be
  # caught without anyone updating this file.
  mutating_action_patterns = [
    # Network
    "ec2:Create*", "ec2:Delete*", "ec2:Modify*", "ec2:Associate*",
    "ec2:Disassociate*", "ec2:Attach*", "ec2:Detach*", "ec2:Authorize*",
    "ec2:Revoke*", "ec2:ReleaseAddress", "ec2:AllocateAddress",
    "ec2:RunInstances", "ec2:TerminateInstances", "ec2:Replace*",

    # Compute
    "ecs:Create*", "ecs:Delete*", "ecs:Update*", "ecs:Register*",
    "ecs:Deregister*", "ecs:Put*",

    # Load balancing
    "elasticloadbalancing:Create*", "elasticloadbalancing:Delete*",
    "elasticloadbalancing:Modify*", "elasticloadbalancing:Set*",
    "elasticloadbalancing:Register*", "elasticloadbalancing:Deregister*",

    # Database. CreateDBSnapshot is carved out below.
    "rds:Delete*", "rds:Modify*", "rds:Reboot*", "rds:Restore*",
    "rds:CreateDBInstance", "rds:CreateDBCluster", "rds:CreateDBSubnetGroup",
    "rds:CreateDBParameterGroup", "rds:Promote*", "rds:Failover*",

    # Identity. The highest-value target, so no wildcards omitted.
    "iam:Create*", "iam:Delete*", "iam:Update*", "iam:Put*",
    "iam:Attach*", "iam:Detach*", "iam:Add*", "iam:Remove*",
    "iam:Set*", "iam:Tag*", "iam:Untag*",

    # Encryption
    "kms:Create*", "kms:Delete*", "kms:Disable*", "kms:Schedule*",
    "kms:Put*", "kms:Update*", "kms:Revoke*",

    # Secrets. GetSecretValue is a read and is not listed.
    "secretsmanager:Create*", "secretsmanager:Delete*", "secretsmanager:Put*",
    "secretsmanager:Update*", "secretsmanager:Restore*", "secretsmanager:Rotate*",

    # Edge protection
    "wafv2:Create*", "wafv2:Delete*", "wafv2:Update*", "wafv2:Put*",
    "wafv2:Associate*", "wafv2:Disassociate*",

    # Storage and observability configuration. Object writes are included
    # because no human needs to write into the state or log buckets by hand.
    "s3:Delete*", "s3:Put*", "s3:Create*",
    "logs:Delete*", "logs:PutRetentionPolicy", "logs:PutResourcePolicy",
    "logs:AssociateKmsKey", "logs:DisassociateKmsKey",
    "cloudwatch:Delete*", "cloudwatch:PutMetricAlarm",
    "cloudwatch:PutDashboard", "cloudwatch:SetAlarmState",
    "sns:Create*", "sns:Delete*", "sns:SetTopicAttributes",
    "application-autoscaling:Delete*", "application-autoscaling:Deregister*",
    "application-autoscaling:Put*", "application-autoscaling:Register*",
  ]

  # Break-glass exemptions. Every ARN here is a principal that can bypass the
  # guardrail, so the list should be short, reviewed, and its use alarmed on
  # via CloudTrail. Wildcards are permitted for role paths but are a smell.
  guardrail_exempt_arns = concat(
    local.github_enabled ? [aws_iam_role.apply[0].arn] : [],
    var.break_glass_principal_arns,
  )
}

data "aws_iam_policy_document" "deny_console_mutations" {
  statement {
    sid       = "DenyInfrastructureMutationOutsideTerraform"
    effect    = "Deny"
    actions   = local.mutating_action_patterns
    resources = ["*"]

    # As an SCP this is what keeps Terraform working; as an IAM policy on a
    # human role it never matches, and the Deny simply applies.
    condition {
      test     = "ArnNotLike"
      variable = "aws:PrincipalArn"
      values   = local.guardrail_exempt_arns
    }
  }

  # Carve-outs. These are mutating, and they are also the difference between a
  # guardrail people work with and one they route around by requesting admin.
  statement {
    sid    = "DenyEverythingExceptOperationalCarveOuts"
    effect = "Deny"
    actions = [
      "rds:DeleteDBSnapshot",
    ]
    resources = ["*"]

    condition {
      test     = "ArnNotLike"
      variable = "aws:PrincipalArn"
      values   = local.guardrail_exempt_arns
    }
  }
}

resource "aws_iam_policy" "deny_console_mutations" {
  count = var.create_console_mutation_guardrail ? 1 : 0

  name        = "deny-infrastructure-mutation-outside-terraform"
  description = "Attach to human/SSO roles. Denies mutating infrastructure API calls; reads and operational actions (ECS Exec, secret reads, manual snapshots, Logs Insights) remain permitted."
  policy      = data.aws_iam_policy_document.deny_console_mutations.json

  tags = {
    Name      = "deny-infrastructure-mutation-outside-terraform"
    Component = "iam-guardrail"
    Enforces  = "terraform-only-mutations"
  }
}

# Attaching it is left to the caller rather than done here, because the roles
# that need it are usually created by IAM Identity Center or an existing
# identity stack that this repository does not own.
resource "aws_iam_role_policy_attachment" "deny_console_mutations" {
  for_each = var.create_console_mutation_guardrail ? toset(var.guardrail_attach_role_names) : toset([])

  role       = each.key
  policy_arn = aws_iam_policy.deny_console_mutations[0].arn
}