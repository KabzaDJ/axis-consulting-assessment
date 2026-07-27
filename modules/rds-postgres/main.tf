# ---------------------------------------------------------------------------
# RDS for PostgreSQL
#
# Placed in the private database subnets, which have no route to a NAT or
# internet gateway. publicly_accessible is false. Reachable only from the
# application security group on the database port.
# ---------------------------------------------------------------------------

locals {
  tags = merge(var.tags, {
    Component          = "database"
    DataClassification = "confidential"
  })

  major_version    = split(".", var.engine_version)[0]
  parameter_family = "postgres${local.major_version}"

  # Static parameters need a reboot; setting them "immediate" makes RDS reject
  # the modification outright.
  base_parameters = merge(
    {
      # Reject any connection that is not using TLS. Without this, a
      # misconfigured client silently sends credentials and card-adjacent data
      # in plaintext across the VPC.
      "rds.force_ssl" = { value = "1", apply_method = "immediate" }

      # pg_stat_statements is what makes Performance Insights able to name the
      # query behind a latency spike.
      "shared_preload_libraries" = { value = "pg_stat_statements", apply_method = "pending-reboot" }

      "log_min_duration_statement" = { value = tostring(var.log_min_duration_statement_ms), apply_method = "immediate" }

      # Connection churn and lock waits are the two things you cannot
      # reconstruct after the fact without these.
      "log_connections"    = { value = "1", apply_method = "immediate" }
      "log_disconnections" = { value = "1", apply_method = "immediate" }
      "log_lock_waits"     = { value = "1", apply_method = "immediate" }

      # Logs the statement that caused a temp file spill, which is the usual
      # signal that work_mem is too low for a real query.
      "log_temp_files" = { value = "0", apply_method = "immediate" }

      # DDL only. "all" would write every statement, including parameter values,
      # into the log group -- which for a merchant platform means card-adjacent
      # data in CloudWatch.
      "log_statement" = { value = "ddl", apply_method = "immediate" }
    },
    var.enable_blue_green_updates ? {
      "rds.logical_replication" = { value = "1", apply_method = "pending-reboot" }
    } : {},
    var.additional_parameters,
  )
}

# Snapshot identifiers must be unique within the account and region, and a
# deleted snapshot's name is not immediately reusable. A fixed name means the
# second destroy-and-recreate of an environment fails at the worst possible
# moment -- during a teardown, when the snapshot is the only copy of the data.
resource "random_id" "final_snapshot" {
  byte_length = 4
}

resource "aws_db_subnet_group" "this" {
  name        = "${var.name_prefix}-db"
  description = "Private database subnets for ${var.name_prefix}"
  subnet_ids  = var.db_subnet_ids

  tags = merge(local.tags, { Name = "${var.name_prefix}-db-subnet-group" })
}

resource "aws_db_parameter_group" "this" {
  name        = "${var.name_prefix}-${local.parameter_family}"
  family      = local.parameter_family
  description = "PostgreSQL parameters for ${var.name_prefix}"

  dynamic "parameter" {
    for_each = local.base_parameters

    content {
      name         = parameter.key
      value        = parameter.value.value
      apply_method = parameter.value.apply_method
    }
  }

  tags = merge(local.tags, { Name = "${var.name_prefix}-db-parameters" })

  # A parameter group in use by an instance cannot be deleted, so any change
  # forcing replacement must create the replacement first.
  lifecycle {
    create_before_destroy = true
  }
}

# ---------------------------------------------------------------------------
# Security group
#
# One ingress rule, from one security group, on one port. No CIDR-based rules:
# referencing the application security group means the rule cannot accidentally
# match something else that lands in the same subnet range.
#
# No egress rules at all. A PostgreSQL instance only ever responds on
# established connections, and RDS features such as Enhanced Monitoring,
# Performance Insights and log exports are driven by the AWS control plane
# rather than through the subnet's routes.
# ---------------------------------------------------------------------------

resource "aws_security_group" "db" {
  name        = "${var.name_prefix}-db"
  description = "PostgreSQL access for ${var.name_prefix}, from the application tier only"
  vpc_id      = var.vpc_id

  tags = merge(local.tags, { Name = "${var.name_prefix}-sg-db" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "db_from_app" {
  security_group_id            = aws_security_group.db.id
  description                  = "PostgreSQL from the application tasks"
  ip_protocol                  = "tcp"
  from_port                    = var.db_port
  to_port                      = var.db_port
  referenced_security_group_id = var.app_security_group_id

  tags = merge(local.tags, { Name = "${var.name_prefix}-db-ingress-app" })
}

# The matching egress rule on the application security group. This module owns
# the destination, so it writes both sides -- which keeps the module dependency
# graph acyclic.
resource "aws_vpc_security_group_egress_rule" "app_to_db" {
  security_group_id            = var.app_security_group_id
  description                  = "PostgreSQL to the database"
  ip_protocol                  = "tcp"
  from_port                    = var.db_port
  to_port                      = var.db_port
  referenced_security_group_id = aws_security_group.db.id

  tags = merge(local.tags, { Name = "${var.name_prefix}-app-egress-db" })
}

# ---------------------------------------------------------------------------
# Enhanced Monitoring role
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "monitoring_assume" {
  count = var.monitoring_interval > 0 ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["monitoring.rds.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "monitoring" {
  count = var.monitoring_interval > 0 ? 1 : 0

  name                 = "${var.name_prefix}-rds-monitoring"
  description          = "Lets RDS Enhanced Monitoring publish OS-level metrics"
  assume_role_policy   = one(data.aws_iam_policy_document.monitoring_assume[*].json)
  permissions_boundary = var.iam_permissions_boundary_arn

  tags = merge(local.tags, { Name = "${var.name_prefix}-rds-monitoring" })
}

# AWS's managed policy is used here deliberately: it is scoped to the
# RDSOSMetrics log group that only RDS writes to, and AWS updates it when the
# metric set changes. Hand-rolling it would mean tracking those changes.
resource "aws_iam_role_policy_attachment" "monitoring" {
  count = var.monitoring_interval > 0 ? 1 : 0

  role       = aws_iam_role.monitoring[0].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

data "aws_partition" "current" {}

# ---------------------------------------------------------------------------
# Instance
# ---------------------------------------------------------------------------

resource "aws_db_instance" "this" {
  identifier = "${var.name_prefix}-postgres"

  engine         = "postgres"
  engine_version = var.engine_version
  instance_class = var.instance_class

  db_name  = var.database_name
  port     = var.db_port
  username = var.master_username

  # The master password is generated and stored by RDS in a Secrets Manager
  # secret that AWS rotates on its own schedule. Terraform never sees the value,
  # so it cannot leak into state, into a plan output, or into a CI log. This is
  # why there is no `password` argument and no random_password for the master
  # user.
  manage_master_user_password   = true
  master_user_secret_kms_key_id = var.kms_key_arn

  allocated_storage     = var.allocated_storage
  max_allocated_storage = var.max_allocated_storage == var.allocated_storage ? null : var.max_allocated_storage
  storage_type          = var.storage_type
  iops                  = var.storage_iops
  storage_throughput    = var.storage_throughput

  storage_encrypted = true
  kms_key_id        = var.kms_key_arn

  db_subnet_group_name   = aws_db_subnet_group.this.name
  parameter_group_name   = aws_db_parameter_group.this.name
  vpc_security_group_ids = [aws_security_group.db.id]

  # Not negotiable. With this false and the database subnets having no internet
  # route, there are two independent reasons the database cannot be reached from
  # outside the VPC.
  publicly_accessible = false

  multi_az                = var.multi_az
  backup_retention_period = var.backup_retention_period
  backup_window           = var.backup_window
  maintenance_window      = var.maintenance_window
  copy_tags_to_snapshot   = true

  # Restoring a snapshot into a new instance is the standard recovery path, and
  # an unencrypted snapshot of an encrypted volume would be a hole in it.
  deletion_protection       = var.deletion_protection
  skip_final_snapshot       = var.skip_final_snapshot
  final_snapshot_identifier = var.skip_final_snapshot ? null : "${var.name_prefix}-postgres-final-${random_id.final_snapshot.hex}"

  auto_minor_version_upgrade  = var.auto_minor_version_upgrade
  allow_major_version_upgrade = var.allow_major_version_upgrade
  apply_immediately           = var.apply_immediately

  performance_insights_enabled          = var.performance_insights_enabled
  performance_insights_kms_key_id       = var.performance_insights_enabled ? var.kms_key_arn : null
  performance_insights_retention_period = var.performance_insights_enabled ? var.performance_insights_retention_period : null

  monitoring_interval = var.monitoring_interval
  monitoring_role_arn = var.monitoring_interval > 0 ? aws_iam_role.monitoring[0].arn : null

  enabled_cloudwatch_logs_exports = var.enabled_cloudwatch_logs_exports

  iam_database_authentication_enabled = var.iam_database_authentication_enabled

  dynamic "blue_green_update" {
    for_each = var.enable_blue_green_updates ? [1] : []

    content {
      enabled = true
    }
  }

  tags = merge(local.tags, { Name = "${var.name_prefix}-postgres" })
}

# Note on engine_version drift: `engine_version` is deliberately NOT in an
# ignore_changes block. Ignoring it would silently swallow intentional upgrades,
# which is worse than the drift it prevents. Instead, only two combinations are
# coherent, and the variable validation enforces the choice being explicit:
#
#   engine_version = "16"   + auto_minor_version_upgrade = true
#     AWS tracks the latest minor in the major line. The provider matches on the
#     major prefix, so a patch applied in the maintenance window shows no drift.
#     This is the default and the right choice for most teams.
#
#   engine_version = "16.4" + auto_minor_version_upgrade = false
#     Every patch is a reviewed commit. More control, and someone has to
#     actually do the reviewing -- an unpatched engine is the failure mode.
#
# Pinning a full version while leaving auto-upgrade on produces perpetual drift:
# AWS moves the instance forward, the next plan tries to move it back.