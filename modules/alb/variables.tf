variable "name_prefix" {
  description = "Prefix for resource names, e.g. \"merchant-platform-prod\"."
  type        = string
}

variable "vpc_id" {
  description = "VPC the load balancer and target group live in."
  type        = string
}

variable "public_subnet_ids" {
  description = "Public subnet IDs, one per AZ, for the internet-facing load balancer."
  type        = list(string)

  validation {
    condition     = length(var.public_subnet_ids) >= 2
    error_message = "An ALB requires subnets in at least two availability zones."
  }
}

variable "certificate_arn" {
  description = "ACM certificate ARN for the HTTPS listener. Must already exist and be validated in the same region as the load balancer."
  type        = string

  validation {
    condition     = can(regex("^arn:aws[a-z-]*:acm:", var.certificate_arn))
    error_message = "certificate_arn must be an ACM certificate ARN. TLS termination is not optional; see modules/alb/README.md."
  }
}

variable "additional_certificate_arns" {
  description = "Extra ACM certificate ARNs to attach to the HTTPS listener via SNI, for additional merchant domains."
  type        = list(string)
  default     = []
}

variable "ssl_policy" {
  description = "ELB security policy for the HTTPS listener. The default permits TLS 1.2 and 1.3 only; TLS 1.0/1.1 fail PCI DSS."
  type        = string
  default     = "ELBSecurityPolicy-TLS13-1-2-2021-06"
}

variable "target_port" {
  description = "Port the application container listens on."
  type        = number
  default     = 8080
}

variable "health_check" {
  description = "Target group health check. The path must be a cheap endpoint that verifies the process is serving, without asserting on downstream dependencies -- a health check that fails when the database blips turns a degraded dependency into a full outage."
  type = object({
    path                = optional(string, "/healthz")
    matcher             = optional(string, "200")
    interval            = optional(number, 15)
    timeout             = optional(number, 5)
    healthy_threshold   = optional(number, 2)
    unhealthy_threshold = optional(number, 3)
  })
  default = {}
}

variable "deregistration_delay" {
  description = "Seconds the target group waits for in-flight requests to finish before removing a target. Must exceed the application's longest expected request; too low truncates requests during every deploy."
  type        = number
  default     = 30
}

variable "idle_timeout" {
  description = "Seconds the load balancer keeps an idle connection open. Must be lower than the application's own server timeout, or the ALB drops connections the application still considers live and clients see 502s."
  type        = number
  default     = 60
}

variable "desync_mitigation_mode" {
  description = "How the load balancer handles requests with ambiguous Content-Length/Transfer-Encoding framing. \"strictest\" rejects them outright and is the right default for payments-adjacent traffic; \"defensive\" is AWS's default and tolerates more legacy clients."
  type        = string
  default     = "strictest"

  validation {
    condition     = contains(["monitor", "defensive", "strictest"], var.desync_mitigation_mode)
    error_message = "desync_mitigation_mode must be monitor, defensive or strictest."
  }
}

variable "enable_deletion_protection" {
  description = "Prevent the load balancer from being deleted by an API call, including by Terraform. On in production."
  type        = bool
  default     = true
}

variable "enable_http2" {
  description = "Enable HTTP/2 between clients and the load balancer."
  type        = bool
  default     = true
}

variable "internal" {
  description = "Create an internal load balancer instead of an internet-facing one. Present for reuse; the merchant-facing entry point is internet-facing."
  type        = bool
  default     = false
}

variable "access_logs_retention_days" {
  description = "Days to keep ALB access logs in S3 before expiry. 90 is a common floor for payment-adjacent audit requirements; check your own obligations."
  type        = number
  default     = 90
}

variable "use_legacy_elb_log_delivery_principal" {
  description = "Also grant the regional ELB service account on the access log bucket. AWS documents this form for regions launched before August 2022; newer regions use the logdelivery.elasticloadbalancing.amazonaws.com service principal, which is granted unconditionally. Set true if access logs never appear in the bucket."
  type        = bool
  default     = false
}

variable "enable_waf" {
  description = "Attach a WAFv2 web ACL. A merchant-facing platform is a credential-stuffing and card-testing target, so this defaults on."
  type        = bool
  default     = true
}

variable "waf_rate_limit_per_5min" {
  description = "Requests per rolling 5 minutes from a single IP before the rate-based rule blocks it. Set from observed peak legitimate traffic -- too low breaks busy merchants behind a shared NAT."
  type        = number
  default     = 2000
}

variable "waf_managed_rules_count_only" {
  description = "Run the AWS managed rule groups in Count mode instead of Block. Start here in a new environment, review the sampled requests for false positives, then switch to Block."
  type        = bool
  default     = false
}

variable "waf_log_retention_days" {
  description = "CloudWatch Logs retention for WAF request logs."
  type        = number
  default     = 30
}

variable "kms_key_arn" {
  description = "KMS key ARN for the WAF log group. Required when enable_waf is true."
  type        = string
  default     = null
}

variable "allowed_ingress_cidrs" {
  description = "CIDRs permitted to reach the load balancer on 80/443. Defaults to the whole internet, which is correct for a public merchant platform. Narrow it for internal or pre-launch environments."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "tags" {
  description = "Additional tags merged onto every resource in this module, on top of provider default_tags."
  type        = map(string)
  default     = {}
}