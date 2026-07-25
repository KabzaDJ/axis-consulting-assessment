variable "name_prefix" {
  description = "Prefix for resource names, e.g. \"merchant-platform-prod\"."
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC. A /16 is assumed by the subnet maths; see README for the address plan."
  type        = string

  validation {
    condition     = can(cidrnetmask(var.vpc_cidr))
    error_message = "vpc_cidr must be a valid IPv4 CIDR block."
  }

  validation {
    condition     = tonumber(split("/", var.vpc_cidr)[1]) <= 20
    error_message = "vpc_cidr must be /20 or larger to leave room for three subnet tiers across multiple AZs."
  }
}

variable "az_count" {
  description = "Number of availability zones to span. Two is the minimum for a highly available ALB and Multi-AZ RDS; three removes the 50% capacity loss when one AZ fails."
  type        = number
  default     = 2

  validation {
    condition     = var.az_count >= 2 && var.az_count <= 4
    error_message = "az_count must be between 2 and 4. The subnet address plan reserves four slots per tier."
  }
}

variable "availability_zones" {
  description = "Explicit AZ names to use. Leave empty to select the first az_count opt-in zones in the region. Pin these in production so a change in the AWS-returned ordering cannot renumber subnets."
  type        = list(string)
  default     = []
}

variable "subnet_newbits" {
  description = "Bits added to the VPC prefix to size each subnet. 4 against a /16 yields /20 subnets (4091 usable addresses each)."
  type        = number
  default     = 4
}

variable "nat_gateway_mode" {
  description = "\"per_az\" creates one NAT gateway per AZ so an AZ failure cannot break egress for the surviving AZs. \"single\" shares one NAT gateway across all AZs, saving roughly $32/month per AZ removed at the cost of a cross-AZ single point of failure. Use per_az in production."
  type        = string
  default     = "per_az"

  validation {
    condition     = contains(["per_az", "single"], var.nat_gateway_mode)
    error_message = "nat_gateway_mode must be \"per_az\" or \"single\"."
  }
}

variable "enable_s3_gateway_endpoint" {
  description = "Create the S3 gateway VPC endpoint. Free, and it keeps ECR layer pulls and S3 traffic off the NAT gateway (NAT data processing is billed per GB). There is no good reason to disable it."
  type        = bool
  default     = true
}

variable "enable_interface_endpoints" {
  description = "Create interface VPC endpoints for the services in interface_endpoint_services. Keeps AWS API traffic inside the VPC instead of egressing via NAT, at roughly $7.50/month per endpoint per AZ."
  type        = bool
  default     = false
}

variable "interface_endpoint_services" {
  description = "Service names (without the com.amazonaws.<region>. prefix) to create interface endpoints for. The default set covers everything a Fargate task needs to start and log without touching the internet."
  type        = list(string)
  default = [
    "ecr.api",
    "ecr.dkr",
    "logs",
    "secretsmanager",
    "kms",
    "ssm",
    "ssmmessages",
  ]
}

variable "enable_flow_logs" {
  description = "Capture VPC flow logs. These are the primary evidence source for \"who talked to what\" during an incident or audit."
  type        = bool
  default     = true
}

variable "flow_log_traffic_type" {
  description = "Which traffic to log: ALL, ACCEPT or REJECT. ALL is the useful default; REJECT alone is cheaper but hides successful lateral movement."
  type        = string
  default     = "ALL"

  validation {
    condition     = contains(["ALL", "ACCEPT", "REJECT"], var.flow_log_traffic_type)
    error_message = "flow_log_traffic_type must be ALL, ACCEPT or REJECT."
  }
}

variable "flow_log_retention_days" {
  description = "CloudWatch Logs retention for flow logs, in days."
  type        = number
  default     = 90
}

variable "flow_log_max_aggregation_interval" {
  description = "Flow log aggregation window in seconds: 60 for faster incident response, 600 for roughly 10x fewer log records and a correspondingly smaller bill."
  type        = number
  default     = 600

  validation {
    condition     = contains([60, 600], var.flow_log_max_aggregation_interval)
    error_message = "flow_log_max_aggregation_interval must be 60 or 600."
  }
}

variable "enable_db_network_acl" {
  description = "Apply a restrictive network ACL to the database subnets, allowing only PostgreSQL from the application subnets. Security groups already enforce this; the NACL is subnet-level defence in depth against a security group misconfiguration."
  type        = bool
  default     = true
}

variable "db_port" {
  description = "Database port allowed through the database subnet network ACL."
  type        = number
  default     = 5432
}

variable "kms_key_arn" {
  description = "KMS key ARN used to encrypt the flow log group. Required when enable_flow_logs is true."
  type        = string
  default     = null
}

variable "iam_permissions_boundary_arn" {
  description = "Permissions boundary attached to the flow log delivery role. Required when the CI apply role enforces a boundary on role creation."
  type        = string
  default     = null
}

variable "tags" {
  description = "Additional tags merged onto every resource in this module, on top of provider default_tags."
  type        = map(string)
  default     = {}
}
