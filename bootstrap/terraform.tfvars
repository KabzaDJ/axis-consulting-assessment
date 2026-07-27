# ---------------------------------------------------------------------------
# Bootstrap
#
# Committed on purpose, for the same reason the environment tfvars are: none of
# it is secret, and having it in git means the state backend and the CI identity
# are reviewable and diffable like everything else. The break-glass and admin
# principal lists in particular are security-relevant, and are covered by
# CODEOWNERS -- adding an ARN here should be a reviewed change, which is only
# possible if the file is in the repository.
#
# Values marked REPLACE are account-specific. The provider's allowed_account_ids
# guard rail means applying this unedited fails immediately rather than creating
# anything in the wrong account.
# ---------------------------------------------------------------------------

aws_region     = "eu-west-1"
aws_account_id = "111111111111" # REPLACE: the account bootstrap runs against

# Must be globally unique. Including the account ID is the simplest way to
# guarantee that without inventing a naming scheme.
state_bucket_name = "merchant-platform-tfstate-111111111111" # REPLACE

state_noncurrent_version_retention_days = 90

# Roles (not users) allowed to administer the state KMS key.
trusted_admin_principal_arns = [
  # "arn:aws:iam::111111111111:role/PlatformAdmin",
]

# ---- GitHub Actions OIDC ----
enable_github_oidc          = true
create_github_oidc_provider = true
github_repository           = "KabzaDJ/axis-consulting-assessment" # REPLACE
# Every GitHub Environment the apply role may be assumed from. The apply role's
# trust policy pins on these, so an environment missing here cannot deploy --
# which is the failure mode when a new environment is added to the workflow but
# not to bootstrap. "prod-approval" is the first of the two production gates and
# performs no AWS calls, so it is deliberately absent.
github_apply_environments = ["staging", "preprod", "prod"]
ci_managed_regions        = ["eu-west-1"]

# IAM resources the apply role may manage. Must cover every environment's
# name_prefix ("<project>-<environment>-"). Keeping this tight is what stops
# iam:PassRole / iam:UpdateAssumeRolePolicy from being an escalation path.
workload_iam_name_patterns = ["merchant-platform-*"]

# ---- Drift prevention ----
# The IAM policy is created by default; attaching it is opt-in because the
# human/SSO roles are usually owned by an identity stack outside this repo.
# The stronger control is the SCP form -- see the console_mutation_scp_json
# output and docs/pipeline.md.
create_console_mutation_guardrail = true
guardrail_attach_role_names = [
  # "PlatformEngineer",
  # "ReadOnlyProduction",
]

# Principals allowed to bypass the guardrail. Keep short; alarm on use.
break_glass_principal_arns = [
  # "arn:aws:iam::111111111111:role/BreakGlassAdmin",
]

tags = {
  Project     = "merchant-platform"
  Environment = "shared"
  Component   = "terraform-backend"
  Owner       = "platform-engineering"
  CostCentre  = "ENG-001"
  ManagedBy   = "terraform"
  Repository  = "KabzaDJ/axis-consulting-assessment"
}