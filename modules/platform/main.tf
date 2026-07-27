# ---------------------------------------------------------------------------
# Platform composition
#
# This module exists so that each environment directory stays thin: a backend
# block, a provider block, tfvars, and one module call. The alternative is
# duplicating five module calls and their wiring in every environment, which
# guarantees the environments drift apart in ways nobody notices until an
# incident.
#
# The wiring itself is the interesting part, and it is all here:
#
#   network -> alb            public subnets
#   network -> ecs-service    private app subnets, VPC CIDR for DNS egress
#   network -> rds            private db subnets
#   alb     -> ecs-service    security group, target group, ARN suffixes
#   ecs     -> rds            app security group (rds writes both rule sides)
#   rds     -> ecs            secret ARNs, endpoint (as task configuration)
#   all     -> observability  dimensions for alarms
#
# There is one deliberate cycle in the *data*, broken by direction: ECS needs
# the database endpoint and secret ARNs, and RDS needs the ECS security group.
# Terraform resolves this because they are different resources -- the security
# group is created by the ecs-service module before the RDS instance exists.
# ---------------------------------------------------------------------------

locals {
  name_prefix = "${var.project}-${var.environment}"
}

# ---------------------------------------------------------------------------
# Production guard rails
#
# Settings that are fine to relax in staging and are not fine to relax in
# production. Encoded as preconditions rather than left to review, because
# "someone will catch it in the PR" is not a control.
# ---------------------------------------------------------------------------

resource "terraform_data" "production_guard_rails" {
  count = var.is_production ? 1 : 0

  input = local.name_prefix

  lifecycle {
    precondition {
      condition     = var.database.multi_az
      error_message = "Production requires database.multi_az = true. Without a standby, an AZ failure is a full outage followed by a restore from backup."
    }

    precondition {
      condition     = var.database.deletion_protection
      error_message = "Production requires database.deletion_protection = true."
    }

    precondition {
      condition     = !var.database.skip_final_snapshot
      error_message = "Production requires database.skip_final_snapshot = false. Skipping it turns an accidental destroy into permanent data loss."
    }

    precondition {
      condition     = var.database.backup_retention_period >= 7
      error_message = "Production requires at least 7 days of backup retention; this is also the point-in-time-recovery window."
    }

    precondition {
      condition     = var.load_balancer.enable_deletion_protection
      error_message = "Production requires load_balancer.enable_deletion_protection = true."
    }

    precondition {
      condition     = var.network.nat_gateway_mode == "per_az"
      error_message = "Production requires network.nat_gateway_mode = \"per_az\". A single NAT gateway makes all outbound traffic depend on one availability zone."
    }

    precondition {
      condition     = var.compute.min_capacity >= 2
      error_message = "Production requires compute.min_capacity >= 2 so that losing one task or one AZ is not an outage."
    }

    precondition {
      condition     = var.network.enable_flow_logs
      error_message = "Production requires network.enable_flow_logs = true. Flow logs are the only record of what connected to what."
    }

    precondition {
      condition     = length(var.alerting.critical_emails) > 0
      error_message = "Production requires at least one critical alert destination. Alarms with no subscriber are decoration."
    }

    precondition {
      condition     = !var.database.apply_immediately
      error_message = "Production requires database.apply_immediately = false, so a parameter change cannot trigger an unplanned mid-day reboot."
    }
  }
}

# ---------------------------------------------------------------------------
# Network
# ---------------------------------------------------------------------------

module "network" {
  source = "../network"

  name_prefix                       = local.name_prefix
  vpc_cidr                          = var.network.vpc_cidr
  az_count                          = var.network.az_count
  availability_zones                = var.network.availability_zones
  nat_gateway_mode                  = var.network.nat_gateway_mode
  enable_interface_endpoints        = var.network.enable_interface_endpoints
  enable_flow_logs                  = var.network.enable_flow_logs
  flow_log_retention_days           = var.network.flow_log_retention_days
  flow_log_max_aggregation_interval = var.network.flow_log_aggregation
  enable_db_network_acl             = var.network.enable_db_network_acl
  db_port                           = 5432

  kms_key_arn                  = aws_kms_key.logs.arn
  iam_permissions_boundary_arn = var.iam_permissions_boundary_arn

  tags = var.tags
}

# ---------------------------------------------------------------------------
# Load balancer
# ---------------------------------------------------------------------------

module "alb" {
  source = "../alb"

  name_prefix       = local.name_prefix
  vpc_id            = module.network.vpc_id
  public_subnet_ids = module.network.public_subnet_ids

  certificate_arn             = var.load_balancer.certificate_arn
  additional_certificate_arns = var.load_balancer.additional_certificate_arns
  allowed_ingress_cidrs       = var.load_balancer.allowed_ingress_cidrs
  target_port                 = var.compute.container_port
  idle_timeout                = var.load_balancer.idle_timeout
  deregistration_delay        = var.load_balancer.deregistration_delay
  enable_deletion_protection  = var.load_balancer.enable_deletion_protection
  desync_mitigation_mode      = var.load_balancer.desync_mitigation_mode
  access_logs_retention_days  = var.load_balancer.access_logs_retention_days

  health_check = {
    path = var.load_balancer.health_check_path
  }

  enable_waf                            = var.load_balancer.enable_waf
  waf_rate_limit_per_5min               = var.load_balancer.waf_rate_limit_per_5min
  waf_managed_rules_count_only          = var.load_balancer.waf_managed_rules_count_only
  use_legacy_elb_log_delivery_principal = var.load_balancer.use_legacy_elb_log_principal
  kms_key_arn                           = aws_kms_key.logs.arn

  tags = var.tags
}

# ---------------------------------------------------------------------------
# Compute
# ---------------------------------------------------------------------------

module "compute" {
  source = "../ecs-service"

  name_prefix = local.name_prefix
  vpc_id      = module.network.vpc_id
  vpc_cidr    = module.network.vpc_cidr_block
  subnet_ids  = module.network.app_subnet_ids

  alb_security_group_id   = module.alb.security_group_id
  alb_arn_suffix          = module.alb.alb_arn_suffix
  target_group_arn        = module.alb.target_group_arn
  target_group_arn_suffix = module.alb.target_group_arn_suffix

  container_name                 = var.compute.container_name
  container_image                = var.compute.container_image
  container_port                 = var.compute.container_port
  task_cpu                       = var.compute.task_cpu
  task_memory                    = var.compute.task_memory
  cpu_architecture               = var.compute.cpu_architecture
  readonly_root_filesystem       = var.compute.readonly_root_filesystem
  container_health_check_command = var.compute.container_health_check

  desired_count              = var.compute.desired_count
  min_capacity               = var.compute.min_capacity
  max_capacity               = var.compute.max_capacity
  cpu_target_utilisation     = var.compute.cpu_target_utilisation
  requests_per_target_target = var.compute.requests_per_target
  fargate_spot_weight        = var.compute.fargate_spot_weight
  fargate_weight             = var.compute.fargate_weight
  fargate_base               = var.compute.fargate_base
  health_check_grace_period  = var.compute.health_check_grace_period
  wait_for_steady_state      = var.compute.wait_for_steady_state

  https_egress_cidrs = var.compute.https_egress_cidrs

  # Non-secret configuration. The database host and name are not secrets -- the
  # endpoint only resolves inside the VPC and reaching it still requires
  # credentials and a security group allowance.
  environment_variables = merge(
    {
      ENVIRONMENT = var.environment
      DB_HOST     = module.database.endpoint_address
      DB_PORT     = tostring(module.database.endpoint_port)
      DB_NAME     = module.database.database_name
      DB_SSLMODE  = "require" # rds.force_ssl rejects anything else
    },
    var.compute.environment_variables,
  )

  # Resolved by the ECS agent at task start. The values never enter the task
  # definition or Terraform state.
  secret_references = {
    DB_USER     = module.database.application_secret_username_reference
    DB_PASSWORD = module.database.application_secret_password_reference
  }

  enable_container_insights = var.compute.enable_container_insights
  enable_execute_command    = var.compute.enable_execute_command
  log_retention_days        = var.compute.log_retention_days
  exec_log_retention_days   = var.compute.exec_log_retention_days
  ecr_repository_arns       = var.compute.ecr_repository_arns

  kms_key_arn                      = aws_kms_key.logs.arn
  secrets_kms_key_arn              = aws_kms_key.data.arn
  additional_task_role_policy_json = var.compute.task_role_policy_json
  iam_permissions_boundary_arn     = var.iam_permissions_boundary_arn

  tags = var.tags
}

# ---------------------------------------------------------------------------
# Database
# ---------------------------------------------------------------------------

module "database" {
  source = "../rds-postgres"

  name_prefix   = local.name_prefix
  vpc_id        = module.network.vpc_id
  db_subnet_ids = module.network.db_subnet_ids

  # The rds-postgres module writes both sides of the application-to-database
  # rule pair, because it owns the destination security group.
  app_security_group_id = module.compute.security_group_id

  engine_version             = var.database.engine_version
  auto_minor_version_upgrade = var.database.auto_minor_version_upgrade
  instance_class             = var.database.instance_class
  database_name              = var.database.database_name
  master_username            = var.database.master_username
  application_username       = var.database.application_username

  allocated_storage     = var.database.allocated_storage
  max_allocated_storage = var.database.max_allocated_storage

  multi_az                = var.database.multi_az
  backup_retention_period = var.database.backup_retention_period
  backup_window           = var.database.backup_window
  maintenance_window      = var.database.maintenance_window
  deletion_protection     = var.database.deletion_protection
  skip_final_snapshot     = var.database.skip_final_snapshot
  apply_immediately       = var.database.apply_immediately

  performance_insights_enabled          = var.database.performance_insights_enabled
  performance_insights_retention_period = var.database.performance_insights_retention
  monitoring_interval                   = var.database.monitoring_interval
  log_min_duration_statement_ms         = var.database.log_min_duration_statement_ms
  additional_parameters                 = var.database.additional_parameters
  enable_blue_green_updates             = var.database.enable_blue_green_updates

  kms_key_arn                  = aws_kms_key.data.arn
  iam_permissions_boundary_arn = var.iam_permissions_boundary_arn

  tags = var.tags
}

# ---------------------------------------------------------------------------
# Observability
# ---------------------------------------------------------------------------

module "observability" {
  source = "../observability"

  name_prefix = local.name_prefix
  kms_key_arn = aws_kms_key.logs.arn

  critical_alert_emails = var.alerting.critical_emails
  warning_alert_emails  = var.alerting.warning_emails

  alb_arn_suffix          = module.alb.alb_arn_suffix
  target_group_arn_suffix = module.alb.target_group_arn_suffix

  ecs_cluster_name           = module.compute.cluster_name
  ecs_service_name           = module.compute.service_name
  ecs_min_running_tasks      = var.compute.min_capacity
  ecs_max_running_tasks      = var.compute.max_capacity
  container_insights_enabled = var.compute.enable_container_insights
  application_log_group_name = module.compute.log_group_name

  db_instance_id          = module.database.db_instance_id
  db_instance_class       = var.database.instance_class
  db_allocated_storage_gb = var.database.allocated_storage
  db_instance_memory_gb   = var.database.instance_memory_gb
  db_max_connections      = var.database.max_connections

  nat_gateway_ids = values(module.network.nat_gateway_ids)

  alb_5xx_error_rate_percent = var.alerting.alb_5xx_error_rate_percent
  alb_p95_latency_seconds    = var.alerting.alb_p95_latency_seconds
  ecs_cpu_high_percent       = var.alerting.ecs_cpu_high_percent
  ecs_memory_high_percent    = var.alerting.ecs_memory_high_percent
  db_cpu_high_percent        = var.alerting.db_cpu_high_percent
  error_log_pattern          = var.alerting.error_log_pattern
  error_log_threshold        = var.alerting.error_log_threshold
  enable_dashboard           = var.alerting.enable_dashboard

  tags = var.tags
}