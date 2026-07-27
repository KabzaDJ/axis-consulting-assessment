# ---------------------------------------------------------------------------
# Staging
#
# Same code as production, smaller and cheaper. Every difference from
# environments/prod/terraform.tfvars is a deliberate cost or convenience
# trade-off, annotated below.
#
# What is NOT relaxed, on purpose:
#   - encryption at rest (CMK)          a staging restore must work like prod
#   - no public database                the point of the design
#   - TLS-only load balancer            the point of the design
#   - flow logs                         cheap, and the query habits transfer
#   - WAF in Count mode                 tunes the rules before they hit prod
# ---------------------------------------------------------------------------

aws_region = "eu-west-1"
# Single account for both environments, matching the model documented in the
# root README. The two environments are separated by VPC, state key, KMS keys
# and IAM -- not by account. Using a different account ID here without also
# adding provider assume_role blocks and cross-account bucket/KMS policies would
# be incoherent: the state bucket lives in this account, so staging could not
# read its own state.
#
# For the multi-account target (state and CI roles in a management account,
# assume_role into each workload account) see "Environment separation" in the
# root README.
aws_account_id = "111111111111" # REPLACE: the account both environments use

owner       = "platform-engineering"
cost_centre = "ENG-001"
repository  = "KabzaDJ/axis-consulting-assessment"

iam_permissions_boundary_arn = "arn:aws:iam::111111111111:policy/workload-permissions-boundary" # REPLACE

network = {
  # Non-overlapping with production (10.20.0.0/16) so the two can be peered or
  # attached to a transit gateway later without renumbering.
  vpc_cidr = "10.30.0.0/16"

  az_count           = 2
  availability_zones = []

  # COST: one NAT gateway instead of two, saving ~$32/month. Accepts a single
  # point of failure for outbound traffic, which is fine in staging.
  nat_gateway_mode = "single"

  # COST: ~$105/month saved. Staging reaches AWS APIs over NAT instead.
  enable_interface_endpoints = false

  # Kept on: flow logs are cheap here and the Logs Insights queries an engineer
  # writes in staging are the ones they will need in production.
  enable_flow_logs        = true
  flow_log_retention_days = 14 # COST: shorter than production's 90
  flow_log_aggregation    = 600
  enable_db_network_acl   = true
}

load_balancer = {
  certificate_arn = "arn:aws:acm:eu-west-1:111111111111:certificate/00000000-0000-0000-0000-000000000000" # REPLACE

  # Narrow this to the office and VPN ranges. Staging often holds copied
  # production-shaped data and has no business being reachable from anywhere.
  allowed_ingress_cidrs = ["0.0.0.0/0"] # REPLACE with corporate CIDRs

  health_check_path = "/healthz"

  # CONVENIENCE: staging gets torn down and rebuilt deliberately.
  enable_deletion_protection = false

  desync_mitigation_mode     = "strictest"
  access_logs_retention_days = 14 # COST

  # Kept on, in Count mode, so managed-rule false positives are found here
  # rather than against real merchants.
  enable_waf                   = true
  waf_rate_limit_per_5min      = 5000 # looser: load tests should not trip it
  waf_managed_rules_count_only = true
}

compute = {
  container_image = "111111111111.dkr.ecr.eu-west-1.amazonaws.com/merchant-platform:0.1.0" # REPLACE

  container_port = 8080

  # COST: a quarter of production's task size.
  task_cpu         = 512
  task_memory      = 1024
  cpu_architecture = "X86_64"

  # COST: two tasks, the floor that still exercises rolling deployments and
  # load balancing across AZs. One task would make every deploy an outage and
  # would not test what production does.
  desired_count = 2
  min_capacity  = 2
  max_capacity  = 4

  cpu_target_utilisation = 70
  requests_per_target    = 1000

  # COST: Spot is ~70% cheaper. Staging is also where the application's SIGTERM
  # handling gets proven, which is the prerequisite for using Spot in production.
  fargate_spot_weight = 4
  fargate_weight      = 1
  fargate_base        = 1

  wait_for_steady_state = true

  # COST: Container Insights is billed per metric. Left on because the
  # RunningTaskCount alarm depends on it and task-level metrics are how a
  # sizing question gets answered before production.
  enable_container_insights = true

  # The inverse of production, deliberately. Staging is where engineers debug,
  # so ECS Exec is permanently available and the root filesystem is therefore
  # writable. This is a named, security-relevant difference from production:
  # staging does NOT validate the read-only-filesystem hardening. The image also
  # needs `script` and `cat` present for session logs to upload.
  enable_execute_command   = true
  readonly_root_filesystem = false

  log_retention_days      = 7  # COST
  exec_log_retention_days = 30 # COST: no production audit obligation here

  ecr_repository_arns = ["arn:aws:ecr:eu-west-1:111111111111:repository/merchant-platform"] # REPLACE

  environment_variables = {
    LOG_LEVEL   = "debug" # verbose in staging, info in production
    LOG_FORMAT  = "json"
    APP_TIMEOUT = "55"
  }
}

database = {
  # COST: burstable is acceptable here. Note that this means staging cannot
  # reproduce a production CPU-credit exhaustion event -- a known limitation of
  # testing against a smaller instance class.
  instance_class = "db.t4g.small"

  engine_version             = "16"
  auto_minor_version_upgrade = true

  database_name        = "merchant"
  master_username      = "dbadmin"
  application_username = "merchant_app"

  allocated_storage     = 20 # COST
  max_allocated_storage = 100

  # COST: ~50% of database spend. Accepts that an AZ failure in staging is an
  # outage. It also means Multi-AZ failover behaviour is untested outside
  # production -- see the risks section of docs/discussion-questions.md.
  multi_az = false

  backup_retention_period = 7 # COST: shorter window than production's 30
  backup_window           = "02:00-03:00"
  maintenance_window      = "sun:03:30-sun:04:30"

  # CONVENIENCE: staging is meant to be disposable.
  deletion_protection = false
  skip_final_snapshot = true

  # CONVENIENCE: no need to wait for a maintenance window to test a parameter
  # change.
  apply_immediately = true

  # COST: Performance Insights at 7 days is free, so it stays on -- query plans
  # differ enough between environments that having it here is worth it.
  performance_insights_enabled   = true
  performance_insights_retention = 7
  monitoring_interval            = 60

  # Lower than production so slow queries surface here first.
  log_min_duration_statement_ms = 500

  # db.t4g.small = 2 GiB.
  instance_memory_gb = 2
  max_connections    = 200
}

alerting = {
  # Warnings only, and to a channel rather than a pager. Nobody should be woken
  # up for staging.
  critical_emails = []
  warning_emails  = ["platform-alerts@example.com"]

  enable_dashboard = true

  # Looser than production: staging carries load tests and half-finished
  # branches, and a noisy staging alert trains people to ignore the channel.
  alb_5xx_error_rate_percent = 5
  alb_p95_latency_seconds    = 4
  ecs_cpu_high_percent       = 90
  ecs_memory_high_percent    = 90
  db_cpu_high_percent        = 90
  error_log_threshold        = 100
}