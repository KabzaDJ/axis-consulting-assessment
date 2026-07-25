# Discussion questions

The eight questions from the candidate brief.

---

## 1. How does traffic flow from the internet to the application and database?

**Inbound, six steps at the boundary:**

1. **DNS.** A Route 53 alias record resolves `merchant.example.com` to the load
   balancer's AWS-managed addresses.
2. **TLS termination** at the ALB against the ACM certificate, using
   `ELBSecurityPolicy-TLS13-1-2-2021-06` — TLS 1.2 and 1.3 only, because 1.0 and 1.1
   fail PCI DSS. A request arriving on port 80 gets a 301 and never reaches the
   application.
3. **WAF evaluation**, in rule-priority order: rate limit (cheapest to evaluate, and
   stops the traffic most likely to be abusive in bulk), IP reputation, common rule
   set, known bad inputs, SQL injection. Evaluation stops at the first terminating
   action.
4. **Target selection** using `least_outstanding_requests` rather than round robin.
   Requests to a merchant platform vary widely in cost — rendering a settlement
   dashboard versus acknowledging a webhook — and round robin cannot see that a task
   is already tied up on slow work.
5. **Forward over HTTP 8080** to a task ENI's private IP. The target group is
   `target_type = "ip"`, which is required for `awsvpc` networking. The task's
   security group permits ingress *only* from the ALB's security group — referenced
   by group ID, not CIDR, so it cannot accidentally match anything else in the same
   address range.
6. **Access log line** written to S3.

**To the database:** the task opens a connection to the RDS writer endpoint on 5432.
Three things have to be true: the endpoint only resolves inside the VPC; the database
security group's only ingress rule references the application security group; and the
subnet NACL permits 5432 from the application subnets and nothing else.
`rds.force_ssl = 1` means a non-TLS connection is rejected outright rather than
silently accepted.

**Credentials are already in place before the first request.** At task start the ECS
agent, using the *execution* role, resolves `DB_USER` and `DB_PASSWORD` from Secrets
Manager. The values are injected as environment variables into the running container
and never appear in the task definition, in `describe-task-definition` output, or in
Terraform state.

**Outbound**, for an external payment provider: security group egress permits 443,
the AZ's route table sends `0.0.0.0/0` to the NAT gateway *in the same AZ*, the NAT
gateway source-NATs to its Elastic IP, and the internet gateway forwards it. The
provider sees a stable EIP it can allow-list. Nothing inbound is opened — NAT is
outbound-only by construction.

For an AWS API call in production, private DNS resolves the service endpoint to an
interface VPC endpoint ENI in the same subnet, and the request never leaves the VPC
at all.

Sequence diagrams: [architecture.md](architecture.md#request-walkthrough).

---

## 2. What is public and what is private?

**Public — exactly one thing accepts connections from the internet:** the
Application Load Balancer, on 443 and 80. Port 80 exists only to issue a 301.

**Has a public IP but accepts nothing:** the NAT gateways. Outbound-only by
construction; there is no inbound path to open.

**Private:**

| | Public IP | Route to internet |
|---|---|---|
| Fargate tasks | no (`assign_public_ip = false`) | outbound only, via NAT |
| Interface VPC endpoints | no | none — they are the destination |
| RDS PostgreSQL | no (`publicly_accessible = false`) | **none at all** |
| ALB access log bucket | — | public access blocked |

**The important distinction:** "private" here is enforced by *routing*, not only by
security groups. Security groups say who may connect; the route table says whether a
path exists. The database route table holds only the implicit local route, so even a
permissive security group on RDS cannot produce an internet-reachable database. That
is why there are four independent controls on the database rather than one.

The public subnets are named for what may live in them, not for what happens to be
there. Only load balancers and NAT gateways are placed there, and
`map_public_ip_on_launch = false` means anything that lands there by mistake does not
get an address.

---

## 3. How would you rotate database credentials?

There are two credentials, with deliberately different mechanisms.

**Master credentials — already automatic.** `manage_master_user_password = true` has
RDS generate the password, store it in Secrets Manager under our CMK, and rotate it
on AWS's schedule. Terraform never sees the value, so there is nothing to rotate *in
this repository*, and no code to maintain. These credentials are for migrations and
administration only.

**Application credentials — the honest current state.** Terraform generates the
initial password into Secrets Manager. Rotation is **not yet automated**; that is the
top item in [improvements.md](improvements.md). What is already in place to make
adding it a no-op here:

- `ignore_changes = [secret_string]` on the secret version, so whatever rotation
  writes is authoritative and Terraform will not overwrite it on the next apply.
- The secret uses the same JSON shape as AWS's RDS-managed secrets
  (`{engine, host, port, dbname, username, password}`), so a rotation Lambda written
  against one works against the other.
- The application reads the secret by ARN at task start, so it picks up a rotated
  value on its next task replacement without a code change.

**How I would implement it:**
`aws_secretsmanager_secret_rotation` with the AWS-provided
`SecretsManagerRDSPostgreSQLRotationMultiUser` template, deployed as a Lambda in the
private application subnets with a security group permitting 5432 to the database.

**Multi-user (alternating) rather than single-user, and this matters.** Single-user
rotation changes the password on the one role the application is using. Any pooled
connection that reconnects between the change and the application picking up the new
value gets an authentication failure — a brief error window on every rotation, which
in a payments context means failed requests. Alternating-users rotation maintains two
roles and swaps between them: the old credential stays valid while pools recycle, so
rotation is genuinely zero-downtime. It costs one extra database role and a slightly
more involved bootstrap.

**Cadence:** 30 days for the application role, which is short enough to limit the
value of a leaked credential and long enough that rotation failures are noticed
rather than absorbed. Rotation failures must alarm — a rotation that silently stops
working leaves a credential that everyone believes is rotating.

**The end state removes the question.** `iam_database_authentication_enabled` is
already true and the bootstrap SQL already includes `GRANT rds_iam`. Once the
application generates an auth token with its task role, there is no stored password
to rotate, no secret in state, and access is revoked by changing an IAM policy rather
than by rotating a credential. The trade-off is a 15-minute token lifetime that the
connection pool must handle, and a per-connection signing cost — which is why it is
an improvement rather than the baseline.

**If a credential is believed compromised**, rotation is not the first step:
`aws secretsmanager rotate-secret --rotate-immediately`, then revoke existing
sessions in PostgreSQL with `pg_terminate_backend`, because rotating the password does
not close connections already authenticated with it.

---

## 4. How would you deploy application changes safely?

**What is implemented:**

A rolling deployment with `minimum_healthy_percent = 100` and
`maximum_percent = 200`. A full parallel set of new tasks starts and must pass ALB
health checks before any old task is stopped, so there is no reduced-capacity window.

`deployment_circuit_breaker` with `rollback = true` is the safety net: ECS watches
whether the new tasks reach a steady state, and if they do not, it stops the
deployment and restores the previous task definition — automatically, without anyone
being paged.

`wait_for_steady_state = true` makes `terraform apply` block until the service
settles. Without it, apply reports success while the circuit breaker is still rolling
back, and CI goes green on a deployment that did not happen. This is a small setting
with a large effect on whether the pipeline tells the truth.

**Around the deployment:**

- `stop_timeout = 30` with `initProcessEnabled` so SIGTERM actually reaches the
  application and in-flight requests finish. Without the init process, PID 1 in a
  container does not forward signals, and "graceful shutdown" is a fiction.
- `deregistration_delay = 30` on the target group, which must exceed the longest
  expected request or every deploy truncates work.
- `health_check_grace_period = 60`, which must cover worst-case start-up or slow
  tasks are killed in a loop that looks like a crash.
- `:latest` is rejected by a variable validation. A mutable tag makes the running
  version unknowable and rollback impossible.

**The pipeline:** plan on every pull request against *both* environments — so a
change to a shared module shows its production effect even when the PR only mentions
staging — then apply from `main`, gated on a protected GitHub Environment. The
approval is enforced by IAM, not just by workflow logic: the AWS apply role's trust
policy only accepts OIDC tokens carrying `environment:<name>`, so it cannot be
bypassed by pushing a branch.

**Rollback** is `terraform apply` with the previous image reference, because Terraform
owns the task definition. That makes the rollback path the same as the deploy path and
the audit trail the git history. It also means application deploys are coupled to
infrastructure applies — the alternative is for the app pipeline to call
`aws ecs update-service` with Terraform carrying `ignore_changes = [task_definition]`,
which decouples them at the cost of Terraform no longer knowing what is running.
Either is defensible; mixing them is not, and I would decide it explicitly with the
team rather than let it emerge.

**What I would add**, in order:

1. **Migrations as a separate, prior step.** Schema changes must be
   backwards-compatible and applied *before* the code that needs them, as a one-off
   ECS task. Otherwise the rolling deploy runs old and new code against one schema and
   the circuit breaker cannot save you — a rollback of the code does not roll back the
   migration. This is the single most common way a "safe" deployment strategy fails.
2. **CodeDeploy blue/green** with canary traffic shifting (10% for 5 minutes, then
   the rest) and CloudWatch alarms as the rollback trigger. The circuit breaker only
   catches tasks that fail to *start*; a build that starts fine and returns 500s to
   10% of traffic needs metric-based rollback. This is the main gap in the current
   deployment story.
3. **Feature flags**, so a risky change ships dark and is enabled separately from the
   deployment. Decoupling "is the code deployed" from "is the behaviour live" is worth
   more than any deployment mechanism, because it makes the rollback instant and
   independent of infrastructure.

---

## 5. How would you recover from an availability zone failure?

**Mostly by not needing to.** Every layer is already spread across AZs, so an AZ
failure degrades capacity rather than causing an outage.

| Layer | What happens | Human action |
|---|---|---|
| ALB | The surviving AZ's node serves all traffic. Health checks stop returning targets in the failed AZ. | none |
| Fargate tasks | Tasks in the failed AZ stop passing health checks and are deregistered. ECS places replacements in the surviving AZ. | none |
| NAT gateway | With `nat_gateway_mode = "per_az"`, the surviving AZ's egress is untouched. **This is the reason production does not share one NAT gateway** — a single NAT means an AZ failure takes out egress for everything, including the AZ that is still healthy. | none |
| RDS | Automatic failover to the synchronous standby, typically 60–120 seconds. The endpoint DNS name is unchanged, so the application reconnects without configuration changes. | none |
| Secrets Manager, KMS, CloudWatch, S3 | Regional services, multi-AZ internally. | none |

**Timeline of a real event:**

```
T+0        AZ-a becomes unreachable
T+10-30s   ALB health checks fail for AZ-a targets; they leave the target group.
           All traffic now served from AZ-b.
T+30-60s   ECS notices the tasks are gone and begins placing replacements in AZ-b.
T+60-120s  RDS completes failover to the AZ-b standby. Applications see dropped
           connections and reconnect. Brief write errors during this window.
T+2-4min   Replacement tasks pass health checks. Full capacity restored in one AZ.
```

**What the on-call engineer actually does:** confirms via the dashboard that AZ-b is
healthy and capacity has recovered, checks the RDS event subscription notification to
confirm the failover completed rather than being in progress, and watches the error
rate return to baseline. Then decides whether to raise `desired_count` — the
surviving AZ is now carrying all traffic, and if the service was sized so that two
AZs were both needed at peak, one AZ is not enough.

**The honest limitations:**

1. **Two AZs means losing one halves capacity.** Autoscaling replaces the tasks, but
   only if the surviving AZ has Fargate capacity available — and an AZ failure means
   every other AWS customer in that region is asking for the same thing at the same
   moment. Three AZs (`az_count = 3`) reduces the loss from 50% to 33% and is the
   single most effective change here. The address plan already reserves the space; it
   is a variable change.
2. **The RDS failover window is real.** 60–120 seconds of write failures. The
   application needs connection retry with backoff and, ideally, a read path that
   degrades gracefully. Infrastructure cannot fix an application that treats a
   dropped connection as fatal.
3. **Multi-AZ failover is untested in this design.** Staging runs single-AZ to save
   cost, so the failover path is only exercised in production, by a real event.
   `aws rds reboot-db-instance --force-failover` in a maintenance window is how you
   fix that, and it belongs in a game-day exercise.
4. **A full region failure is out of scope** and is a different design: cross-region
   read replicas, cross-region snapshot copies, DNS failover, and a decision about
   RPO/RTO that is a business conversation before it is a technical one.

---

## 6. How would you reduce cloud cost without weakening reliability too much?

Ordered by saving-per-unit-of-risk. The first three carry no reliability cost at all.

**Free, or nearly:**

1. **Commit to a Savings Plan or Reserved Instance on RDS.** 30–40% off the single
   largest line item (~$310/month), with *zero* reliability change. A production
   database is the most predictable workload you have. This is the first thing to do
   and it is routinely left undone.
2. **Compute Savings Plan for Fargate.** Up to ~20% on ~$110/month. Same argument.
3. **The S3 gateway endpoint** is already enabled and free. It keeps ECR layer pulls
   off the NAT gateway, which bills per GB.
4. **Right-size from Container Insights and Performance Insights data** rather than
   from the estimates currently in tfvars. Over-provisioning is the most common
   cloud cost problem, and the data to fix it is already being collected.

**Cheap, with a small and bounded cost:**

5. **`cpu_architecture = "ARM64"`** — ~20% off Fargate for identical capacity. The
   only cost is needing an arm64 image, which is a build pipeline change, not a
   reliability change.
6. **Trim the interface endpoint set** from seven services to ECR, Logs and Secrets
   Manager: ~$64/month. AWS API traffic for the rest goes over NAT instead, which is
   a small security regression, not a reliability one.
7. **Shorten log retention.** 30 days of application logs at production volume is
   real money. 14 days hot with an S3 export for the long tail is usually the right
   shape.
8. **Move flow logs to S3 + Athena.** Materially cheaper at sustained volume. The
   cost is that querying during an incident means Athena rather than Logs Insights,
   which is slower when it matters most — so this is worth doing only once the
   CloudWatch bill justifies it.

**Real trade-offs, worth making in non-production only:**

9. **`nat_gateway_mode = "single"`** — ~$32/month per AZ removed. Already done in
   staging. Not in production: it makes all outbound traffic, including payment
   provider calls, depend on one AZ.
10. **`fargate_spot_weight`** — ~70% off. Already the default in staging. Appropriate
    in production *only* once the application is proven to handle SIGTERM cleanly
    within the two-minute reclaim notice, and always with `fargate_base` covering a
    floor of guaranteed on-demand capacity. Staging is where that gets proven.
11. **Scheduled scale-down of non-production.** Staging does not need to run at 3am.
    An EventBridge rule setting `desired_count = 0` overnight and at weekends removes
    roughly 70% of staging compute cost. The database is the harder part — stopping an
    RDS instance is only possible for 7 days at a time, which makes it fiddly to
    automate reliably.

**What I would not cut, and why the saving is not worth it:**

| | Saving | Why not |
|---|---|---|
| RDS Multi-AZ | ~$155/month | Converts an AZ failure from a 60-second failover into an outage plus a restore. This is the single most important reliability setting in the design. |
| Backup retention | small | The cost is trivial relative to the recovery window it buys. |
| VPC flow logs | ~$10-30/month | The only record of what connected to what. You need them precisely when you cannot afford not to have them. |
| Per-AZ NAT in production | ~$32/month | See above — it defeats the AZ redundancy everything else pays for. |
| WAF | ~$11/month | A merchant platform is a standing credential-stuffing and card-testing target. |
| The second KMS key | ~$1/month | Not a serious saving, and it would collapse a real access boundary. |

**The framing I would bring to the conversation:** cost reductions that change the
architecture's failure modes need a named owner and an explicit acceptance. Cost
reductions that are purely commercial — commitments, right-sizing, architecture
choices like Graviton — need neither, and should be exhausted first. Most
organisations do this in the wrong order, cutting redundancy before buying a Savings
Plan.

---

## 7. How would you adapt the design for multiple environments?

**Already done, and running.** `environments/prod` and `environments/staging` both
exist, both call the same `modules/platform`, and both are validated. Adding a third
environment is a directory with four files.

**The mechanism:** directory per environment, each with its own backend key, its own
provider configuration, and its own tfvars. Both call the same composition module, so
the *structure* cannot drift — only the *sizing* differs, and every difference in
[`environments/staging/terraform.tfvars`](../environments/staging/terraform.tfvars) is
annotated with the reason.

**Not Terraform workspaces.** Workspaces share one backend configuration and one set
of credentials, so production and staging state live in the same bucket under the same
access controls, and `terraform workspace select` is one command away from applying to
the wrong environment. Directory-per-environment makes the environment explicit in the
path you `cd` into, allows genuinely different providers per environment, and is a
prerequisite for the multi-account move. Workspaces are a good fit for short-lived
per-developer or per-PR stacks — a different problem.

**What is deliberately identical**, because a staging environment that differs
structurally from production is not a pre-production gate:

- Encryption at rest with customer-managed keys — a staging restore must work the way
  a production restore will.
- No public database; no SSH; TLS-only load balancer.
- Flow logs, so the Logs Insights queries an engineer writes in staging are the ones
  they will need in production.
- WAF in Count mode, so managed-rule false positives are found against staging traffic
  rather than against real merchants.
- Two tasks minimum, so rolling deployments and cross-AZ load balancing are actually
  exercised.

**What differs, and the cost of each difference:**

| Setting | prod | staging | What staging can no longer test |
|---|---|---|---|
| `nat_gateway_mode` | `per_az` | `single` | AZ-independent egress |
| `multi_az` | `true` | `false` | RDS failover behaviour |
| `instance_class` | `db.m7g.large` | `db.t4g.small` | CPU-credit exhaustion, and plans at production data volume |
| `enable_interface_endpoints` | `true` | `false` | the no-internet-route AWS API path |
| `fargate_spot_weight` | `0` | `4` | — (staging tests *more* here: Spot interruption handling) |
| retention, thresholds | longer, tighter | shorter, looser | — |

Naming those gaps matters more than the list of differences. Each one is a scenario
that will first be encountered in production.

**Production guard rails are enforced in code.** `modules/platform/main.tf` carries
preconditions that fail the plan when `is_production = true` and a safety setting is
relaxed. Copying staging's tfvars into production and adjusting a few values cannot
silently produce a single-AZ, unprotected production database — the plan fails with an
explanation. "Someone will catch it in review" is not a control.

**Adding a third environment** (say a shared `dev`):

```bash
cp -r environments/staging environments/dev
# edit: backend key, account ID, environment name, CIDR (10.40.0.0/16), sizing
```

Non-overlapping CIDRs are assigned deliberately (`10.20`, `10.30`, `10.40`) so the
VPCs can later be peered or attached to a transit gateway without renumbering.

**The target state is one AWS account per environment**, and this layout is already
the right shape for it. An account is AWS's only hard blast-radius boundary — service
quotas, IAM mistakes and runaway spend are all account-scoped. Within one account, a
sufficiently broad IAM policy in staging can reach production; across accounts it
cannot. What changes: accounts under Organizations with SCPs, the state bucket and CI
roles move to a shared management account, and each environment's provider block gains
an `assume_role`. Nothing about the module structure changes.

**For ephemeral per-PR environments** — genuinely useful for a growing platform — I
would *not* use this structure. A full VPC, NAT gateway and RDS instance per pull
request is slow to create and expensive. The right shape is a shared long-lived
network and database with per-PR ECS services and ALB listener rules routing by
hostname. That is a different composition module, and workspaces would be a reasonable
fit for it.

---

## 8. What risks remain in your design?

Ordered by expected impact. The first four are the ones I would raise in the first
week.

### 1. Backups have never been restored

30 days of automated backups and point-in-time recovery are configured. Nobody has
proven a restore works or how long it takes. **An untested backup is a hypothesis, not
a control.** Until a restore has been performed in staging and timed, the real RTO is
unknown — which means the recovery plan is unknown.

*Mitigation:* restore into staging, time it, document it, and repeat it quarterly. This
is the highest-value item in the entire improvements list and it costs an afternoon.

### 2. No connection pooler

Fargate task count multiplied by per-task pool size is how PostgreSQL connection
limits get hit. With `max_capacity = 12` and a pool of 20, that is 240 connections
before anything else connects. The alarm fires at 80% of an *estimated*
`max_connections`, and connection exhaustion presents to users as a hard failure
rather than as slowness. It happens during the traffic spike, which is the worst
moment.

*Mitigation:* RDS Proxy — it also improves failover behaviour by holding connections
while the database fails over. This is the highest-value *addition*.

### 3. Application credential rotation is not automated

Master credentials rotate on AWS's schedule. The application credential does not. The
groundwork is in place (`ignore_changes` on the secret version, AWS-compatible secret
shape) so adding it changes nothing here, but until then a long-lived credential
exists — and it also exists as a copy in Terraform state.

*Mitigation:* a rotation Lambda with alternating users, then IAM database
authentication to remove the stored credential entirely.

### 4. Two AZs means an AZ failure halves capacity

Autoscaling replaces the lost tasks — *if* the surviving AZ has Fargate capacity
available, which is exactly what every other customer in the region is also asking for
at that moment.

*Mitigation:* `az_count = 3`. It reduces the loss from 50% to 33%, the address plan
already reserves the space, and it is a one-line change. The cost is one more NAT
gateway (~$32/month) and a third of the subnets.

### 5. Alarms are wired to email

An alert with no owner and no escalation path is decoration. Nobody is paged, and an
unconfirmed SNS subscription is silently discarded by AWS.

*Mitigation:* PagerDuty or Opsgenie on the critical topic before go-live. It is in the
pre-launch checklist for a reason.

### 6. Single region

A regional failure is an outage of unknown duration. This is a deliberate scope
decision — multi-region is a different design and an RPO/RTO conversation with the
business before it is a technical one — but it is a real risk and should be an accepted
one rather than an unexamined one.

*Partial mitigation that is cheap:* cross-region automated snapshot copies. That turns
"we have lost the region and the data" into "we have lost the region", which is a
materially different conversation.

### 7. Thresholds are guesses

`max_capacity`, `db_max_connections`, `waf_rate_limit_per_5min`, the alarm thresholds
and the task sizing are all reasonable starting points from a specification, not
measurements. A WAF rate limit set too low blocks busy merchants whose staff share one
NAT address; set too high it blocks nothing.

*Mitigation:* load test before launch and set them from data. Until then they should be
treated as provisional, which is why they are all variables with documented reasoning
rather than hardcoded.

### 8. Broad HTTPS egress

Tasks may reach 443 on `0.0.0.0/0`. This is necessary — ECR, AWS APIs, payment
providers — and it is also the path a compromised container would use to exfiltrate
data. Enumerating it is better than the AWS default of all-traffic-anywhere, and it is
not least privilege.

*Mitigation:* an AWS Network Firewall with domain allow-listing, or narrowing to
provider IP ranges plus prefix lists once the real dependency list is known. Not on day
one, because a too-narrow egress rule breaks the platform in ways that are hard to
diagnose.

### 9. Terraform state contains a live credential

The application password is in state. State is CMK-encrypted, versioned, TLS-only, and
readable only by the CI roles, whose plan role is explicitly denied secret reads. It is
still a second copy of a credential.

*Mitigation:* IAM database authentication removes it entirely.

### 10. Single-AZ staging cannot test failover

Staging saves ~$155/month by running single-AZ. The consequence is that the RDS
failover path is only exercised in production, by a real event.

*Mitigation:* `reboot-db-instance --force-failover` against production in a maintenance
window, as a scheduled game day.

### 11. TLS terminates at the load balancer

The hop from ALB to task is plain HTTP. It crosses only AWS-managed network inside one
VPC, which is why this is a reasonable baseline. If a compliance scope requires
encryption in transit *within* the VPC, it is not sufficient.

*Mitigation:* an ACM Private CA certificate in the container and an HTTPS target group.

### 12. No WAF tuning yet, and no bot control

Managed rules start in Count mode, which means they observe rather than protect during
the tuning window. The rate-based rule is active, but credential stuffing from a
distributed source stays under a per-IP limit by design.

*Mitigation:* complete the Count-to-Block transition, then evaluate AWS Managed Rules
Bot Control (a paid rule group) for a merchant-facing login surface.

### 13. Operational knowledge is undocumented

The dashboard says what is wrong. No runbook says what to do. At 3am that difference is
the whole difference.

*Mitigation:* a runbook per critical alarm, linked from the dashboard's text widget,
which is already there waiting for the links.

### 14. Nothing has been applied

Everything is formatted, validated and graph-checked, but no `terraform plan` has run
against a real account. Instance class availability in the region, ACM certificate
validity, Fargate CPU/memory pairing acceptance, IAM policy evaluation, and the correct
ALB log-delivery principal for the chosen region are all things only a real plan or
apply will confirm.

*Mitigation:* plan against a sandbox account, which is what the CI pipeline is for. I
would expect a first apply to surface two or three of these; that is the normal
"environment adjustments" the brief anticipates.

---

Prioritised remediation, with reasoning and rough effort:
[improvements.md](improvements.md).