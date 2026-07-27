output "critical_topic_arn" {
  description = "SNS topic for critical alerts. Point this at PagerDuty or Opsgenie before go-live."
  value       = aws_sns_topic.critical.arn
}

output "warning_topic_arn" {
  description = "SNS topic for warning alerts. Route to a ticket queue or chat channel."
  value       = aws_sns_topic.warning.arn
}

output "dashboard_name" {
  description = "CloudWatch dashboard name, or null when disabled."
  value       = var.enable_dashboard ? aws_cloudwatch_dashboard.this[0].dashboard_name : null
}

output "dashboard_url" {
  description = "Direct link to the dashboard."
  value       = var.enable_dashboard ? "https://${data.aws_region.current.name}.console.aws.amazon.com/cloudwatch/home?region=${data.aws_region.current.name}#dashboards:name=${aws_cloudwatch_dashboard.this[0].dashboard_name}" : null
}

output "alarm_names" {
  description = "All alarm names created by this module, for wiring into a status page or a composite alarm."
  value = concat(
    [
      aws_cloudwatch_metric_alarm.alb_5xx_rate.alarm_name,
      aws_cloudwatch_metric_alarm.alb_elb_5xx.alarm_name,
      aws_cloudwatch_metric_alarm.alb_p95_latency.alarm_name,
      aws_cloudwatch_metric_alarm.alb_unhealthy_hosts.alarm_name,
      aws_cloudwatch_metric_alarm.ecs_cpu_high.alarm_name,
      aws_cloudwatch_metric_alarm.ecs_memory_high.alarm_name,
      aws_cloudwatch_metric_alarm.db_cpu_high.alarm_name,
      aws_cloudwatch_metric_alarm.db_free_storage_low.alarm_name,
      aws_cloudwatch_metric_alarm.db_freeable_memory_low.alarm_name,
      aws_cloudwatch_metric_alarm.db_connections_high.alarm_name,
      aws_cloudwatch_metric_alarm.application_errors.alarm_name,
    ],
    aws_cloudwatch_metric_alarm.ecs_running_tasks_low[*].alarm_name,
    aws_cloudwatch_metric_alarm.ecs_at_max_capacity[*].alarm_name,
    aws_cloudwatch_metric_alarm.db_cpu_credits_low[*].alarm_name,
    [for a in aws_cloudwatch_metric_alarm.nat_port_allocation_errors : a.alarm_name],
  )
}