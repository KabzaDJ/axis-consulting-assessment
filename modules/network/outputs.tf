output "vpc_id" {
  description = "ID of the VPC."
  value       = aws_vpc.this.id
}

output "vpc_cidr_block" {
  description = "CIDR block of the VPC."
  value       = aws_vpc.this.cidr_block
}

output "availability_zones" {
  description = "AZ names the network spans, in index order. Pin these into availability_zones once applied so subnet numbering is stable."
  value       = local.azs
}

output "public_subnet_ids" {
  description = "Public subnet IDs, for internet-facing load balancers only."
  value       = [for az in local.azs : aws_subnet.public[az].id]
}

output "app_subnet_ids" {
  description = "Private application subnet IDs, for Fargate tasks."
  value       = [for az in local.azs : aws_subnet.app[az].id]
}

output "db_subnet_ids" {
  description = "Private database subnet IDs, for the RDS subnet group."
  value       = [for az in local.azs : aws_subnet.db[az].id]
}

output "app_subnet_cidr_blocks" {
  description = "CIDR blocks of the application subnets."
  value       = [for az in local.azs : aws_subnet.app[az].cidr_block]
}

output "db_subnet_cidr_blocks" {
  description = "CIDR blocks of the database subnets."
  value       = [for az in local.azs : aws_subnet.db[az].cidr_block]
}

output "nat_gateway_public_ips" {
  description = "Elastic IPs used for outbound traffic. These are the addresses to give third parties for allow-listing."
  value       = [for eip in aws_eip.nat : eip.public_ip]
}

output "nat_gateway_ids" {
  description = "NAT gateway IDs, keyed by availability zone."
  value       = { for az, ngw in aws_nat_gateway.this : az => ngw.id }
}

output "flow_log_group_name" {
  description = "CloudWatch log group holding VPC flow logs, or null when disabled."
  value       = var.enable_flow_logs ? aws_cloudwatch_log_group.flow_logs[0].name : null
}

output "interface_endpoint_security_group_id" {
  description = "Security group attached to interface VPC endpoints, or null when disabled."
  value       = var.enable_interface_endpoints ? aws_security_group.endpoints[0].id : null
}