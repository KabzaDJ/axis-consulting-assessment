output "alb_arn" {
  description = "ARN of the load balancer."
  value       = aws_lb.this.arn
}

output "alb_arn_suffix" {
  description = "ARN suffix of the load balancer, used as the LoadBalancer dimension in CloudWatch metrics."
  value       = aws_lb.this.arn_suffix
}

output "alb_dns_name" {
  description = "Public DNS name of the load balancer. Point the merchant-facing domain at this with a Route 53 alias record."
  value       = aws_lb.this.dns_name
}

output "alb_zone_id" {
  description = "Hosted zone ID of the load balancer, required for a Route 53 alias record."
  value       = aws_lb.this.zone_id
}

output "security_group_id" {
  description = "Security group attached to the load balancer. The ecs-service module uses this as the only permitted source of traffic to the tasks."
  value       = aws_security_group.alb.id
}

output "target_group_arn" {
  description = "ARN of the application target group the ECS service registers into."
  value       = aws_lb_target_group.app.arn
}

output "target_group_arn_suffix" {
  description = "ARN suffix of the target group, used as the TargetGroup dimension in CloudWatch metrics."
  value       = aws_lb_target_group.app.arn_suffix
}

output "https_listener_arn" {
  description = "ARN of the HTTPS listener. Attach weighted or path-based rules here for canary and blue/green routing."
  value       = aws_lb_listener.https.arn
}

output "access_logs_bucket" {
  description = "S3 bucket holding ALB access logs."
  value       = aws_s3_bucket.access_logs.id
}

output "web_acl_arn" {
  description = "ARN of the WAFv2 web ACL, or null when WAF is disabled."
  value       = var.enable_waf ? aws_wafv2_web_acl.this[0].arn : null
}