# Module: ecs-service

ECS Fargate cluster, task definition, service, IAM roles, autoscaling and the
task security group.

## Why Fargate, and not EKS or an EC2 Auto Scaling Group

The brief allows any of the three. The deciding factor is that this platform
"will start small" and is being built by a team that does not yet have a
platform group to spare.

| | Fargate | EKS | EC2 ASG |
|---|---|---|---|
| Host patching | AWS's problem | Yours (nodes) | Yours (AMI pipeline) |
| Control plane cost | none | ~$73/month/cluster | none |
| Operational surface | task definition | cluster upgrades, CNI, add-ons, IRSA, node groups | AMI bakery, user data, drain-on-terminate, agent lifecycle |
| Per-workload IAM | task role, built in | IRSA / Pod Identity, extra setup | instance profile shared by everything on the host |
| Idle cost | scales with tasks | control plane + minimum nodes | minimum instances |
| Scale-out latency | ~30-60s | seconds on warm nodes | minutes if a new instance is needed |

**Fargate.** For a single containerised web service, the entire host layer is
undifferentiated work. Fargate removes AMI pipelines, patch windows, node
draining and the cluster-autoscaler feedback loop, and gives per-task IAM roles
and per-task network isolation without extra machinery. That is the right trade
when the constraint is engineering time rather than unit cost.

**Not EKS.** The control plane fee is minor; the operational commitment is not.
Kubernetes earns its complexity with many teams deploying many services, needing
custom scheduling, service mesh, or portability across clouds. None of that is
true on day one, and adopting it early means paying the tax for years before the
benefit arrives.

**Not EC2 ASG.** Cheapest per vCPU-hour, and the cost shows up as work: golden
images, a patch cadence, drain-on-terminate handling, agent upgrades, and IAM
that is per-instance rather than per-workload. That is a reasonable trade at
scale, when the compute bill is large enough that the savings fund a team to
manage it. It is not reasonable at two tasks.

**When to revisit.** Fargate's premium over EC2 becomes material at sustained
scale — roughly, once compute spend is high enough that 30-40% of it exceeds the
cost of an engineer's time to run nodes. The migration path is
`capacity_provider_strategy`: add an EC2 capacity provider to the same cluster
and shift weight onto it, keeping the same task definitions. Nothing here
forecloses it.

## What it creates

- ECS cluster with Container Insights and an encrypted, audited ECS Exec channel (off by default — see the note below on its incompatibility with a read-only root filesystem).
- Task definition: non-root user, read-only root filesystem with an ephemeral
  `/tmp`, init process for signal handling, secrets resolved at start.
- Service with rolling deployments and a circuit breaker that rolls back.
- Task security group: ALB-only ingress, enumerated egress.
- Execution and task roles, scoped rather than using the AWS managed policy.
- Two autoscaling policies (CPU and requests per target).
- Application log group and a long-retention ECS Exec audit log group.

## Security decisions

**No SSH, and no bastion.** There is no ingress rule for port 22 from any source,
and no key material anywhere in this design. Where shell access is needed it is
ECS Exec over SSM: authorised by IAM, encrypted with the platform CMK, and with
every session recorded to `/aws/ecs/<prefix>/exec-audit`, retained for a year
because it is the audit trail of human access to production.

**ECS Exec and `readonly_root_filesystem` cannot both be enabled.** AWS is
explicit about this:

> "The SSM agent requires that the container file system can be written to in
> order to create the required directories and files. Therefore, making the root
> file system read-only using the `readonlyRootFilesystem` task definition
> parameter, or any other method, isn't supported."

Setting both produces a task that starts normally but whose
`ExecuteCommandAgent` never reaches `RUNNING` — a silent failure discovered at
the exact moment somebody needs a shell during an incident. A cross-variable
validation now rejects the combination at plan time.

The two coherent choices, and what this repository picks:

| | Production | Staging |
|---|---|---|
| `readonly_root_filesystem` | `true` | `false` |
| `enable_execute_command` | `false` | `true` |
| Getting a shell | flip the flag, open a PR, two approvals, deploy | immediate |

Production keeps the hardened filesystem. That makes shell access to production a
reviewed change with a git trail, which is arguably a better control than an
always-available shell — but it is a genuine operational cost, and worth being
honest that it trades incident-response speed for hardening. Staging runs the
inverse so the Exec path is exercised somewhere.

Two further requirements when Exec is on: the **task** role (not the execution
role) needs `logs:DescribeLogGroups` plus `CreateLogStream`/`DescribeLogStreams`/
`PutLogEvents` on the audit log group — without them the session opens and
nothing is recorded, which is the worst outcome — and the image must contain
`script` and `cat` or session logs will not upload. Note also that Exec sessions
run as **root** regardless of `container_user`.

**Secrets are references, never values.** `secret_references` maps an environment
variable name to a Secrets Manager ARN. The ECS agent resolves it when the task
starts, using the *execution* role. The value never appears in the task
definition, in `aws ecs describe-task-definition` output, or in Terraform state.
The execution role's `secretsmanager:GetSecretValue` is scoped to exactly the
secrets referenced — the module strips the `:json-key::` suffix to derive the
policy resource, since IAM matches on the secret ARN.

**Two roles, not one.** The execution role belongs to the ECS agent and does its
work before the container starts. The task role is what the application code
holds. An application compromise gets the task role, which by default grants
nothing but the SSM channel plumbing. Application permissions must be passed in
explicitly via `additional_task_role_policy_json`, so they are reviewed as a
deliberate change rather than accumulating on a shared role.

**Scoped policies instead of `AmazonECSTaskExecutionRolePolicy`.** That managed
policy grants `logs:CreateLogStream` and `logs:PutLogEvents` on `*` and ECR reads
on every repository in the account. The equivalent is written out here against
the specific log group, the specific repositories, the specific secrets and the
specific key. Two `"*"` resources remain and are unavoidable:
`ecr:GetAuthorizationToken` (a token request that takes no resource) and the four
`ssmmessages:*` channel actions (the channel does not exist until it is opened).
Authorisation to *start* a session is still gated on `ecs:ExecuteCommand` against
the cluster, which the task role does not hold.

**Container hardening.** Non-root UID, read-only root filesystem with a
tmpfs-style `/tmp`, and `initProcessEnabled`. The read-only filesystem breaks the
usual post-compromise step of writing a tool to disk and running it. It also
breaks applications that write outside `/tmp`, so it is a variable — but the
default is the secure one.

**Explicit egress.** The AWS default security group behaviour is "all traffic to
anywhere", which is exactly the posture that turns a compromised container into a
data exfiltration route. Egress here is enumerated: 443 outbound, DNS to the VPC
resolver, plus whatever `extra_egress_rules` adds. The database rule is written
by the `rds-postgres` module.

**DNS egress is not optional.** The VPC resolver sits at the VPC base address
plus two, so both UDP and TCP 53 to the VPC CIDR are allowed. This is a common
omission: a task that can reach 443 but not 53 cannot resolve the name it needs
to connect to, and the failure looks like a network problem rather than a
security group problem. TCP is included because responses over 512 bytes — which
includes many AWS endpoint answers — fall back to it.

## Deployment behaviour

Rolling deployment with `minimum_healthy_percent = 100` and
`maximum_percent = 200`: a full parallel set of new tasks comes up and passes
health checks before any old task is stopped, so there is no reduced-capacity
window.

`deployment_circuit_breaker` with `rollback = true` is the safety net. ECS watches
whether the new tasks reach steady state; if they do not, it stops the deployment
and restores the previous task definition without anyone being paged.

`wait_for_steady_state = true` makes `terraform apply` block until the service
settles. Without it, apply reports success while the circuit breaker is still
rolling back, and CI goes green on a deployment that did not happen.

**Who owns the image tag.** This module takes `container_image` as an input, so
Terraform owns the deployed version and a rollback is a Terraform revert — one
source of truth, and the audit trail is the git history. The alternative is for
the application pipeline to call `aws ecs update-service` and for Terraform to
carry `ignore_changes = [task_definition]`; that decouples application deploys
from infrastructure changes at the cost of Terraform no longer knowing what is
running. Either is defensible; mixing them is not. See `docs/improvements.md` for
the CodeDeploy blue/green upgrade path.

`:latest` is rejected by a variable validation. A mutable tag makes the running
version unknowable and rollback impossible; pin a tag, or ideally a digest.

## Sizing and cost

| Lever | Effect |
|---|---|
| `cpu_architecture = "ARM64"` | ~20% cheaper for the same capacity. Requires an arm64 image — tasks fail to start otherwise, which is why the default is `X86_64`. |
| `fargate_spot_weight` | Spot is ~70% cheaper, with two minutes' reclaim notice. Safe only once the application handles SIGTERM cleanly. Keep `fargate_base` covering the floor of guaranteed capacity. |
| `min_capacity` | The real cost floor. Two is the minimum that survives losing one task. |
| `max_capacity` | The cost ceiling as well as the capacity ceiling. |
| `log_retention_days` | Direct multiplier on CloudWatch Logs storage. |

## Timeouts that must agree

Three settings interact, and getting them wrong shows up as intermittent 502s or
truncated requests during deploys:

- `stop_timeout` (30s) — SIGTERM to SIGKILL. Must exceed the time the
  application needs to finish in-flight requests.
- ALB `deregistration_delay` (30s) — must exceed the longest expected request.
- `health_check_grace_period` (60s) — must cover worst-case start-up, or slow
  tasks are killed in a loop that looks like a crash.