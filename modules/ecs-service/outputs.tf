output "cluster_name" {
  description = "ECS cluster name."
  value       = aws_ecs_cluster.this.name
}

output "cluster_arn" {
  description = "ECS cluster ARN."
  value       = aws_ecs_cluster.this.arn
}

output "service_name" {
  description = "ECS service name."
  value       = aws_ecs_service.this.name
}

output "task_definition_arn" {
  description = "ARN of the current task definition revision."
  value       = aws_ecs_task_definition.app.arn
}

output "task_definition_family" {
  description = "Task definition family, for rolling back to a previous revision."
  value       = aws_ecs_task_definition.app.family
}

output "security_group_id" {
  description = "Security group attached to the tasks. The rds-postgres module uses this as the only permitted source of database connections."
  value       = aws_security_group.app.id
}

output "task_role_arn" {
  description = "ARN of the runtime task role. Grant the application's own AWS access here, and use it as the principal for IAM database authentication."
  value       = aws_iam_role.task.arn
}

output "task_role_name" {
  description = "Name of the runtime task role."
  value       = aws_iam_role.task.name
}

output "execution_role_arn" {
  description = "ARN of the ECS execution role used by the agent."
  value       = aws_iam_role.execution.arn
}

output "log_group_name" {
  description = "CloudWatch log group holding application logs."
  value       = aws_cloudwatch_log_group.app.name
}

output "exec_log_group_name" {
  description = "CloudWatch log group holding the ECS Exec session audit trail."
  value       = aws_cloudwatch_log_group.exec.name
}

output "autoscaling_target_resource_id" {
  description = "Application Auto Scaling resource ID for the service, for attaching further scaling policies."
  value       = aws_appautoscaling_target.ecs.resource_id
}