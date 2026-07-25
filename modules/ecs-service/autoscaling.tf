# ---------------------------------------------------------------------------
# Application Auto Scaling
#
# Two target-tracking policies, because neither signal is sufficient alone:
#
#   CPU              catches compute-bound load. Misses a task that is saturated
#                    on database connections or waiting on a payment provider
#                    while CPU sits at 20%.
#   requests/target  catches that case. Reacts to arriving work rather than to
#                    the symptom of processing it.
#
# When both policies are attached, Application Auto Scaling takes the largest
# capacity either one asks for, so they cannot fight each other.
# ---------------------------------------------------------------------------

resource "aws_appautoscaling_target" "ecs" {
  service_namespace  = "ecs"
  resource_id        = "service/${aws_ecs_cluster.this.name}/${aws_ecs_service.this.name}"
  scalable_dimension = "ecs:service:DesiredCount"
  min_capacity       = var.min_capacity
  max_capacity       = var.max_capacity

  tags = merge(local.tags, { Name = "${var.name_prefix}-autoscaling-target" })
}

resource "aws_appautoscaling_policy" "cpu" {
  name               = "${var.name_prefix}-cpu-target-tracking"
  policy_type        = "TargetTrackingScaling"
  service_namespace  = aws_appautoscaling_target.ecs.service_namespace
  resource_id        = aws_appautoscaling_target.ecs.resource_id
  scalable_dimension = aws_appautoscaling_target.ecs.scalable_dimension

  target_tracking_scaling_policy_configuration {
    target_value = var.cpu_target_utilisation

    predefined_metric_specification {
      predefined_metric_type = "ECSServiceAverageCPUUtilization"
    }

    # Scale out fast, scale in slowly. Adding a task costs money; removing one
    # too eagerly during a lull costs availability when traffic returns, and a
    # Fargate task takes tens of seconds to become useful.
    scale_out_cooldown = var.scale_out_cooldown
    scale_in_cooldown  = var.scale_in_cooldown
  }
}

resource "aws_appautoscaling_policy" "requests_per_target" {
  count = var.requests_per_target_target != null ? 1 : 0

  name               = "${var.name_prefix}-requests-target-tracking"
  policy_type        = "TargetTrackingScaling"
  service_namespace  = aws_appautoscaling_target.ecs.service_namespace
  resource_id        = aws_appautoscaling_target.ecs.resource_id
  scalable_dimension = aws_appautoscaling_target.ecs.scalable_dimension

  target_tracking_scaling_policy_configuration {
    target_value = var.requests_per_target_target

    predefined_metric_specification {
      predefined_metric_type = "ALBRequestCountPerTarget"

      # The load balancer and target group ARN suffixes, joined -- this is the
      # exact identifier format Application Auto Scaling expects.
      resource_label = "${var.alb_arn_suffix}/${var.target_group_arn_suffix}"
    }

    scale_out_cooldown = var.scale_out_cooldown
    scale_in_cooldown  = var.scale_in_cooldown
  }
}