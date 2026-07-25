variable "name_prefix" {
  description = "Prefix for resource names, e.g. \"merchant-platform-prod\"."
  type        = string
}

variable "vpc_id" {
  description = "VPC the database lives in."
  type        = string
}

variable "db_subnet_ids" {
  description = "Private database subnet IDs. These must have no route to an internet or NAT gateway."
  type        = list(string)

  validation {
    condition     = length(var.db_subnet_ids) >= 2
    error_message = "RDS requires subnets in at least two availability zones, even for a single-AZ instance."
  }
}

variable "app_security_group_id" {
  description = "Security group of the application tasks. This is the only source permitted to connect. This module writes both sides of the rule pair, because it owns the destination security group."
  type        = string
}

# ---------------------------------------------------------------------------
# Engine
# ---------------------------------------------------------------------------

variable "engine_version" {
  description = "PostgreSQL version. Use a major-only value such as \"16\" together with auto_minor_version_upgrade = true, or a full version such as \"16.4\" together with auto_minor_version_upgrade = false. Pinning a full version while auto-upgrade is on produces perpetual drift: AWS moves the instance forward and the next plan tries to move it back."
  type        = string
  default     = "16"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]+)?$", var.engine_version))
    error_message = "engine_version must be a PostgreSQL version such as \"16\" or \"16.4\"."
  }
}

variable "instance_class" {
  description = "RDS instance class. t-family instances are burstable and can run out of CPU credits under sustained load, which presents as sudden unexplained latency -- acceptable in non-production, risky for a production write path."
  type        = string
  default     = "db.t4g.medium"
}

variable "database_name" {
  description = "Name of the initial database created on the instance."
  type        = string
  default     = "merchant"

  validation {
    condition     = can(regex("^[a-zA-Z][a-zA-Z0-9_]{0,62}$", var.database_name))
    error_message = "database_name must start with a letter and contain only letters, digits and underscores."
  }
}

variable "db_port" {
  description = "Port PostgreSQL listens on. Moving off 5432 is obscurity rather than security, but it does cut noise from untargeted scanning."
  type        = number
  default     = 5432
}

variable "master_username" {
  description = "Master username. Used for migrations and administration only; the application connects as a separate least-privilege role."
  type        = string
  default     = "dbadmin"

  validation {
    condition     = !contains(["postgres", "admin", "root", "rdsadmin"], lower(var.master_username))
    error_message = "Avoid default-sounding master usernames; they are the first thing credential-stuffing tools try."
  }
}

variable "application_username" {
  description = "Least-privilege role the application connects as. Terraform creates the secret; the role itself is created by a migration (see modules/rds-postgres/README.md)."
  type        = string
  default     = "merchant_app"
}

# ---------------------------------------------------------------------------
# Storage
# ---------------------------------------------------------------------------

variable "allocated_storage" {
  description = "Initial storage in GiB."
  type        = number
  default     = 50
}

variable "max_allocated_storage" {
  description = "Ceiling for storage autoscaling in GiB. Set above allocated_storage to let RDS grow the volume automatically -- running out of disk is one of the few ways to hard-stop a database. Set equal to allocated_storage to disable."
  type        = number
  default     = 500
}

variable "storage_type" {
  description = "Storage type. gp3 gives a better baseline IOPS/throughput floor than gp2 at similar cost."
  type        = string
  default     = "gp3"
}

variable "storage_iops" {
  description = "Provisioned IOPS. Leave null below 400 GiB: gp3 volumes under that size use fixed baseline performance and RDS rejects an explicit value."
  type        = number
  default     = null
}

variable "storage_throughput" {
  description = "Provisioned throughput in MiB/s. Same 400 GiB constraint as storage_iops."
  type        = number
  default     = null
}

# ---------------------------------------------------------------------------
# Availability and recovery
# ---------------------------------------------------------------------------

variable "multi_az" {
  description = "Deploy a synchronous standby in a second AZ with automatic failover. This is the single most important reliability setting here; without it, an AZ failure is a full outage plus a restore."
  type        = bool
  default     = true
}

variable "backup_retention_period" {
  description = "Days of automated backups, which is also the point-in-time-recovery window. Zero disables backups entirely and must never be used in production."
  type        = number
  default     = 14

  validation {
    condition     = var.backup_retention_period >= 1
    error_message = "backup_retention_period must be at least 1. Zero disables automated backups and point-in-time recovery."
  }
}

variable "backup_window" {
  description = "Daily backup window in UTC, as hh:mm-hh:mm. Should sit in the platform's lowest-traffic period."
  type        = string
  default     = "02:00-03:00"
}

variable "maintenance_window" {
  description = "Weekly maintenance window in UTC, as ddd:hh:mm-ddd:hh:mm. Must not overlap backup_window."
  type        = string
  default     = "sun:03:30-sun:04:30"
}

variable "deletion_protection" {
  description = "Block deletion via the API, including by Terraform. On in production. Removing it is a separate, reviewable commit -- which is the point."
  type        = bool
  default     = true
}

variable "skip_final_snapshot" {
  description = "Skip the final snapshot on destroy. True only in throwaway environments; in production this is the difference between a mistake and a data loss incident."
  type        = bool
  default     = false
}

variable "apply_immediately" {
  description = "Apply modifications at once rather than in the next maintenance window. False in production, so a parameter change cannot trigger an unplanned reboot mid-day."
  type        = bool
  default     = false
}

variable "auto_minor_version_upgrade" {
  description = "Let AWS apply minor engine patches during the maintenance window. On: unpatched database engines are a worse risk than a brief scheduled failover."
  type        = bool
  default     = true

  # Cross-variable validation, available since Terraform 1.9. Catches the
  # combination that produces perpetual drift at plan time rather than after
  # the first maintenance window.
  validation {
    condition     = var.auto_minor_version_upgrade ? !strcontains(var.engine_version, ".") : true
    error_message = "auto_minor_version_upgrade = true requires a major-only engine_version such as \"16\". A pinned minor version will drift every time AWS applies a patch."
  }
}

variable "allow_major_version_upgrade" {
  description = "Permit major version upgrades. Off: major upgrades change query planner behaviour and need a tested, deliberate migration."
  type        = bool
  default     = false
}

variable "enable_blue_green_updates" {
  description = "Use RDS Blue/Green Deployments for engine changes, which stage the change on a synchronised replica and cut over in about a minute. Requires rds.logical_replication = 1, which this module then sets -- that parameter needs a reboot to take effect and increases WAL volume, so it is off by default and should be enabled deliberately ahead of an upgrade."
  type        = bool
  default     = false
}

# ---------------------------------------------------------------------------
# Observability
# ---------------------------------------------------------------------------

variable "performance_insights_enabled" {
  description = "Enable Performance Insights. This is what turns \"the database is slow\" into a named query, and 7 days of retention is free."
  type        = bool
  default     = true
}

variable "performance_insights_retention_period" {
  description = "Performance Insights retention in days. 7 is free; 465 or 731 are billed and useful for correlating against month-end load patterns."
  type        = number
  default     = 7
}

variable "monitoring_interval" {
  description = "Enhanced Monitoring granularity in seconds (0 disables). Enhanced Monitoring reads the host OS directly, so it sees CPU steal and disk saturation that CloudWatch's hypervisor-level metrics miss."
  type        = number
  default     = 60

  validation {
    condition     = contains([0, 1, 5, 10, 15, 30, 60], var.monitoring_interval)
    error_message = "monitoring_interval must be one of 0, 1, 5, 10, 15, 30, 60."
  }
}

variable "enabled_cloudwatch_logs_exports" {
  description = "Engine log types to publish to CloudWatch Logs."
  type        = list(string)
  default     = ["postgresql", "upgrade"]
}

variable "log_min_duration_statement_ms" {
  description = "Log statements slower than this many milliseconds. Set to -1 to disable. Too low floods the log group and slows the database; 1000 catches the queries that actually matter."
  type        = number
  default     = 1000
}

variable "additional_parameters" {
  description = "Extra PostgreSQL parameters, as name => { value, apply_method }. apply_method must be \"pending-reboot\" for static parameters."
  type = map(object({
    value        = string
    apply_method = optional(string, "immediate")
  }))
  default = {}
}

# ---------------------------------------------------------------------------
# Encryption and secrets
# ---------------------------------------------------------------------------

variable "kms_key_arn" {
  description = "Customer-managed KMS key for storage, Performance Insights and the credential secrets. A CMK rather than the AWS-managed key so the key policy, rotation and deletion are under our control and cross-account snapshot sharing is possible."
  type        = string
}

variable "iam_database_authentication_enabled" {
  description = "Allow IAM authentication to the database. This is the path to no stored database password at all for the application -- see docs/improvements.md."
  type        = bool
  default     = true
}

variable "iam_permissions_boundary_arn" {
  description = "Permissions boundary attached to the Enhanced Monitoring role. Required when the CI apply role enforces a boundary on role creation."
  type        = string
  default     = null
}

variable "tags" {
  description = "Additional tags merged onto every resource in this module, on top of provider default_tags."
  type        = map(string)
  default     = {}
}