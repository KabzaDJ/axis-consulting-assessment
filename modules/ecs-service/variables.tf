variable "name_prefix" {
  description = "Prefix for resource names, e.g. \"merchant-platform-prod\"."
  type        = string
}

variable "vpc_id" {
  description = "VPC the tasks run in."
  type        = string
}

variable "vpc_cidr" {
  description = "VPC CIDR block. Needed to allow DNS egress to the VPC resolver, which sits at the VPC base address plus two."
  type        = string
}

variable "subnet_ids" {
  description = "Private application subnet IDs the tasks are placed in. Must not be public subnets."
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) >= 2
    error_message = "Provide at least two subnets so tasks can be spread across availability zones."
  }
}

# ---------------------------------------------------------------------------
# Load balancer wiring
# ---------------------------------------------------------------------------

variable "alb_security_group_id" {
  description = "Security group of the load balancer. This is the only source permitted to reach the tasks."
  type        = string
}

variable "alb_arn_suffix" {
  description = "ARN suffix of the load balancer, used to build the request-count autoscaling resource label."
  type        = string
}

variable "target_group_arn" {
  description = "Target group the service registers tasks into."
  type        = string
}

variable "target_group_arn_suffix" {
  description = "ARN suffix of the target group, used to build the request-count autoscaling resource label."
  type        = string
}

# ---------------------------------------------------------------------------
# Container
# ---------------------------------------------------------------------------

variable "container_name" {
  description = "Container name. Must match what the load balancer targets, so changing it forces a service update."
  type        = string
  default     = "app"
}

variable "container_image" {
  description = "Fully qualified image reference, ideally pinned by digest (repo@sha256:...) rather than a mutable tag. A digest makes the running version unambiguous and makes rollback exact."
  type        = string

  validation {
    condition     = !endswith(var.container_image, ":latest")
    error_message = "Refusing the :latest tag. It makes the deployed version unknowable and rollback impossible; pin a tag or, better, a digest."
  }
}

variable "container_port" {
  description = "Port the application listens on inside the container."
  type        = number
  default     = 8080
}

variable "task_cpu" {
  description = "Task CPU units (1024 = 1 vCPU). Fargate only accepts specific CPU/memory pairs."
  type        = number
  default     = 512
}

variable "task_memory" {
  description = "Task memory in MiB. Must be a valid pairing with task_cpu for Fargate."
  type        = number
  default     = 1024
}

variable "cpu_architecture" {
  description = "X86_64 or ARM64. ARM64 (Graviton) is roughly 20% cheaper for the same capacity, but requires the image to be built for arm64 -- tasks fail to start otherwise. Defaults to X86_64 so a first apply cannot fail on an architecture mismatch."
  type        = string
  default     = "X86_64"

  validation {
    condition     = contains(["X86_64", "ARM64"], var.cpu_architecture)
    error_message = "cpu_architecture must be X86_64 or ARM64."
  }
}

variable "environment_variables" {
  description = "Non-secret configuration passed as plain environment variables. Anything sensitive belongs in secret_references, which resolves at task start and never appears in the task definition."
  type        = map(string)
  default     = {}
}

variable "secret_references" {
  description = "Map of environment variable name to Secrets Manager or SSM ARN. For a specific JSON key of a secret, use the arn:...:secret-name:json-key:: form. Values are injected by the ECS agent at task start; the secret material never enters Terraform state or the task definition."
  type        = map(string)
  default     = {}
}

variable "container_health_check_command" {
  description = "Optional container-level health check command, e.g. [\"CMD-SHELL\", \"curl -fsS http://localhost:8080/healthz || exit 1\"]. Left null by default because it depends on the image shipping a suitable binary; the load balancer health check is what gates traffic either way."
  type        = list(string)
  default     = null
}

variable "readonly_root_filesystem" {
  description = "Mount the container root filesystem read-only. A writable /tmp is provided separately. This blocks the common \"download a tool and run it\" step after a container compromise, but breaks applications that write outside /tmp."
  type        = bool
  default     = true
}

variable "container_user" {
  description = "UID:GID the container process runs as. A non-root user limits what a container escape can reach. The image must already contain this user."
  type        = string
  default     = "10001:10001"
}

variable "stop_timeout" {
  description = "Seconds between SIGTERM and SIGKILL on task shutdown. Must exceed the time the application needs to finish in-flight requests. Fargate caps this at 120."
  type        = number
  default     = 30

  validation {
    condition     = var.stop_timeout > 0 && var.stop_timeout <= 120
    error_message = "stop_timeout must be between 1 and 120 seconds on Fargate."
  }
}

# ---------------------------------------------------------------------------
# Scaling and deployment
# ---------------------------------------------------------------------------

variable "desired_count" {
  description = "Initial task count. Autoscaling owns this afterwards, and Terraform ignores subsequent drift."
  type        = number
  default     = 2

  validation {
    condition     = var.desired_count >= 2
    error_message = "Run at least two tasks. One task means every deployment and every AZ event is an outage."
  }
}

variable "min_capacity" {
  description = "Minimum task count autoscaling may scale down to."
  type        = number
  default     = 2
}

variable "max_capacity" {
  description = "Maximum task count autoscaling may scale up to. This is the cost ceiling as well as the capacity ceiling."
  type        = number
  default     = 10
}

variable "cpu_target_utilisation" {
  description = "Target average CPU percentage for the CPU tracking policy. Below roughly 70 leaves headroom for traffic spikes during a scale-out."
  type        = number
  default     = 65
}

variable "requests_per_target_target" {
  description = "Target requests per task per minute. Set null to disable request-count scaling. This reacts sooner than CPU for I/O-bound workloads, where a task can be saturated on connections while CPU stays low."
  type        = number
  default     = 1000
}

variable "scale_in_cooldown" {
  description = "Seconds before another scale-in. Deliberately much longer than scale-out: scaling in too eagerly during a lull leaves the service short when traffic returns."
  type        = number
  default     = 300
}

variable "scale_out_cooldown" {
  description = "Seconds before another scale-out."
  type        = number
  default     = 60
}

variable "deployment_minimum_healthy_percent" {
  description = "Percentage of desired_count that must stay healthy during a deployment. 100 means new tasks come up before old ones go down, so there is no reduced-capacity window."
  type        = number
  default     = 100
}

variable "deployment_maximum_percent" {
  description = "Maximum percentage of desired_count that may run during a deployment. 200 allows a full parallel set, which is what makes minimum_healthy_percent = 100 achievable."
  type        = number
  default     = 200
}

variable "health_check_grace_period" {
  description = "Seconds the service ignores load balancer health checks after a task starts. Must cover worst-case application start-up, or slow-starting tasks are killed in a loop that looks like a crash."
  type        = number
  default     = 60
}

variable "wait_for_steady_state" {
  description = "Block terraform apply until the service reaches steady state. On in CI so a failed deployment fails the pipeline instead of reporting success while the circuit breaker rolls back."
  type        = bool
  default     = true
}

variable "fargate_spot_weight" {
  description = "Weight of FARGATE_SPOT in the capacity provider strategy, relative to fargate_weight. Spot is around 70% cheaper but tasks can be reclaimed with two minutes' notice. Use 0 in production until the application is proven to handle SIGTERM cleanly."
  type        = number
  default     = 0
}

variable "fargate_weight" {
  description = "Weight of on-demand FARGATE in the capacity provider strategy."
  type        = number
  default     = 1
}

variable "fargate_base" {
  description = "Minimum number of tasks placed on on-demand FARGATE before weights apply. Keeps a floor of guaranteed capacity when Spot is in the mix."
  type        = number
  default     = 2
}

# ---------------------------------------------------------------------------
# Egress
# ---------------------------------------------------------------------------

variable "https_egress_cidrs" {
  description = "CIDRs the tasks may reach on 443. Defaults to the internet because the application needs ECR, AWS APIs and third-party payment endpoints. Narrow this once the real dependency list is known -- see modules/ecs-service/README.md."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "extra_egress_rules" {
  description = "Additional egress rules, keyed by a stable name. Use for specific downstream dependencies such as an internal service or an SMTP relay."
  type = map(object({
    description                  = string
    ip_protocol                  = string
    from_port                    = optional(number)
    to_port                      = optional(number)
    cidr_ipv4                    = optional(string)
    prefix_list_id               = optional(string)
    referenced_security_group_id = optional(string)
  }))
  default = {}
}

# ---------------------------------------------------------------------------
# Platform
# ---------------------------------------------------------------------------

variable "enable_container_insights" {
  description = "Enable CloudWatch Container Insights on the cluster. This is what provides per-task CPU, memory and network metrics; without it, ECS metrics stop at the service level."
  type        = bool
  default     = true
}

variable "enable_execute_command" {
  description = "Allow ECS Exec: an authenticated, IAM-authorised, audited shell into a running task, with no open port and no key material. MUTUALLY EXCLUSIVE with readonly_root_filesystem -- AWS documents that the SSM agent must be able to write to the container filesystem, so ECS Exec is not supported on a read-only root filesystem. Note also that exec sessions run as root regardless of container_user."
  type        = bool
  default     = false

  # AWS, "Monitor Amazon ECS containers with ECS Exec" > Considerations:
  #   "The SSM agent requires that the container file system can be written to
  #    in order to create the required directories and files. Therefore, making
  #    the root file system read-only using the readonlyRootFilesystem task
  #    definition parameter, or any other method, isn't supported."
  #
  # Setting both would produce a task that starts but whose ExecuteCommandAgent
  # never reaches RUNNING -- a silent failure discovered at the moment someone
  # needs a shell. Failing the plan is much better than failing the incident.
  validation {
    condition     = !(var.enable_execute_command && var.readonly_root_filesystem)
    error_message = "enable_execute_command and readonly_root_filesystem cannot both be true: AWS does not support ECS Exec on a read-only root filesystem. Choose one -- keep the read-only filesystem and get shell access by flipping compute.enable_execute_command in tfvars (a reviewed, approved change), or set compute.readonly_root_filesystem = false to keep exec permanently available."
  }
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for application logs, in days."
  type        = number
  default     = 30
}

variable "exec_log_retention_days" {
  description = "Retention for the ECS Exec session audit log. Longer than application logs because this is an audit trail of human access to production."
  type        = number
  default     = 365
}

variable "kms_key_arn" {
  description = "KMS key ARN for the log groups and the ECS Exec channel. The key policy must permit logs.<region>.amazonaws.com."
  type        = string
}

variable "secrets_kms_key_arn" {
  description = "KMS key ARN protecting the referenced secrets. Separate from kms_key_arn because log data and credential data have different audiences: many engineers read logs, few should be able to decrypt credentials. Defaults to kms_key_arn when a single key is used."
  type        = string
  default     = null
}

variable "ecr_repository_arns" {
  description = "ECR repository ARNs the execution role may pull from. Leave empty to allow any repository in this account, which is still account-scoped but broader than necessary."
  type        = list(string)
  default     = []
}

variable "additional_task_role_policy_json" {
  description = "Extra IAM policy JSON attached to the task role, for the application's own AWS access (an uploads bucket, a queue). Kept as an explicit input so application permissions are reviewed rather than accumulating on a shared role."
  type        = string
  default     = null
}

variable "iam_permissions_boundary_arn" {
  description = "Permissions boundary attached to the task and execution roles. Required when the CI apply role enforces a boundary on role creation."
  type        = string
  default     = null
}

variable "tags" {
  description = "Additional tags merged onto every resource in this module, on top of provider default_tags."
  type        = map(string)
  default     = {}
}