variable "aws_region" {
  description = "Region that holds the Terraform state bucket and CI IAM roles."
  type        = string
}

variable "aws_account_id" {
  description = "Account ID this bootstrap stack must run against. Acts as a guard rail against applying with the wrong credentials."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.aws_account_id))
    error_message = "aws_account_id must be a 12-digit AWS account ID."
  }
}

variable "state_bucket_name" {
  description = "Globally unique name for the S3 bucket holding Terraform state. Include the account ID or org name to avoid collisions."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.state_bucket_name))
    error_message = "state_bucket_name must be a valid S3 bucket name (lowercase, 3-63 chars)."
  }
}

variable "state_noncurrent_version_retention_days" {
  description = "How long superseded state versions are kept. This is the recovery window for a bad apply, so keep it generous."
  type        = number
  default     = 90

  validation {
    condition     = var.state_noncurrent_version_retention_days >= 30
    error_message = "Keep at least 30 days of state history; shorter windows have burned real recoveries."
  }
}

variable "trusted_admin_principal_arns" {
  description = "IAM principal ARNs (roles, not users) permitted to administer the state KMS key, in addition to the account root. Leave empty to rely on root/account-level IAM only."
  type        = list(string)
  default     = []
}

# ---------------------------------------------------------------------------
# GitHub Actions OIDC
# ---------------------------------------------------------------------------

variable "enable_github_oidc" {
  description = "Create the GitHub Actions OIDC provider and CI plan/apply roles. Disable if the account already has a central OIDC setup."
  type        = bool
  default     = true
}

variable "create_github_oidc_provider" {
  description = "Create the IAM OIDC provider for token.actions.githubusercontent.com. Set false and pass github_oidc_provider_arn if one already exists in the account (only one is permitted per account)."
  type        = bool
  default     = true
}

variable "github_oidc_provider_arn" {
  description = "ARN of a pre-existing GitHub OIDC provider. Required when create_github_oidc_provider is false."
  type        = string
  default     = null
}

variable "github_repository" {
  description = "GitHub repository allowed to assume the CI roles, as \"owner/repo\". Scoping to a single repo is what keeps these roles from being usable by any workflow on GitHub."
  type        = string
  default     = null

  validation {
    condition     = var.github_repository == null || can(regex("^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$", coalesce(var.github_repository, "x/x")))
    error_message = "github_repository must be in \"owner/repo\" form."
  }
}

variable "github_apply_environments" {
  description = "GitHub Environment names allowed to assume the apply role. Apply is gated on environment (not branch) so GitHub's required-reviewer protection is the approval gate."
  type        = list(string)
  default     = ["prod"]
}

variable "workload_iam_name_patterns" {
  description = "Name patterns for the IAM roles, policies and instance profiles the apply role may manage. Supports wildcards. Confines iam:PassRole, iam:UpdateAssumeRolePolicy and iam:PutRolePermissionsBoundary to resources this pipeline created -- each of those on \"*\" is on its own enough to escalate to administrator. Must cover every environment's name_prefix."
  type        = list(string)
  default     = ["merchant-platform-*"]

  validation {
    condition     = length(var.workload_iam_name_patterns) > 0
    error_message = "Provide at least one pattern; an empty list would deny the apply role all IAM management."
  }

  validation {
    condition     = !contains(var.workload_iam_name_patterns, "*")
    error_message = "A bare \"*\" defeats the purpose of this variable. Use a prefix such as \"merchant-platform-*\"."
  }
}

variable "ci_managed_regions" {
  description = "Regions the CI apply role may operate in. Enforced with an aws:RequestedRegion condition so a compromised workflow cannot spin up resources in an unmonitored region."
  type        = list(string)
  default     = []
}

variable "plan_readable_secret_arn_patterns" {
  description = "Secret ARN patterns the plan role is NOT denied from reading. Terraform refreshes aws_secretsmanager_secret_version during plan, which calls GetSecretValue, so a blanket deny makes every plan fail. Keep this to the platform's own secrets: anything outside these patterns stays denied. Note this grants no new access in practice -- the plan role can already read the same values out of Terraform state."
  type        = list(string)
  default     = ["arn:aws:secretsmanager:*:*:secret:merchant-platform/*"]

  validation {
    condition     = length(var.plan_readable_secret_arn_patterns) > 0
    error_message = "Provide at least one pattern. An empty list makes the deny apply to every secret, which breaks terraform plan on refresh."
  }

  validation {
    condition     = !contains(var.plan_readable_secret_arn_patterns, "*")
    error_message = "A bare \"*\" would exempt every secret in the account from the deny, which defeats the statement entirely."
  }
}

# ---------------------------------------------------------------------------
# Drift prevention
# ---------------------------------------------------------------------------

variable "create_console_mutation_guardrail" {
  description = "Create the IAM policy that denies mutating infrastructure API calls to principals other than the Terraform apply role. The same document is also exported as SCP-ready JSON, which is the stronger enforcement point."
  type        = bool
  default     = true
}

variable "guardrail_attach_role_names" {
  description = "Existing IAM role names to attach the guardrail policy to -- typically the human/SSO roles that have console access. Left empty by default because those roles are usually owned by an identity stack outside this repository; attaching to a role this stack does not manage would fail on a role that does not exist yet."
  type        = list(string)
  default     = []
}

variable "break_glass_principal_arns" {
  description = "Principals exempt from the console mutation guardrail, in addition to the Terraform apply role. Every entry here can bypass the control, so keep the list short, review it, and alarm on its use in CloudTrail. Supports ArnLike wildcards."
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Tags applied to every bootstrap resource via provider default_tags."
  type        = map(string)
}