output "db_instance_id" {
  description = "RDS instance identifier, used as the DBInstanceIdentifier dimension in CloudWatch."
  value       = aws_db_instance.this.id
}

output "db_instance_arn" {
  description = "ARN of the RDS instance."
  value       = aws_db_instance.this.arn
}

output "db_instance_resource_id" {
  description = "The instance's dbi-resource-id. This is what an IAM database authentication policy is scoped to, not the instance identifier."
  value       = aws_db_instance.this.resource_id
}

output "endpoint_address" {
  description = "Writer endpoint hostname. Resolves only inside the VPC."
  value       = aws_db_instance.this.address
}

output "endpoint_port" {
  description = "Port the database listens on."
  value       = aws_db_instance.this.port
}

output "database_name" {
  description = "Name of the initial database."
  value       = aws_db_instance.this.db_name
}

output "security_group_id" {
  description = "Security group attached to the database."
  value       = aws_security_group.db.id
}

output "master_secret_arn" {
  description = "ARN of the RDS-managed master credential secret. Rotated by AWS; use for migrations and administration only, never for the application."
  value       = aws_db_instance.this.master_user_secret[0].secret_arn
}

output "application_secret_arn" {
  description = "ARN of the application credential secret."
  value       = aws_secretsmanager_secret.application.arn
}

output "application_secret_name" {
  description = "Name of the application credential secret."
  value       = aws_secretsmanager_secret.application.name
}

output "application_username" {
  description = "Database role the application connects as."
  value       = var.application_username
}

# The ECS `secrets` block resolves a specific JSON key using the
# arn:...:secret:name-suffix:json-key:: form. These outputs build those
# references so the environment does not have to construct the string by hand.
output "application_secret_username_reference" {
  description = "ECS secret reference resolving to just the username field."
  value       = "${aws_secretsmanager_secret.application.arn}:username::"
}

output "application_secret_password_reference" {
  description = "ECS secret reference resolving to just the password field."
  value       = "${aws_secretsmanager_secret.application.arn}:password::"
}

output "parameter_group_name" {
  description = "Name of the DB parameter group."
  value       = aws_db_parameter_group.this.name
}

output "multi_az" {
  description = "Whether the instance is deployed Multi-AZ."
  value       = aws_db_instance.this.multi_az
}