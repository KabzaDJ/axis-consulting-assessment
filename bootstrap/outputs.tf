output "state_bucket_name" {
  description = "Name of the S3 bucket holding Terraform state. Feed this into each environment's backend.tf."
  value       = aws_s3_bucket.state.id
}

output "state_bucket_arn" {
  description = "ARN of the Terraform state bucket."
  value       = aws_s3_bucket.state.arn
}

output "state_kms_key_arn" {
  description = "ARN of the KMS key encrypting Terraform state. Feed this into each environment's backend.tf as kms_key_id."
  value       = aws_kms_key.state.arn
}

output "state_kms_key_alias" {
  description = "Alias of the state KMS key."
  value       = aws_kms_alias.state.name
}

output "workload_permissions_boundary_arn" {
  description = "Permissions boundary that must be attached to every Terraform-created workload role. Pass as iam_permissions_boundary_arn in each environment."
  value       = aws_iam_policy.workload_boundary.arn
}

output "ci_plan_role_arn" {
  description = "Role ARN for GitHub Actions plan jobs. Null when GitHub OIDC is disabled."
  value       = local.github_enabled ? aws_iam_role.plan[0].arn : null
}

output "ci_apply_role_arn" {
  description = "Role ARN for GitHub Actions apply jobs. Null when GitHub OIDC is disabled."
  value       = local.github_enabled ? aws_iam_role.apply[0].arn : null
}

output "console_mutation_guardrail_policy_arn" {
  description = "IAM policy denying infrastructure mutation outside Terraform. Attach to human/SSO roles with console access."
  value       = var.create_console_mutation_guardrail ? aws_iam_policy.deny_console_mutations[0].arn : null
}

output "console_mutation_scp_json" {
  description = "The same guardrail rendered for use as an AWS Organizations Service Control Policy, which is the stronger enforcement point: an SCP binds every principal in the account including root, and cannot be detached from inside the account. Write to a file and attach to the workload OU: terraform output -raw console_mutation_scp_json > scp.json"
  value       = data.aws_iam_policy_document.deny_console_mutations.json
}

output "backend_config_snippet" {
  description = "Ready-to-paste backend block for a new environment. Substitute the environment name for <env>."
  value       = <<-EOT
    terraform {
      backend "s3" {
        bucket       = "${aws_s3_bucket.state.id}"
        key          = "env/<env>/terraform.tfstate"
        region       = "${var.aws_region}"
        encrypt      = true
        kms_key_id   = "${aws_kms_key.state.arn}"
        use_lockfile = true
      }
    }
  EOT
}