# ---------------------------------------------------------------------------
# WAFv2 web ACL
#
# A merchant-facing platform is a standing target for credential stuffing, card
# testing and enumeration of merchant identifiers. The ALB security group can
# only reason about IP and port; WAF is the layer that can reason about the
# request.
#
# Rule order matters -- evaluation stops at the first terminating action:
#
#   10  rate limit          blunt volumetric control, cheapest to evaluate
#   20  IP reputation       known-malicious sources, drop before deeper checks
#   30  common rule set     OWASP-style generic protections
#   40  known bad inputs    exploit signatures
#   50  SQL injection       the specific risk for a database-backed platform
#
# Default action is Allow: this is a positive-security-model bolt-on to a public
# application, not an allow-list gateway.
# ---------------------------------------------------------------------------

locals {
  waf_enabled = var.enable_waf

  # Managed rule groups are the usual source of false positives -- a legitimate
  # merchant payload with SQL-looking text in a description field, for example.
  # Count mode records matches without blocking, so a new environment can be
  # tuned against real traffic before enforcement is switched on.
  managed_rule_override = var.waf_managed_rules_count_only ? "count" : "none"

  managed_rule_groups = [
    { name = "AWSManagedRulesAmazonIpReputationList", priority = 20 },
    { name = "AWSManagedRulesCommonRuleSet", priority = 30 },
    { name = "AWSManagedRulesKnownBadInputsRuleSet", priority = 40 },
    { name = "AWSManagedRulesSQLiRuleSet", priority = 50 },
  ]
}

resource "aws_wafv2_web_acl" "this" {
  count = local.waf_enabled ? 1 : 0

  name        = "${var.name_prefix}-web-acl"
  description = "Managed protections and rate limiting for ${var.name_prefix}"
  scope       = "REGIONAL"

  default_action {
    allow {}
  }

  # Volumetric protection first: it is the cheapest rule to evaluate and stops
  # the traffic most likely to be abusive in bulk.
  rule {
    name     = "rate-limit-per-ip"
    priority = 10

    action {
      block {}
    }

    statement {
      rate_based_statement {
        limit              = var.waf_rate_limit_per_5min
        aggregate_key_type = "IP"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${var.name_prefix}-rate-limit"
      sampled_requests_enabled   = true
    }
  }

  dynamic "rule" {
    for_each = { for g in local.managed_rule_groups : g.name => g }

    content {
      name     = rule.value.name
      priority = rule.value.priority

      # override_action applies to the group as a whole; the group's own rules
      # carry their individual actions.
      override_action {
        dynamic "none" {
          for_each = local.managed_rule_override == "none" ? [1] : []
          content {}
        }
        dynamic "count" {
          for_each = local.managed_rule_override == "count" ? [1] : []
          content {}
        }
      }

      statement {
        managed_rule_group_statement {
          name        = rule.value.name
          vendor_name = "AWS"
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = rule.value.name
        sampled_requests_enabled   = true
      }
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "${var.name_prefix}-web-acl"
    sampled_requests_enabled   = true
  }

  tags = merge(local.tags, { Name = "${var.name_prefix}-web-acl" })
}

resource "aws_wafv2_web_acl_association" "this" {
  count = local.waf_enabled ? 1 : 0

  resource_arn = aws_lb.this.arn
  web_acl_arn  = aws_wafv2_web_acl.this[0].arn
}

# ---------------------------------------------------------------------------
# WAF logging
#
# Without logs, a WAF block is invisible: there is no way to tell a blocked
# attack from a blocked customer. The log group name must start with
# "aws-waf-logs-" -- WAF rejects any other destination.
# ---------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "waf" {
  count = local.waf_enabled ? 1 : 0

  name              = "aws-waf-logs-${var.name_prefix}"
  retention_in_days = var.waf_log_retention_days
  kms_key_id        = var.kms_key_arn

  tags = merge(local.tags, { Name = "${var.name_prefix}-waf-logs" })
}

# CloudWatch Logs will not accept writes from the log-delivery service without
# a resource policy saying so. This policy is account/region-wide (AWS allows
# 10 per region), so it is scoped by log group name prefix rather than to one
# group.
data "aws_iam_policy_document" "waf_log_delivery" {
  count = local.waf_enabled ? 1 : 0

  statement {
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = ["arn:${data.aws_partition.current.partition}:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:aws-waf-logs-*:*"]

    principals {
      type        = "Service"
      identifiers = ["delivery.logs.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:${data.aws_partition.current.partition}:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:*"]
    }
  }
}

resource "aws_cloudwatch_log_resource_policy" "waf" {
  count = local.waf_enabled ? 1 : 0

  policy_name     = "${var.name_prefix}-waf-log-delivery"
  policy_document = one(data.aws_iam_policy_document.waf_log_delivery[*].json)
}

resource "aws_wafv2_web_acl_logging_configuration" "this" {
  count = local.waf_enabled ? 1 : 0

  resource_arn            = aws_wafv2_web_acl.this[0].arn
  log_destination_configs = [aws_cloudwatch_log_group.waf[0].arn]

  # WAF logs the full request. Credentials and session cookies must not land in
  # a log group that a wide group of engineers can read.
  redacted_fields {
    single_header {
      name = "authorization"
    }
  }

  redacted_fields {
    single_header {
      name = "cookie"
    }
  }

  redacted_fields {
    single_header {
      name = "x-api-key"
    }
  }

  depends_on = [aws_cloudwatch_log_resource_policy.waf]
}