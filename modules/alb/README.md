# Module: alb

The platform's only public entry point: TLS termination, WAF, and forwarding to
Fargate tasks in the private application subnets.

## What it creates

- Internet-facing Application Load Balancer with deletion protection, HTTP/2,
  and invalid-header dropping.
- Security group permitting only 80 and 443 inbound.
- HTTP listener that does nothing but 301 to HTTPS; HTTPS listener on TLS 1.2/1.3.
- IP-type target group (required for `awsvpc`) with health checks.
- S3 access log bucket: SSE-S3, public access blocked, TLS-only, lifecycle to IA
  then expiry.
- Optional WAFv2 web ACL with rate limiting and four AWS managed rule groups,
  plus request logging with credentials redacted.

## Design notes

**TLS is not optional.** `certificate_arn` is a required variable with a
validation rule. There is no `enable_https = false` path, because that flag
inevitably ends up set in production "temporarily". The certificate must be
validated in the same region as the load balancer.

**`target_type = "ip"`.** Fargate tasks use `awsvpc` networking and get their own
ENI, so they register by IP. `instance` targets would not work at all.

**`least_outstanding_requests` over round robin.** Requests to a merchant
platform vary widely in cost — rendering a settlement dashboard versus
acknowledging a webhook. Round robin cannot see that a task is already tied up
on slow work; least-outstanding-requests can.

**`desync_mitigation_mode = "strictest"`.** Requests with ambiguous
`Content-Length`/`Transfer-Encoding` framing are rejected rather than normalised.
For payments-adjacent traffic, failing the request is the right side of that
trade-off. Relax to `defensive` (AWS's default) if legacy clients break.

**Two timeouts that must agree.** `idle_timeout` (default 60s) must be lower than
the application's own server timeout. If the application gives up first, the ALB
forwards to a connection the backend has already closed and clients see
intermittent 502s. Likewise `deregistration_delay` must exceed the longest
expected request, or every deploy truncates in-flight work.

**Health check scope.** `/healthz` should verify the process is serving and
nothing more. A health check that also asserts on database reachability converts
a brief database blip into every task being pulled from the target group at once
— a full outage instead of a degraded one. Check dependencies on a separate
`/readyz` that alarms rather than one that deregisters.

**Egress rule lives elsewhere.** This module creates the ALB security group but
not its egress rule. The `ecs-service` module holds both security group IDs and
writes the ALB→task and task←ALB rules together, which avoids a dependency cycle
between the two modules.

## WAF rollout

`waf_managed_rules_count_only = true` puts the managed rule groups in Count mode:
matches are recorded, nothing is blocked. Managed rule groups do produce false
positives — a merchant description field containing SQL-looking text is the
classic one. Run in Count mode, review sampled requests in the WAF console, add
scoped exclusions, then switch to Block. Going straight to Block on a new
environment risks blocking real customers on day one.

`waf_rate_limit_per_5min` defaults to 2000. Set it from observed peak legitimate
traffic. Too low breaks busy merchants whose staff share one NAT address.

## Access log encryption

The bucket uses SSE-S3 (AES256) rather than the platform CMK, because ALB access
log delivery does not support buckets encrypted with a customer-managed KMS key.
Data is still encrypted at rest, with an AWS-managed key.

If access logs never appear in the bucket, set
`use_legacy_elb_log_delivery_principal = true`. AWS grants log delivery to the
regional ELB service account in regions launched before August 2022, and to the
`logdelivery.elasticloadbalancing.amazonaws.com` service principal in newer
ones. The service principal is always granted; the legacy account is opt-in.