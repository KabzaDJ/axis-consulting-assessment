# ---------------------------------------------------------------------------
# Identity
# ---------------------------------------------------------------------------

variable "project" {
  description = "Project name, used as the first segment of every resource name."
  type        = string
  default     = "merchant-platform"
}

variable "environment" {
  description = "Environment name. Part of every resource name, so it is visible in the console, in CloudWatch dimensions and on the bill."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,15}$", var.environment))
    error_message = "environment must be lowercase alphanumeric with hyphens, 2-16 characters."
  }
}

variable "is_production" {
  description = "Marks this environment as production. Used to enforce that reliability and safety settings are not accidentally relaxed here -- see the checks in this module."
  type        = bool
  default     = false
}

# ---------------------------------------------------------------------------
# Grouped configuration
#
# Grouped rather than flat because the environment tfvars is the artifact
# reviewers read most carefully, and `database = { multi_az = true, ... }` reads
# better there than forty individually prefixed variables. optional() supplies
# every default, so an environment only states what differs.
# ---------------------------------------------------------------------------

variable "network" {
  description = "VPC and egress configuration. See modules/network/README.md for the address plan and the cost implications of nat_gateway_mode and interface endpoints."
  type = object({
    vpc_cidr                   = string
    az_count                   = optional(number, 2)
    availability_zones         = optional(list(string), [])
    nat_gateway_mode           = optional(string, "per_az")
    enable_interface_endpoints = optional(bool, false)
    enable_flow_logs           = optional(bool, true)
    flow_log_retention_days    = optional(number, 90)
    flow_log_aggregation       = optional(number, 600)
    enable_db_network_acl      = optional(bool, true)
  })
}

variable "load_balancer" {
  description = "Load balancer and WAF configuration."
  type = object({
    certificate_arn              = string
    additional_certificate_arns  = optional(list(string), [])
    allowed_ingress_cidrs        = optional(list(string), ["0.0.0.0/0"])
    health_check_path            = optional(string, "/healthz")
    idle_timeout                 = optional(number, 60)
    deregistration_delay         = optional(number, 30)
    enable_deletion_protection   = optional(bool, true)
    desync_mitigation_mode       = optional(string, "strictest")
    access_logs_retention_days   = optional(number, 90)
    enable_waf                   = optional(bool, true)
    waf_rate_limit_per_5min      = optional(number, 2000)
    waf_managed_rules_count_only = optional(bool, false)
    use_legacy_elb_log_principal = optional(bool, false)
  })
}

variable "compute" {
  description = "Application compute configuration. container_image must be pinned to a tag or digest; :latest is rejected."
  type = object({
    container_image           = string
    container_name            = optional(string, "app")
    container_port            = optional(number, 8080)
    task_cpu                  = optional(number, 512)
    task_memory               = optional(number, 1024)
    cpu_architecture          = optional(string, "X86_64")
    desired_count             = optional(number, 2)
    min_capacity              = optional(number, 2)
    max_capacity              = optional(number, 10)
    cpu_target_utilisation    = optional(number, 65)
    requests_per_target       = optional(number, 1000)
    fargate_spot_weight       = optional(number, 0)
    fargate_weight            = optional(number, 1)
    fargate_base              = optional(number, 2)
    health_check_grace_period = optional(number, 60)
    wait_for_steady_state     = optional(bool, true)
    enable_container_insights = optional(bool, true)
    enable_execute_command    = optional(bool, false) # mutually exclusive with readonly_root_filesystem
    readonly_root_filesystem  = optional(bool, true)
    log_retention_days        = optional(number, 30)
    exec_log_retention_days   = optional(number, 365)
    ecr_repository_arns       = optional(list(string), [])
    environment_variables     = optional(map(string), {})
    task_role_policy_json     = optional(string)
    container_health_check    = optional(list(string))
    https_egress_cidrs        = optional(list(string), ["0.0.0.0/0"])
  })
}

variable "database" {
  description = "RDS PostgreSQL configuration. instance_memory_gb and max_connections must be updated alongside instance_class, because CloudWatch does not publish them and the alarm thresholds derive from them."
  type = object({
    instance_class                 = optional(string, "db.t4g.medium")
    engine_version                 = optional(string, "16")
    auto_minor_version_upgrade     = optional(bool, true)
    database_name                  = optional(string, "merchant")
    master_username                = optional(string, "dbadmin")
    application_username           = optional(string, "merchant_app")
    allocated_storage              = optional(number, 50)
    max_allocated_storage          = optional(number, 500)
    multi_az                       = optional(bool, true)
    backup_retention_period        = optional(number, 14)
    backup_window                  = optional(string, "02:00-03:00")
    maintenance_window             = optional(string, "sun:03:30-sun:04:30")
    deletion_protection            = optional(bool, true)
    skip_final_snapshot            = optional(bool, false)
    apply_immediately              = optional(bool, false)
    performance_insights_enabled   = optional(bool, true)
    performance_insights_retention = optional(number, 7)
    monitoring_interval            = optional(number, 60)
    log_min_duration_statement_ms  = optional(number, 1000)
    enable_blue_green_updates      = optional(bool, false)
    instance_memory_gb             = optional(number, 4)
    max_connections                = optional(number, 400)
    additional_parameters = optional(map(object({
      value        = string
      apply_method = optional(string, "immediate")
    })), {})
  })
  default = {}
}

variable "alerting" {
  description = "Alert routing. Email is the starting point; point critical_emails at a pager before go-live."
  type = object({
    critical_emails            = optional(list(string), [])
    warning_emails             = optional(list(string), [])
    enable_dashboard           = optional(bool, true)
    alb_5xx_error_rate_percent = optional(number, 2)
    alb_p95_latency_seconds    = optional(number, 2)
    ecs_cpu_high_percent       = optional(number, 85)
    ecs_memory_high_percent    = optional(number, 85)
    db_cpu_high_percent        = optional(number, 80)
    error_log_threshold        = optional(number, 25)
    # Assumes structured JSON logs. Must match the application's actual format:
    # a pattern that never matches looks like coverage but is not.
    error_log_pattern = optional(string, "{ $.level = \"ERROR\" || $.level = \"error\" || $.severity = \"ERROR\" }")
  })
  default = {}
}

# ---------------------------------------------------------------------------
# Governance
# ---------------------------------------------------------------------------

variable "iam_permissions_boundary_arn" {
  description = "Permissions boundary attached to every role this stack creates. Output as workload_permissions_boundary_arn by the bootstrap stack. Required whenever the CI apply role enforces a boundary on iam:CreateRole."
  type        = string
  default     = null
}

variable "kms_deletion_window_days" {
  description = "Waiting period before a scheduled KMS key deletion completes. The maximum of 30 is the default: deleting a key makes every ciphertext under it permanently unreadable, so the window is the only chance to notice."
  type        = number
  default     = 30

  validation {
    condition     = var.kms_deletion_window_days >= 7 && var.kms_deletion_window_days <= 30
    error_message = "kms_deletion_window_days must be between 7 and 30."
  }
}

variable "tags" {
  description = "Common tags. The environment also sets these as provider default_tags; they are passed here so the contract can be validated and so module resources carry them even if default_tags is ever removed."
  type        = map(string)

  # A tagging strategy that is not enforced is a tagging convention, and
  # conventions decay. These five are the ones that answer "who owns this",
  # "what is it part of" and "who pays for it" -- the questions asked during an
  # incident and during a cost review.
  validation {
    condition = length(setsubtract(
      ["Project", "Environment", "Owner", "CostCentre", "ManagedBy"],
      keys(var.tags),
    )) == 0
    error_message = "tags must include Project, Environment, Owner, CostCentre and ManagedBy. See the tagging section of the root README."
  }
}