# ---------------------------------------------------------------------------
# Pre-production
#
# Architecturally identical to production. Every difference below is a
# difference in QUANTITY (task count, storage size, retention), never in SHAPE.
# A difference in shape is a difference this environment will not catch.
#
# Read this alongside environments/prod/terraform.tfvars -- the two should look
# almost the same, and where they do not, the comment says why.
#
# Cost: roughly $560/month, against production's ~$690. That is deliberate and
# it is the price of the environment being useful. A pre-production environment
# cheap enough to be free is a second staging. See "Out-of-hours" at the bottom
# for the lever that reduces it without changing the architecture.
# ---------------------------------------------------------------------------

aws_region     = "eu-west-1"
aws_account_id = "111111111111" # REPLACE: same account as the other environments

owner       = "platform-engineering"
cost_centre = "ENG-001"
repository  = "KabzaDJ/axis-consulting-assessment"

iam_permissions_boundary_arn = "arn:aws:iam::111111111111:policy/workload-permissions-boundary" # REPLACE

# ---------------------------------------------------------------------------
# Network — identical in shape to production
# ---------------------------------------------------------------------------

network = {
  # Third non-overlapping range, so all three environments can be peered or
  # attached to a transit gateway later without renumbering.
  #   prod    10.20.0.0/16
  #   staging 10.30.0.0/16
  #   preprod 10.40.0.0/16
  vpc_cidr = "10.40.0.0/16"

  az_count           = 2
  availability_zones = []

  # SAME AS PROD, deliberately. A single NAT gateway here would mean the per-AZ
  # egress design is never exercised before production depends on it.
  nat_gateway_mode = "per_az"

  # SAME AS PROD. This is where the "AWS APIs reachable with no internet route"
  # path gets proven. If an endpoint is missing from the list, tasks fail to
  # start here rather than in production.
  enable_interface_endpoints = true

  enable_flow_logs        = true
  flow_log_retention_days = 30 # QUANTITY: 30 vs production's 90
  flow_log_aggregation    = 600
  enable_db_network_acl   = true
}

# ---------------------------------------------------------------------------
# Load balancer
# ---------------------------------------------------------------------------

load_balancer = {
  certificate_arn = "arn:aws:acm:eu-west-1:111111111111:certificate/00000000-0000-0000-0000-000000000000" # REPLACE

  # Narrow to corporate and VPN ranges. Pre-production carries production-shaped
  # data and has no business being reachable from the open internet, even though
  # production must be.
  allowed_ingress_cidrs = ["0.0.0.0/0"] # REPLACE with corporate CIDRs

  health_check_path = "/healthz"

  # SAME AS PROD. Required by the is_production guard rails, and correct: an
  # environment you can casually delete is not one you can trust as a gate.
  enable_deletion_protection = true

  desync_mitigation_mode     = "strictest"
  access_logs_retention_days = 30 # QUANTITY: 30 vs production's 90

  enable_waf              = true
  waf_rate_limit_per_5min = 2000 # SAME AS PROD, so the limit itself is tested

  # AHEAD of production, on purpose. This is the single most valuable setting in
  # this file.
  #
  # The progression is: staging runs Count and collects false positives ->
  # pre-production runs BLOCK and finds out what Block actually breaks ->
  # production flips to Block only once this environment has run clean.
  #
  # Without this step, the first time managed rules ever block a request in
  # anger is against a real merchant.
  waf_managed_rules_count_only = false
}

# ---------------------------------------------------------------------------
# Compute
# ---------------------------------------------------------------------------

compute = {
  container_image = "111111111111.dkr.ecr.eu-west-1.amazonaws.com/merchant-platform:0.1.0" # REPLACE

  container_port = 8080

  # SAME AS PROD. Task size affects application behaviour under load -- GC
  # pressure, connection pool sizing, memory headroom. Shrinking it here would
  # make every performance observation unrepresentative.
  task_cpu         = 1024
  task_memory      = 2048
  cpu_architecture = "X86_64"

  # QUANTITY: two tasks rather than production's three. Still spans both AZs and
  # still exercises rolling deployment with minimum_healthy_percent = 100.
  desired_count = 2
  min_capacity  = 2
  max_capacity  = 6

  cpu_target_utilisation = 65
  requests_per_target    = 1000

  # SAME AS PROD: on-demand only. Introducing Spot here would mean pre-production
  # tests a capacity model production does not use.
  fargate_spot_weight = 0
  fargate_base        = 2

  wait_for_steady_state = true

  enable_container_insights = true

  # SAME AS PROD, and this is a real test rather than a copied value. Staging
  # runs a writable filesystem so engineers can use ECS Exec, which means the
  # read-only hardening is never validated there. If the application writes
  # outside /tmp, it fails HERE -- during an automated deployment nobody is
  # watching -- instead of during a production release.
  #
  # Consequence: no ECS Exec in this environment either. Diagnose from logs,
  # metrics and Performance Insights, exactly as you would in production.
  enable_execute_command   = false
  readonly_root_filesystem = true

  log_retention_days      = 14 # QUANTITY
  exec_log_retention_days = 90 # QUANTITY: no production audit obligation

  ecr_repository_arns = ["arn:aws:ecr:eu-west-1:111111111111:repository/merchant-platform"] # REPLACE

  environment_variables = {
    LOG_LEVEL   = "info" # SAME AS PROD: debug logging changes timing and volume
    LOG_FORMAT  = "json"
    APP_TIMEOUT = "55"
  }
}

# ---------------------------------------------------------------------------
# Database
# ---------------------------------------------------------------------------

database = {
  # SAME FAMILY AS PROD, deliberately. Dropping to a burstable t-family instance
  # would reintroduce exactly the difference that makes staging unable to
  # reproduce a production CPU-credit stall.
  instance_class = "db.m7g.large"

  engine_version             = "16"
  auto_minor_version_upgrade = true

  database_name        = "merchant"
  master_username      = "dbadmin"
  application_username = "merchant_app"

  allocated_storage     = 50 # QUANTITY: 50 GiB vs production's 100
  max_allocated_storage = 500

  # THE POINT OF THIS ENVIRONMENT.
  # Staging runs single-AZ to save money, which left "Multi-AZ failover is
  # untested outside production" as an open risk. Here it is testable: force a
  # failover with
  #   aws rds reboot-db-instance --db-instance-identifier \
  #     merchant-platform-preprod-postgres --force-failover
  # and watch the application's reconnect behaviour, as a scheduled game day.
  multi_az = true

  backup_retention_period = 7 # QUANTITY: 7 days vs production's 30
  backup_window           = "02:00-03:00"
  maintenance_window      = "sun:03:30-sun:04:30"

  # SAME AS PROD. Required by the is_production guard rails.
  deletion_protection = true
  skip_final_snapshot = false

  # SAME AS PROD. Parameter changes wait for the maintenance window here too, so
  # the reboot behaviour production will see is the behaviour tested here.
  apply_immediately = false

  performance_insights_enabled   = true
  performance_insights_retention = 7
  monitoring_interval            = 60
  log_min_duration_statement_ms  = 1000 # SAME AS PROD

  # db.m7g.large = 8 GiB. Must move with instance_class.
  instance_memory_gb = 8
  max_connections    = 850
}

# ---------------------------------------------------------------------------
# Alerting
# ---------------------------------------------------------------------------

alerting = {
  # The is_production guard rails require a critical subscriber, and that is
  # correct -- an alarm with nobody on it is decoration.
  #
  # But this address MUST NOT page. Pre-production alarms are a signal that a
  # release candidate is broken, which is a working-hours problem. Waking
  # somebody for pre-production is the fastest way to get production alerts
  # ignored too.
  critical_emails = ["platform-preprod-alerts@example.com"] # REPLACE — must not page
  warning_emails  = ["platform-preprod-alerts@example.com"] # REPLACE

  enable_dashboard = true

  # SAME AS PROD. Looser thresholds would let a release candidate through that
  # production would then alarm on immediately.
  alb_5xx_error_rate_percent = 1
  alb_p95_latency_seconds    = 1.5
  ecs_cpu_high_percent       = 85
  ecs_memory_high_percent    = 85
  db_cpu_high_percent        = 80
  error_log_threshold        = 25
}

# ---------------------------------------------------------------------------
# Out-of-hours cost lever
#
# The honest tension: this environment is expensive precisely because it is
# faithful, and it is idle most of the week.
#
# What is safe to scale on a schedule: compute.desired_count and min_capacity to
# 0 outside working hours via an EventBridge rule (see docs/improvements.md).
# That removes the Fargate line without touching the architecture, and the
# environment comes back identical.
#
# What is NOT safe: turning off multi_az, per_az NAT or interface endpoints to
# save money. Each of those is a property this environment exists to validate,
# and removing it silently converts pre-production back into staging.
# ---------------------------------------------------------------------------