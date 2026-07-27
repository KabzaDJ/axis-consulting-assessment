# Improvements

What I would add with more time, in the order I would do it. Effort estimates assume
familiarity with the codebase.

Ordering principle: **verify what already exists before adding anything new.** Half of
the highest-value work here is proving that configured controls actually work, not
building more of them. A backup that has never been restored and an alarm nobody
receives are both worth less than they appear on a checklist.

---

## Tier 1 — before real merchant traffic

These close gaps between "configured" and "working". None is large.

### 1. Restore a backup, in staging, and time it

**Effort:** half a day. **Why first:** an untested backup is a hypothesis. Until a
restore has been performed, the real RTO is unknown, which means the recovery plan is
unknown. This is the cheapest item on the list and the one most likely to be skipped.

Restore the latest production snapshot into a staging instance, time it end to end,
verify data integrity, and write the procedure down. Then repeat it quarterly, ideally
as an automated job that restores, runs a checksum query, and reports.

### 1a. Request a Fargate vCPU service quota increase

**Effort:** a support ticket, but with a lead time measured in days. **Why here:**
the default On-Demand Fargate vCPU quota on a new AWS account can be lower than
production's `max_capacity = 12` at 1 vCPU per task. If it is, autoscaling silently
fails to place tasks during exactly the traffic spike it exists to absorb, and the
failure surfaces as ECS service events rather than as a metric anyone is watching.

Check with
`aws service-quotas get-service-quota --service-code fargate --quota-code L-3032A538`
and request headroom well above `max_capacity`. This is infrastructure that cannot
be provisioned by Terraform and has a human turnaround time, which is why it
belongs before launch rather than during it.

The `<prefix>-ecs-at-max-capacity` alarm now covers the symptom, but an alarm is
not a substitute for having the capacity.

### 2. Route the critical SNS topic to a pager

**Effort:** an hour. Email is a starting point, not an on-call rotation. Add a
PagerDuty or Opsgenie HTTPS subscription to the critical topic and confirm end to end
that a triggered alarm reaches a phone. Note that AWS silently discards notifications
to unconfirmed email subscriptions — so "the alarm fired and nobody knew" is a real
failure mode already present.

### 3. Add RDS Proxy

**Effort:** half a day. Task count times per-task pool size is how PostgreSQL
connection limits get hit. With `max_capacity = 12` and a pool of 20, that is 240
connections before anything else connects — and it happens during the traffic spike,
which is the worst moment.

RDS Proxy also holds client connections during a failover, which shortens the
application-visible impact of the 60–120 second RDS failover window. It is the single
highest-value *addition* in this list.

*Trade-off:* ~$15/month per vCPU of the database instance, and it adds a hop that must
itself be monitored.

### 4. Load test, then set thresholds from data

**Effort:** two days including analysis. `max_capacity`, `db_max_connections`,
`waf_rate_limit_per_5min`, the alarm thresholds and the task sizing are reasonable
starting points from a specification, not measurements. A WAF rate limit set too low
blocks busy merchants whose staff share one NAT address; set too high it blocks
nothing.

Establish the request rate at which p95 latency degrades, the task count needed for
expected peak plus headroom, and the actual per-task connection count.

### 5. Complete the WAF Count → Block transition

**Effort:** a day spread over a week of observation. Review sampled requests for false
positives, add scoped rule exclusions, then set
`waf_managed_rules_count_only = false`. Until this is done the managed rules observe
rather than protect.

### 6. Confirm the error log pattern matches reality

**Effort:** an hour. `error_log_pattern` assumes structured JSON with a `level` field.
If the application logs differently, the filter matches nothing and the dashboard shows
coverage that does not exist. Verify against real log output.

### 7. Automate application credential rotation

**Effort:** a day. `aws_secretsmanager_secret_rotation` with the
`SecretsManagerRDSPostgreSQLRotationMultiUser` template, as a Lambda in the private
application subnets.

**Multi-user (alternating), not single-user.** Single-user rotation causes a brief
authentication failure window for pooled connections on every rotation — in a payments
context, that is failed requests. Alternating users keeps the old credential valid
while pools recycle. Costs one extra database role.

Rotation failures must alarm. A rotation that silently stops working leaves a
credential everyone believes is rotating.

### 8. Write runbooks

**Effort:** a day. One per critical alarm: what it means, what to check first, what the
likely causes are, and what to do. The dashboard already has a text widget pointing at
`docs/` — it needs the documents to exist. At 3am, the difference between "the
dashboard says what is wrong" and "the runbook says what to do" is the whole
difference.

---

## Tier 2 — first month

### 9. Three availability zones

**Effort:** one line, plus a plan review. `az_count = 3` reduces capacity loss during
an AZ failure from 50% to 33%. The address plan already reserves the space and subnets
key off AZ name, so existing subnets are not renumbered.

*Cost:* one more NAT gateway (~$32/month) and, if interface endpoints stay enabled, a
third endpoint ENI per service (~$56/month).

### 10. Cross-region snapshot copies

**Effort:** half a day. AWS Backup with a cross-region copy rule. This turns "we have
lost the region and the data" into "we have lost the region" — a materially different
conversation, for a small cost. It is the cheapest meaningful step toward regional
resilience and does not require the full multi-region design conversation.

Note the KMS implication: the destination region needs its own key, and the source key
policy must permit the copy. The `data` key policy already has a `ViaService`-scoped
statement anticipating this.

### 10a. Real-time detection of out-of-band changes

**Effort:** half a day. An EventBridge rule on CloudTrail management events, firing
when a mutating API call's `userIdentity.arn` is not the Terraform apply role, into
the warning SNS topic.

The preventive control (the console mutation guardrail in
`bootstrap/guardrails.tf`) and the scheduled drift plan already exist. The gap
between them is time: the scheduled plan runs each weekday morning, so an
out-of-band change made at 09:00 is not noticed until the next day. This closes
that to minutes and, unlike a plan diff, tells you *who* made the change without
anyone having to search CloudTrail.

Left out of this repository deliberately: it depends on an organisation trail
existing, and it belongs in the security baseline alongside CloudTrail, GuardDuty
and Config rather than in the application platform's stack.

### 10b. Attach the guardrail as an SCP

**Effort:** an hour, once AWS Organizations exists. `bootstrap` already outputs the
policy in SCP-ready form (`console_mutation_scp_json`).

As an IAM policy it only binds the roles it is attached to, and an administrator
can detach it. As an SCP it binds every principal in the account including root and
cannot be removed from inside the account. Same document, materially different
strength — this is the single highest-value change once Organizations is in place.

### 10c. Tamper-evident logs, and state bucket replication

**Effort:** half a day each.

**S3 Object Lock** in governance mode on the ALB access log bucket. Access logs are
the forensic record of an abuse investigation, and right now someone with delete
permission on the bucket can remove the evidence. Object Lock must be enabled at
bucket creation, so this is a bucket replacement rather than an edit — worth
scheduling deliberately. Note that versioning alone (which a scanner will suggest)
does not achieve this; a delete-marker plus version deletion still removes the
object.

**Cross-region replication on the Terraform state bucket.** State is versioned with
90 days of history, which covers a bad apply but not the loss of the region or of
the bucket itself. Checkov flags this (`CKV_AWS_144`) and it is currently skipped;
the skip is honest but the finding is reasonable.

### 11. CodeDeploy blue/green with canary shifting

**Effort:** two days. The deployment circuit breaker only catches tasks that fail to
*start*. A build that starts cleanly and returns 500s to 10% of traffic needs
metric-based rollback, and that is the main gap in the current deployment story.

Shift 10% of traffic for 5 minutes with CloudWatch alarms as the rollback trigger, then
the remainder. Requires a second target group and changes the ECS service's deployment
controller.

### 12. Migrations as a separate, prior pipeline step

**Effort:** a day, mostly convention. Schema changes must be backwards-compatible and
applied *before* the code that needs them, as a one-off ECS task using the master
credentials. Otherwise a rolling deploy runs old and new code against one schema, and
the circuit breaker cannot help — rolling back the code does not roll back the
migration.

This is the most common way a "safe" deployment strategy fails in practice, and it is a
process gap rather than a Terraform gap.

### 13. Structured tracing

**Effort:** two days including application changes. AWS X-Ray or an OpenTelemetry
sidecar. Metrics tell you the p95 is bad; traces tell you which downstream call is
responsible. For a platform calling external payment providers, "is it us or them" is
the question that comes up most often and is hardest to answer from metrics alone.

### 14. Container image scanning and a supply chain gate

**Effort:** a day. ECR enhanced scanning (Inspector) with a CI gate on critical
findings, image signing with Cosign, and immutable ECR tags. The infrastructure is
hardened; the image is currently trusted on the basis that it came from our registry.

### 15. Cost visibility

**Effort:** half a day. Activate `CostCentre`, `Project` and `Environment` as cost
allocation tags in Billing — until that is done they are labels, not report dimensions.
Add AWS Budgets with anomaly detection alerting to the warning topic. Consider
Infracost in CI so a pull request shows its monthly cost delta at review time, which
changes the conversation from "is this correct" to "is this worth it".

---

## Tier 3 — as the platform grows

### 16. IAM database authentication

**Effort:** two days including application changes. Removes the stored database
password entirely: the application generates a 15-minute auth token signed with its
task role. No secret to rotate, nothing in Terraform state, and access revoked by
changing an IAM policy rather than by rotating a credential.

`iam_database_authentication_enabled` is already true and the bootstrap SQL already
includes `GRANT rds_iam`, so the infrastructure side is done. The work is on the
application's connection handling: the 15-minute token lifetime has to be handled by
the pool, and there is a per-connection signing cost.

### 17. AWS Network Firewall with domain allow-listing

**Effort:** two days. Replaces `443 → 0.0.0.0/0` egress with an explicit list of
permitted destinations. This is the remaining broad grant in the design and the path a
compromised container would use to exfiltrate data.

Deliberately not day one: a too-narrow egress rule breaks the platform in ways that are
hard to diagnose, and the real dependency list is not known until the application has
run in production for a while. ~$300/month plus data processing, so it needs a reason
beyond tidiness.

### 18. End-to-end TLS

**Effort:** a day plus application changes. ACM Private CA certificate in the container
and an HTTPS target group. Currently TLS terminates at the load balancer and the hop to
the task is plain HTTP across AWS-managed network inside one VPC — a reasonable
baseline, and insufficient if a compliance scope requires encryption in transit
*within* the VPC.

### 19. Read replicas

**Effort:** a day, plus application changes to route reads. Worth doing when read load
is genuinely the constraint, and not before: a replica adds a replication lag failure
mode and application code that has to reason about staleness. Measure first.

### 20. Policy as code

**Effort:** two days. OPA/Conftest or Sentinel policies in CI: no `0.0.0.0/0` ingress
except on the ALB security group, no unencrypted storage, mandatory tags, no IAM
wildcards outside a documented allow-list. The platform module's preconditions cover
production safety settings; this covers the shape of new resources anyone adds later.

### 21. Terraform tests

**Effort:** two days. `terraform test` with `command = plan` assertions — that the
database security group has exactly one ingress rule, that no subnet in the app tier
has `map_public_ip_on_launch`, that production preconditions actually fail when
violated. Faster than a real apply and catches regressions that `validate` cannot see.

### 22. Drift detection — partially delivered, finish the loop

**Status:** the scheduled plan-only check already exists in
`.github/workflows/drift.yml`; it runs each weekday and opens or updates a GitHub
issue. What is missing is routing the same signal to the warning SNS topic, so drift
reaches the on-call channel rather than only the repository, and a monthly report of
how often drift occurs — a rising rate is the real signal that the guardrail is being
worked around.

**Effort:** two hours.

### 23. Multi-account with AWS Organizations

**Effort:** a week or more, mostly organisational. Accounts per environment, SCPs
denying out-of-policy regions and services, the state bucket and CI roles in a shared
management account, `assume_role` in each environment's provider block, and IAM
Identity Center for human access.

An account is AWS's only hard blast-radius boundary — service quotas, IAM mistakes and
runaway spend are all account-scoped. The directory structure here is already the right
shape for the move; nothing about the module structure changes.

### 24. Regional resilience

**Effort:** a project, not a task. Cross-region read replica, Route 53 health-check
failover, and a tested promotion procedure. This starts as a business conversation
about acceptable RPO and RTO, and about who is authorised to declare a failover. The
technical work is the easier half.

---

## Explicitly out of scope

Not oversights — decisions.

| | Why not |
|---|---|
| **EKS** | The complexity is not justified by one containerised service. Revisit when there are many teams deploying many services, or a genuine need for custom scheduling or a service mesh. |
| **Multi-region active-active** | A different design, not an increment on this one. Needs a business RPO/RTO decision first. |
| **Service mesh** | Solves service-to-service concerns. There is one service. |
| **Self-hosted PostgreSQL on EC2** | Trading a managed failover, backup and patching story for an operational burden, to save money that a Reserved Instance saves without the burden. |
| **Aurora** | Better failover and read scaling, and the brief specifies RDS. Worth revisiting when read scaling is the actual constraint. |
| **CI/CD for the application** | This repository owns infrastructure. The application pipeline is a separate concern with a separate lifecycle; the seam is the `container_image` variable. |
| **Terraform Cloud / Spacelift** | Real value (state, policy, drift detection, a plan UI) for real cost and another vendor. The GitHub Actions plus S3 approach here is sufficient at this size, and the migration path stays open. |