# ---------------------------------------------------------------------------
# Operational dashboard
#
# Laid out to answer the on-call questions in order:
#   1. Are customers affected?        traffic, error rate, latency
#   2. Is the application coping?     tasks, CPU, memory
#   3. Is the database the cause?     CPU, connections, latency, memory
#   4. Where are the errors?          the actual log lines
#
# The last widget matters more than it looks: having the error log on the same
# page as the graphs removes a context switch at the worst possible moment.
# ---------------------------------------------------------------------------

locals {
  dashboard_body = jsonencode({
    widgets = [
      {
        type   = "text"
        x      = 0
        y      = 0
        width  = 24
        height = 2
        properties = {
          markdown = join("", [
            "# ${var.name_prefix}\n",
            "**Customer impact** is the top row. **Application health** is the second. ",
            "**Database** is the third. Errors are at the bottom.\n",
            "Runbook: `docs/` in the infrastructure repository.",
          ])
        }
      },

      # --- Row 1: customer impact -----------------------------------------
      {
        type   = "metric"
        x      = 0
        y      = 2
        width  = 8
        height = 6
        properties = {
          title  = "Requests and errors"
          region = data.aws_region.current.name
          view   = "timeSeries"
          period = 60
          stat   = "Sum"
          metrics = [
            ["AWS/ApplicationELB", "RequestCount", "LoadBalancer", var.alb_arn_suffix, { label = "Requests" }],
            [".", "HTTPCode_Target_5XX_Count", ".", ".", { label = "Target 5xx", color = "#d13212" }],
            [".", "HTTPCode_Target_4XX_Count", ".", ".", { label = "Target 4xx", color = "#ff7f0e" }],
            [".", "HTTPCode_ELB_5XX_Count", ".", ".", { label = "ELB 5xx", color = "#7f0000" }],
          ]
        }
      },
      {
        type   = "metric"
        x      = 8
        y      = 2
        width  = 8
        height = 6
        properties = {
          title  = "Target response time"
          region = data.aws_region.current.name
          view   = "timeSeries"
          period = 60
          metrics = [
            ["AWS/ApplicationELB", "TargetResponseTime", "LoadBalancer", var.alb_arn_suffix, { stat = "p50", label = "p50" }],
            ["...", { stat = "p95", label = "p95" }],
            ["...", { stat = "p99", label = "p99" }],
          ]
          yAxis = {
            left = { label = "Seconds", showUnits = false }
          }
          annotations = {
            horizontal = [{
              label = "p95 alarm"
              value = var.alb_p95_latency_seconds
              color = "#d13212"
            }]
          }
        }
      },
      {
        type   = "metric"
        x      = 16
        y      = 2
        width  = 8
        height = 6
        properties = {
          title  = "Target health"
          region = data.aws_region.current.name
          view   = "timeSeries"
          period = 60
          stat   = "Average"
          metrics = [
            ["AWS/ApplicationELB", "HealthyHostCount", "LoadBalancer", var.alb_arn_suffix, "TargetGroup", var.target_group_arn_suffix, { label = "Healthy", color = "#2ca02c" }],
            [".", "UnHealthyHostCount", ".", ".", ".", ".", { label = "Unhealthy", color = "#d13212" }],
          ]
        }
      },

      # --- Row 2: application ---------------------------------------------
      {
        type   = "metric"
        x      = 0
        y      = 8
        width  = 12
        height = 6
        properties = {
          title  = "Service CPU and memory"
          region = data.aws_region.current.name
          view   = "timeSeries"
          period = 60
          stat   = "Average"
          metrics = [
            ["AWS/ECS", "CPUUtilization", "ClusterName", var.ecs_cluster_name, "ServiceName", var.ecs_service_name, { label = "CPU %" }],
            [".", "MemoryUtilization", ".", ".", ".", ".", { label = "Memory %" }],
          ]
          yAxis = {
            left = { min = 0, max = 100, label = "Percent", showUnits = false }
          }
          annotations = {
            horizontal = [{
              label = "CPU alarm"
              value = var.ecs_cpu_high_percent
              color = "#d13212"
            }]
          }
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 8
        width  = 12
        height = 6
        properties = {
          title  = "Running tasks"
          region = data.aws_region.current.name
          view   = "timeSeries"
          period = 60
          stat   = "Average"
          metrics = var.container_insights_enabled ? [
            ["ECS/ContainerInsights", "RunningTaskCount", "ClusterName", var.ecs_cluster_name, "ServiceName", var.ecs_service_name, { label = "Running" }],
            [".", "DesiredTaskCount", ".", ".", ".", ".", { label = "Desired" }],
            [".", "PendingTaskCount", ".", ".", ".", ".", { label = "Pending" }],
            ] : [
            ["AWS/ApplicationELB", "HealthyHostCount", "LoadBalancer", var.alb_arn_suffix, "TargetGroup", var.target_group_arn_suffix, { label = "Healthy targets (Container Insights disabled)" }],
          ]
          annotations = {
            horizontal = [{
              label = "Autoscaling minimum"
              value = var.ecs_min_running_tasks
              color = "#ff7f0e"
            }]
          }
        }
      },

      # --- Row 3: database ------------------------------------------------
      {
        type   = "metric"
        x      = 0
        y      = 14
        width  = 8
        height = 6
        properties = {
          title  = "Database CPU and connections"
          region = data.aws_region.current.name
          view   = "timeSeries"
          period = 60
          metrics = [
            ["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", var.db_instance_id, { stat = "Average", label = "CPU %" }],
            [".", "DatabaseConnections", ".", ".", { stat = "Maximum", label = "Connections", yAxis = "right" }],
          ]
        }
      },
      {
        type   = "metric"
        x      = 8
        y      = 14
        width  = 8
        height = 6
        properties = {
          title  = "Database latency"
          region = data.aws_region.current.name
          view   = "timeSeries"
          period = 60
          stat   = "Average"
          metrics = [
            ["AWS/RDS", "ReadLatency", "DBInstanceIdentifier", var.db_instance_id, { label = "Read" }],
            [".", "WriteLatency", ".", ".", { label = "Write" }],
          ]
          yAxis = {
            left = { label = "Seconds", showUnits = false }
          }
        }
      },
      {
        type   = "metric"
        x      = 16
        y      = 14
        width  = 8
        height = 6
        properties = {
          title  = "Database storage and memory"
          region = data.aws_region.current.name
          view   = "timeSeries"
          period = 300
          stat   = "Minimum"
          metrics = [
            ["AWS/RDS", "FreeStorageSpace", "DBInstanceIdentifier", var.db_instance_id, { label = "Free storage" }],
            [".", "FreeableMemory", ".", ".", { label = "Freeable memory" }],
          ]
        }
      },

      # --- Row 4: the actual errors ---------------------------------------
      {
        type   = "log"
        x      = 0
        y      = 20
        width  = 24
        height = 6
        properties = {
          title  = "Recent application errors"
          region = data.aws_region.current.name
          view   = "table"
          query = join("", [
            "SOURCE '${var.application_log_group_name}'",
            " | fields @timestamp, @message",
            " | sort @timestamp desc",
            " | limit 50",
          ])
        }
      },
    ]
  })
}

resource "aws_cloudwatch_dashboard" "this" {
  count = var.enable_dashboard ? 1 : 0

  dashboard_name = "${var.name_prefix}-overview"
  dashboard_body = local.dashboard_body
}