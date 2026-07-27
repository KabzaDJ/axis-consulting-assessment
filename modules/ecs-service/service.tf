# ---------------------------------------------------------------------------
# Task definition and service
# ---------------------------------------------------------------------------

locals {
  container_definition = {
    name      = var.container_name
    image     = var.container_image
    essential = true

    portMappings = [{
      name          = "http"
      containerPort = var.container_port
      protocol      = "tcp"
      appProtocol   = "http"
    }]

    # Non-secret configuration only. Anything sensitive goes through `secrets`
    # below, which the agent resolves at task start -- so the value never
    # appears in the task definition, in `describe-task-definition` output, or
    # in Terraform state.
    environment = [
      for k, v in var.environment_variables : {
        name  = k
        value = v
      }
    ]

    secrets = [
      for k, v in var.secret_references : {
        name      = k
        valueFrom = v
      }
    ]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.app.name
        "awslogs-region"        = data.aws_region.current.name
        "awslogs-stream-prefix" = var.container_name
        # Non-blocking delivery: the container is not stalled when the log
        # driver is backpressured, at the cost of dropping events if the buffer
        # fills. For a request-serving process, blocking on logging is the worse
        # failure. This does NOT combine multi-line stack traces into one event
        # -- that needs a log router (FireLens/Fluent Bit) with a multiline
        # parser, or structured single-line JSON from the application.
        "mode"            = "non-blocking"
        "max-buffer-size" = "4m"
      }
    }

    readonlyRootFilesystem = var.readonly_root_filesystem
    user                   = var.container_user

    # A read-only root filesystem still needs somewhere to write. This is an
    # ephemeral task-local volume, discarded when the task stops.
    mountPoints = var.readonly_root_filesystem ? [{
      sourceVolume  = "tmp"
      containerPath = "/tmp"
      readOnly      = false
    }] : []

    # PID 1 in a container does not reap zombies or forward signals by default.
    # The init process makes SIGTERM on deployment actually reach the
    # application, which is what allows graceful connection draining.
    linuxParameters = {
      initProcessEnabled = true
    }

    stopTimeout = var.stop_timeout

    healthCheck = var.container_health_check_command == null ? null : {
      command     = var.container_health_check_command
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 60
    }
  }
}

resource "aws_ecs_task_definition" "app" {
  family                   = "${var.name_prefix}-${var.container_name}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.task_cpu
  memory                   = var.task_memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  dynamic "volume" {
    for_each = var.readonly_root_filesystem ? [1] : []

    content {
      name = "tmp"
    }
  }

  # jsonencode of a single-element list, with nulls stripped so an unset
  # healthCheck does not appear as an explicit null the ECS API rejects.
  container_definitions = jsonencode([
    { for k, v in local.container_definition : k => v if v != null }
  ])

  tags = merge(local.tags, { Name = "${var.name_prefix}-${var.container_name}" })
}

resource "aws_ecs_service" "this" {
  name            = "${var.name_prefix}-${var.container_name}"
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.app.arn
  desired_count   = var.desired_count

  platform_version = "LATEST"

  # Tasks inherit the service's tags, so per-task cost allocation and filtering
  # work without tagging tasks separately.
  propagate_tags = "SERVICE"

  # Adds the AWS-managed aws:ecs:clusterName and aws:ecs:serviceName tags to
  # tasks. These are what let Cost Explorer break Fargate spend down by service
  # rather than reporting one undifferentiated ECS line.
  enable_ecs_managed_tags = true

  enable_execute_command = var.enable_execute_command

  health_check_grace_period_seconds  = var.health_check_grace_period
  deployment_minimum_healthy_percent = var.deployment_minimum_healthy_percent
  deployment_maximum_percent         = var.deployment_maximum_percent

  # The safety net for a bad deployment. ECS watches whether new tasks reach a
  # steady state; if they do not, it stops the deployment and puts the previous
  # task definition back, without anyone being paged. This is why the default
  # deployment controller is sufficient for a baseline -- see README.md for when
  # to move to CodeDeploy blue/green.
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets         = var.subnet_ids
    security_groups = [aws_security_group.app.id]

    # Tasks run in private subnets and reach the internet through NAT. A public
    # IP here would both be pointless (no route from a private subnet) and, in a
    # public subnet, would put the application directly on the internet.
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = var.target_group_arn
    container_name   = var.container_name
    container_port   = var.container_port
  }

  capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = var.fargate_weight
    base              = var.fargate_base
  }

  dynamic "capacity_provider_strategy" {
    for_each = var.fargate_spot_weight > 0 ? [1] : []

    content {
      capacity_provider = "FARGATE_SPOT"
      weight            = var.fargate_spot_weight
      base              = 0
    }
  }

  # In CI this makes a failed deployment fail the pipeline. Without it, apply
  # reports success while the circuit breaker is still rolling back, and the
  # pipeline goes green on a deployment that did not happen.
  wait_for_steady_state = var.wait_for_steady_state

  tags = merge(local.tags, { Name = "${var.name_prefix}-${var.container_name}" })

  lifecycle {
    # Application Auto Scaling owns the task count at runtime. Without this,
    # every plan would try to reset it to var.desired_count -- reverting a
    # scale-out in the middle of a traffic peak.
    ignore_changes = [desired_count]
  }

  # The execution role's policy must exist before the first task is placed, or
  # the initial deployment fails on an image pull.
  depends_on = [
    aws_iam_role_policy.execution,
    aws_ecs_cluster_capacity_providers.this,
  ]
}