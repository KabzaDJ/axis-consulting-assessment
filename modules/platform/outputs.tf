output "name_prefix" {
  description = "Prefix applied to every resource name in this environment."
  value       = local.name_prefix
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

output "alb_dns_name" {
  description = "Public DNS name of the load balancer. Point the merchant-facing domain here with a Route 53 alias record."
  value       = module.alb.alb_dns_name
}

output "alb_zone_id" {
  description = "Load balancer hosted zone ID, required for a Route 53 alias record."
  value       = module.alb.alb_zone_id
}

output "https_listener_arn" {
  description = "HTTPS listener ARN. Attach weighted rules here for canary routing."
  value       = module.alb.https_listener_arn
}

output "web_acl_arn" {
  description = "WAFv2 web ACL ARN, or null when WAF is disabled."
  value       = module.alb.web_acl_arn
}

# ---------------------------------------------------------------------------
# Network
# ---------------------------------------------------------------------------

output "vpc_id" {
  description = "VPC ID."
  value       = module.network.vpc_id
}

output "availability_zones" {
  description = "AZs this environment spans. Copy into network.availability_zones after the first apply so subnet numbering is pinned."
  value       = module.network.availability_zones
}

output "nat_gateway_public_ips" {
  description = "Stable outbound addresses. These are what third parties such as payment providers allow-list."
  value       = module.network.nat_gateway_public_ips
}

output "subnet_ids" {
  description = "Subnet IDs by tier."
  value = {
    public      = module.network.public_subnet_ids
    private_app = module.network.app_subnet_ids
    private_db  = module.network.db_subnet_ids
  }
}

# ---------------------------------------------------------------------------
# Compute
# ---------------------------------------------------------------------------

output "ecs_cluster_name" {
  description = "ECS cluster name, for aws ecs execute-command."
  value       = module.compute.cluster_name
}

output "ecs_service_name" {
  description = "ECS service name."
  value       = module.compute.service_name
}

output "task_role_arn" {
  description = "Runtime task role ARN. Use as the IAM principal for database authentication and for granting the application its own AWS access."
  value       = module.compute.task_role_arn
}

output "application_log_group" {
  description = "CloudWatch log group holding application logs."
  value       = module.compute.log_group_name
}

output "exec_audit_log_group" {
  description = "CloudWatch log group holding the ECS Exec session audit trail."
  value       = module.compute.exec_log_group_name
}

# ---------------------------------------------------------------------------
# Database
# ---------------------------------------------------------------------------

output "database_endpoint" {
  description = "Database writer endpoint. Resolves only inside the VPC."
  value       = module.database.endpoint_address
}

output "database_name" {
  description = "Initial database name."
  value       = module.database.database_name
}

output "database_master_secret_arn" {
  description = "RDS-managed master credential secret. Rotated by AWS. For migrations and administration only."
  value       = module.database.master_secret_arn
}

output "database_application_secret_arn" {
  description = "Application credential secret, consumed by the ECS task definition."
  value       = module.database.application_secret_arn
}

output "database_resource_id" {
  description = "The instance's dbi-resource-id, which is what an IAM database authentication policy must be scoped to."
  value       = module.database.db_instance_resource_id
}

# ---------------------------------------------------------------------------
# Operations
# ---------------------------------------------------------------------------

output "dashboard_url" {
  description = "Direct link to the CloudWatch dashboard."
  value       = module.observability.dashboard_url
}

output "critical_alert_topic_arn" {
  description = "SNS topic for critical alerts."
  value       = module.observability.critical_topic_arn
}

output "warning_alert_topic_arn" {
  description = "SNS topic for warning alerts."
  value       = module.observability.warning_topic_arn
}

output "alb_access_logs_bucket" {
  description = "S3 bucket holding load balancer access logs."
  value       = module.alb.access_logs_bucket
}

output "flow_log_group" {
  description = "CloudWatch log group holding VPC flow logs, or null when disabled."
  value       = module.network.flow_log_group_name
}

output "kms_key_arns" {
  description = "The environment's encryption keys, split by audience."
  value = {
    logs = aws_kms_key.logs.arn
    data = aws_kms_key.data.arn
  }
}

# ---------------------------------------------------------------------------
# Post-apply checklist
# ---------------------------------------------------------------------------

output "next_steps" {
  description = "Manual steps required after the first apply, in order. Printed as an output so they cannot be missed."
  value = [
    "1. Create the application database role: fetch ${module.database.master_secret_arn} and run the SQL in modules/rds-postgres/README.md.",
    "2. Point DNS at the load balancer: alias ${module.alb.alb_dns_name} (zone ${module.alb.alb_zone_id}).",
    "3. Confirm the SNS email subscriptions -- AWS will not deliver until each address is confirmed, and unconfirmed alarms are silent.",
    "4. Pin availability zones: set network.availability_zones = ${jsonencode(module.network.availability_zones)} in this environment's tfvars.",
    "5. Give payment providers the outbound addresses to allow-list: ${jsonencode(module.network.nat_gateway_public_ips)}.",
    "6. Review WAF sampled requests, then set load_balancer.waf_managed_rules_count_only = false to move from Count to Block.",
  ]
}