variable "name_prefix" {
  description = "Prefix for resource names, e.g. \"merchant-platform-prod\"."
  type        = string
}

variable "kms_key_arn" {
  description = "KMS key ARN encrypting the SNS topics. The key policy must permit sns.amazonaws.com and cloudwatch.amazonaws.com."
  type        = string
}

# ---------------------------------------------------------------------------
# Alert routing
#
# Two severities, because one channel that mixes "the site is down" with "disk
# is at 70%" trains people to ignore both.
# ---------------------------------------------------------------------------

variable "critical_alert_emails" {
  description = "Addresses for critical alerts: customer-visible impact, page immediately. Email is the lowest-friction starting point; wire the topic to PagerDuty or Opsgenie before go-live."
  type        = list(string)
  default     = []
}

variable "warning_alert_emails" {
  description = "Addresses for warning alerts: needs attention today, does not need waking anyone. Route to a ticket queue or chat channel."
  type        = list(string)
  default     = []
}

# ---------------------------------------------------------------------------
# Monitored resources
# ---------------------------------------------------------------------------

variable "alb_arn_suffix" {
  description = "ALB ARN suffix, used as the LoadBalancer CloudWatch dimension."
  type        = string
}

variable "target_group_arn_suffix" {
  description = "Target group ARN suffix, used as the TargetGroup CloudWatch dimension."
  type        = string
}

variable "ecs_cluster_name" {
  description = "ECS cluster name."
  type        = string
}

variable "ecs_service_name" {
  description = "ECS service name."
  type        = string
}

variable "ecs_min_running_tasks" {
  description = "Alarm if running tasks drop below this. Should match the service's autoscaling minimum."
  type        = number
  default     = 2
}

variable "ecs_max_running_tasks" {
  description = "The service's autoscaling maximum. Used to alarm when the service is pinned at its ceiling, which is the point at which autoscaling has stopped being a safety net."
  type        = number
  default     = 10
}

variable "container_insights_enabled" {
  description = "Whether Container Insights is enabled on the cluster. RunningTaskCount is only published in the ECS/ContainerInsights namespace, so the task-count alarm is skipped without it."
  type        = bool
  default     = true
}

variable "db_instance_id" {
  description = "RDS instance identifier, used as the DBInstanceIdentifier CloudWatch dimension."
  type        = string
}

variable "db_allocated_storage_gb" {
  description = "Allocated storage in GiB. Used to derive the free-storage alarm threshold as a percentage rather than a fixed byte count that goes stale after every resize."
  type        = number
}

variable "db_instance_class" {
  description = "RDS instance class. Used only to decide whether the burstable CPU-credit alarm applies; t-family instances have a credit balance that non-burstable classes do not publish."
  type        = string
  default     = "db.t4g.medium"
}

variable "db_instance_memory_gb" {
  description = "Instance memory in GiB, for the freeable-memory alarm threshold. db.t4g.medium is 4 GiB."
  type        = number
  default     = 4
}

variable "db_max_connections" {
  description = "Approximate max_connections for the instance class. PostgreSQL on RDS derives this from memory by default (roughly memory_bytes/9531392), so it changes when the instance is resized."
  type        = number
  default     = 400
}

variable "nat_gateways" {
  description = "NAT gateways to monitor for port exhaustion, as a map of availability zone to gateway ID."
  type        = map(string)
  default     = {}

  # Keyed by AZ rather than taking a list of IDs, and that is not cosmetic.
  # for_each needs its KEYS to be known at plan time. NAT gateway IDs are
  # created in the same apply, so a list of IDs is entirely unknown on a first
  # run and Terraform fails with "the for_each value depends on resource
  # attributes that cannot be determined until apply". Availability zone names
  # come from a data source and are known during plan, so using them as keys
  # makes the first apply work. The values may stay unknown -- only keys matter.
}

variable "application_log_group_name" {
  description = "Application CloudWatch log group, for the error-rate metric filter."
  type        = string
}

# ---------------------------------------------------------------------------
# Thresholds
# ---------------------------------------------------------------------------

variable "alb_5xx_error_rate_percent" {
  description = "Alarm when server-side 5xx responses exceed this percentage of requests. A rate rather than a count, so the alarm means the same thing at 10 requests per second as at 1000."
  type        = number
  default     = 2
}

variable "alb_p95_latency_seconds" {
  description = "Alarm when p95 target response time exceeds this. p95 rather than average: an average hides the tail that users actually notice."
  type        = number
  default     = 2
}

variable "ecs_cpu_high_percent" {
  description = "Alarm when service CPU stays above this. Set above the autoscaling target so the alarm means \"scaling is not keeping up\" rather than \"scaling is working\"."
  type        = number
  default     = 85
}

variable "ecs_memory_high_percent" {
  description = "Alarm when service memory stays above this. Memory has no autoscaling policy attached, so this is the only warning before tasks are OOM-killed."
  type        = number
  default     = 85
}

variable "db_cpu_high_percent" {
  description = "Alarm when database CPU stays above this."
  type        = number
  default     = 80
}

variable "db_free_storage_warning_percent" {
  description = "Alarm when free storage falls below this percentage of allocated storage."
  type        = number
  default     = 20
}

variable "db_connection_warning_percent" {
  description = "Alarm when connections exceed this percentage of max_connections. Connection exhaustion presents to users as a hard failure, not as slowness."
  type        = number
  default     = 80
}

variable "error_log_pattern" {
  description = "CloudWatch Logs filter pattern for application errors. The default assumes structured JSON logs with a `level` field. Adjust to match the application's actual log format -- a pattern that never matches is worse than no alarm, because it looks like coverage."
  type        = string
  default     = "{ $.level = \"ERROR\" || $.level = \"error\" || $.severity = \"ERROR\" }"
}

variable "error_log_threshold" {
  description = "Alarm when error log lines in a 5-minute window exceed this."
  type        = number
  default     = 25
}

variable "enable_dashboard" {
  description = "Create a CloudWatch dashboard combining the load balancer, service and database views."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Additional tags merged onto every resource in this module, on top of provider default_tags."
  type        = map(string)
  default     = {}
}