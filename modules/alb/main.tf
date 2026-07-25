# ---------------------------------------------------------------------------
# Internet-facing Application Load Balancer
#
# This is the only component with a public address. It terminates TLS, applies
# WAF, and forwards to Fargate tasks in the private application subnets. The
# tasks themselves have no public IP and no inbound path from the internet.
# ---------------------------------------------------------------------------

locals {
  tags = merge(var.tags, { Component = "alb" })
}

resource "aws_security_group" "alb" {
  name        = "${var.name_prefix}-alb"
  description = "Public HTTPS ingress to the ${var.name_prefix} load balancer"
  vpc_id      = var.vpc_id

  tags = merge(local.tags, { Name = "${var.name_prefix}-sg-alb" })

  # A security group cannot be deleted while an ENI still references it, so any
  # change forcing replacement must create the new group first.
  lifecycle {
    create_before_destroy = true
  }
}

# Rules are separate resources rather than inline blocks. Inline rules make the
# security group authoritative over its entire rule set, which silently reverts
# anything added out of band and conflicts with rules other modules need to
# attach.
resource "aws_vpc_security_group_ingress_rule" "alb_https" {
  for_each = toset(var.allowed_ingress_cidrs)

  security_group_id = aws_security_group.alb.id
  description       = "HTTPS from ${each.key}"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = each.key

  tags = merge(local.tags, { Name = "${var.name_prefix}-alb-ingress-https" })
}

# Port 80 exists only to answer with a 301 to HTTPS. Closing it entirely would
# mean a plain http:// link fails silently rather than upgrading, which in
# practice pushes users toward pasting URLs into the wrong place.
resource "aws_vpc_security_group_ingress_rule" "alb_http_redirect" {
  for_each = toset(var.allowed_ingress_cidrs)

  security_group_id = aws_security_group.alb.id
  description       = "HTTP from ${each.key}, redirected to HTTPS"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = each.key

  tags = merge(local.tags, { Name = "${var.name_prefix}-alb-ingress-http" })
}

# The load balancer's egress rule is created by the ecs-service module, which
# holds both security group IDs and can therefore write the ALB -> task and
# task <- ALB rules without a dependency cycle between the two modules.

resource "aws_lb" "this" {
  name               = substr("${var.name_prefix}-alb", 0, 32)
  internal           = var.internal
  load_balancer_type = "application"
  subnets            = var.public_subnet_ids
  security_groups    = [aws_security_group.alb.id]

  enable_http2               = var.enable_http2
  idle_timeout               = var.idle_timeout
  enable_deletion_protection = var.enable_deletion_protection

  # Rejects requests carrying malformed headers instead of normalising them,
  # which closes the header-manipulation half of request smuggling.
  drop_invalid_header_fields = true

  # "strictest" makes the load balancer reject any request with an ambiguous
  # Content-Length/Transfer-Encoding combination rather than guessing. For a
  # payments-adjacent platform, failing the request is the right side of that
  # trade-off. See var.desync_mitigation_mode to relax it.
  desync_mitigation_mode = var.desync_mitigation_mode

  access_logs {
    bucket  = aws_s3_bucket.access_logs.id
    prefix  = "alb"
    enabled = true
  }

  tags = merge(local.tags, { Name = "${var.name_prefix}-alb" })
}

resource "aws_lb_target_group" "app" {
  name        = substr("${var.name_prefix}-app", 0, 32)
  port        = var.target_port
  protocol    = "HTTP"
  vpc_id      = var.vpc_id
  target_type = "ip" # required for Fargate awsvpc networking

  deregistration_delay = var.deregistration_delay

  # Requests to a merchant platform vary widely in cost (a dashboard render
  # versus a webhook ack). Least-outstanding-requests avoids sending new work to
  # a task already tied up on slow ones, which round robin cannot see.
  load_balancing_algorithm_type = "least_outstanding_requests"

  health_check {
    enabled             = true
    path                = var.health_check.path
    matcher             = var.health_check.matcher
    interval            = var.health_check.interval
    timeout             = var.health_check.timeout
    healthy_threshold   = var.health_check.healthy_threshold
    unhealthy_threshold = var.health_check.unhealthy_threshold
    protocol            = "HTTP"
    port                = "traffic-port"
  }

  tags = merge(local.tags, { Name = "${var.name_prefix}-tg-app" })

  # The target group cannot be destroyed while a listener forwards to it.
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"

    redirect {
      port        = "443"
      protocol    = "HTTPS"
      status_code = "HTTP_301"
    }
  }

  tags = merge(local.tags, { Name = "${var.name_prefix}-listener-http" })
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = var.ssl_policy
  certificate_arn   = var.certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }

  tags = merge(local.tags, { Name = "${var.name_prefix}-listener-https" })
}

# Additional merchant domains served over SNI on the same listener.
resource "aws_lb_listener_certificate" "additional" {
  for_each = toset(var.additional_certificate_arns)

  listener_arn    = aws_lb_listener.https.arn
  certificate_arn = each.key
}