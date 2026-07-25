variable "aws_region" {
  description = "Region this environment is deployed to."
  type        = string
}

variable "aws_account_id" {
  description = "Account ID this environment must be applied to. Enforced by the provider's allowed_account_ids."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.aws_account_id))
    error_message = "aws_account_id must be a 12-digit AWS account ID."
  }
}

variable "owner" {
  description = "Team accountable for this environment. Ends up on every resource, and is the first thing anyone looks for during an incident."
  type        = string
}

variable "cost_centre" {
  description = "Cost centre for chargeback. Activate it as a cost allocation tag in Billing, otherwise it is a label rather than a report dimension."
  type        = string
}

variable "repository" {
  description = "Repository that owns this infrastructure, as \"owner/repo\". Tagged onto resources so anyone who finds one in the console can find the code that created it."
  type        = string
}

variable "iam_permissions_boundary_arn" {
  description = "Permissions boundary applied to every role created here. From the bootstrap stack's workload_permissions_boundary_arn output."
  type        = string
  default     = null
}

# ---------------------------------------------------------------------------
# Forwarded to the platform module. Documented in modules/platform/variables.tf.
# ---------------------------------------------------------------------------

variable "network" {
  description = "VPC and egress configuration. See modules/platform/variables.tf."
  type        = any
}

variable "load_balancer" {
  description = "Load balancer and WAF configuration. See modules/platform/variables.tf."
  type        = any
}

variable "compute" {
  description = "Application compute configuration. See modules/platform/variables.tf."
  type        = any
}

variable "database" {
  description = "Database configuration. See modules/platform/variables.tf."
  type        = any
  default     = {}
}

variable "alerting" {
  description = "Alert routing and thresholds. See modules/platform/variables.tf."
  type        = any
  default     = {}
}