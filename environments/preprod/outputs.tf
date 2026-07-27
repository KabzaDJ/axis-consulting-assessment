output "alb_dns_name" {
  description = "Public DNS name of the load balancer."
  value       = module.platform.alb_dns_name
}

output "alb_zone_id" {
  description = "Load balancer hosted zone ID, for a Route 53 alias record."
  value       = module.platform.alb_zone_id
}

output "vpc_id" {
  description = "VPC ID."
  value       = module.platform.vpc_id
}

output "availability_zones" {
  description = "AZs this environment spans. Pin these into network.availability_zones after the first apply."
  value       = module.platform.availability_zones
}

output "nat_gateway_public_ips" {
  description = "Stable outbound addresses to give payment providers for allow-listing."
  value       = module.platform.nat_gateway_public_ips
}

output "ecs_cluster_name" {
  description = "ECS cluster name, for aws ecs execute-command."
  value       = module.platform.ecs_cluster_name
}

output "ecs_service_name" {
  description = "ECS service name."
  value       = module.platform.ecs_service_name
}

output "database_endpoint" {
  description = "Database writer endpoint. Resolves only inside the VPC."
  value       = module.platform.database_endpoint
}

output "database_master_secret_arn" {
  description = "RDS-managed master credential secret ARN. The secret value is not exposed here; fetch it with the AWS CLI when running a migration."
  value       = module.platform.database_master_secret_arn
}

output "dashboard_url" {
  description = "CloudWatch dashboard link."
  value       = module.platform.dashboard_url
}

output "application_log_group" {
  description = "CloudWatch log group holding application logs."
  value       = module.platform.application_log_group
}

output "next_steps" {
  description = "Manual steps required after the first apply."
  value       = module.platform.next_steps
}