# Requirements coverage

A line-by-line audit against the candidate brief. Each row cites the file that
implements it so a reviewer can check rather than take my word for it.

Status is deliberately honest: **Met**, **Met with caveat**, or **Partial**. Three
rows are not straightforwardly "met" and are called out as such.

---

## Requirements (13)

| # | Requirement | Status | Where | Notes |
|---|---|---|---|---|
| 1 | VPC across at least two AZs | **Met** | [`modules/network/main.tf`](../modules/network/main.tf) | `az_count` defaults to 2 with a validation rejecting anything below 2 or above 4. Subnets key off AZ *name*, not index, so adding a third AZ appends rather than renumbering. |
| 2 | Public subnets for load balancers only | **Met** | [`modules/network/main.tf:83`](../modules/network/main.tf#L83) | Only the ALB and NAT gateways are placed there. `map_public_ip_on_launch = false`, tagged `Role = load-balancer`. Nothing that lands there by mistake gets an address. |
| 3 | Private application subnets | **Met** | [`modules/network/main.tf`](../modules/network/main.tf) | Fargate tasks and interface endpoint ENIs. Egress via NAT; no inbound path. |
| 4 | Private database subnets | **Met** | [`modules/network/routes.tf`](../modules/network/routes.tf) | The strongest evidence is a negative: the repository contains exactly **two** `aws_route` resources (public default, app default). The database route table has no route resource at all — only the implicit local route. |
| 5 | Internet-facing ALB | **Met** | [`modules/alb/main.tf:66`](../modules/alb/main.tf#L66) | `internal = false` by default. TLS 1.2/1.3 only, HTTP→301, WAF attached, access logs to S3. |
| 6 | Small compute layer, choice explained | **Met** | [`modules/ecs-service/README.md`](../modules/ecs-service/README.md) | ECS Fargate. Comparison table against EKS and EC2 ASG, plus the conditions under which I would revisit and the migration path (EC2 capacity provider on the same cluster). |
| 7 | PostgreSQL on RDS | **Met** | [`modules/rds-postgres/main.tf`](../modules/rds-postgres/main.tf) | Multi-AZ, CMK-encrypted, `publicly_accessible = false`, 30-day backups, Performance Insights, Enhanced Monitoring, engine logs, `rds.force_ssl = 1`. |
| 8 | Security groups with least privilege | **Met** | [`modules/ecs-service/security_groups.tf`](../modules/ecs-service/security_groups.tf) | Ingress is security-group-to-security-group (5 `referenced_security_group_id` rules), never CIDR, so a rule cannot accidentally match something else in the same range. Egress is enumerated — 443, DNS, 5432 — not the AWS default of all-traffic-anywhere. |
| 9 | NAT or explicit outbound design | **Met** | [`modules/network/nat.tf`](../modules/network/nat.tf) | Per-AZ NAT in production (an AZ failure cannot break egress for surviving AZs), single NAT in staging. Plus an S3 gateway endpoint and seven optional interface endpoints, which is the path toward removing NAT entirely. |
| 10 | Remote Terraform state design | **Met** | [`bootstrap/state.tf`](../bootstrap/state.tf), [README](../README.md#remote-state-design) | S3 + CMK + versioning + `prevent_destroy` + TLS-only and correct-key-only bucket policy. S3-native locking (`use_lockfile`), no DynamoDB table. One key prefix per environment. |
| 11 | Environment separation strategy | **Met** | [`environments/`](../environments/), [`modules/platform/main.tf`](../modules/platform/main.tf) | Directory per environment, separate state, separate VPC with non-overlapping CIDRs, separate KMS keys. Production safety settings enforced by **plan-time preconditions**, not by review. Multi-account target documented. |
| 12 | Basic observability and operations | **Met** | [`modules/observability/`](../modules/observability/) | 15 metric alarms across two severity topics, an RDS event subscription, a log metric filter, and a dashboard laid out in triage order. Rates rather than counts; `treat_missing_data` set deliberately per alarm. |
| 13 | Tagging strategy | **Met** | [`modules/platform/variables.tf:185`](../modules/platform/variables.tf#L185) | Five mandatory tags enforced by a variable validation. **Verified mechanically**: every resource in the repository that the AWS provider schema says accepts `tags` now sets them — 81 of 81. The 49 that do not carry tags are types that cannot (`aws_route`, `aws_iam_role_policy`, `aws_kms_alias`, S3 sub-resources, …). |

---

## Security expectations (6)

| Expectation | Status | Evidence |
|---|---|---|
| No publicly exposed databases | **Met** | Four independent controls: `publicly_accessible = false`; no default route in the database route table; a security group whose only ingress references the application security group; and a subnet NACL permitting only 5432 from the application subnets. Any one would be sufficient. |
| No SSH open to the internet | **Met** | Verified by exhaustive grep: **no port 22 rule exists on any security group, from any source.** No bastion, no key material. Shell access, where enabled, is ECS Exec over SSM — IAM-authorised, CMK-encrypted, sessions recorded for 365 days. ECS Exec and `readonly_root_filesystem` are mutually exclusive per AWS documentation; a variable validation rejects enabling both. Production runs hardened with Exec off (a shell requires a reviewed change); staging runs Exec on. |
| No hardcoded secrets | **Met** | Verified with gitleaks over the **full git history and the working tree** — clean. The RDS master password is generated and rotated by AWS and never enters Terraform state. Task credentials are ARN references resolved by the ECS agent at task start. |
| No overly broad IAM policies | **Met with caveat** | Execution and task roles are hand-scoped rather than using `AmazonECSTaskExecutionRolePolicy` (which grants `logs:*` on `*`). Every workload role carries a permissions boundary. **Checkov found a genuine escalation path here and it was fixed** — see the note below. Two `"*"` resources remain and are unavoidable: `ecr:GetAuthorizationToken` (a token request that takes no resource) and the four `ssmmessages` channel actions (the channel does not exist until opened). Both are documented at the point of use. |
| No application workloads in public subnets | **Met** | `assign_public_ip = false` on the ECS service; tasks are placed in `app_subnet_ids`. The public tier contains only the ALB and NAT gateways. |
| No unencrypted production data stores | **Met with caveat** | RDS storage, Performance Insights, both credential secrets, all CloudWatch log groups, both SNS topics and Terraform state use customer-managed KMS keys with rotation enabled. **One documented exception**: the ALB access log bucket uses SSE-S3 (AES256), because ALB access log delivery does not support a customer-managed key — log delivery fails silently if you try. Still encrypted at rest, with an AWS-managed key. |

### The IAM finding, in full

Running Checkov rather than assuming the design was sound surfaced a real defect
in the CI apply role. It could call `iam:PassRole`, `iam:UpdateAssumeRolePolicy`
and `iam:PutRolePermissionsBoundary` on `"*"`. Each is independently sufficient to
escalate to administrator:

- `PassRole` on `*` — hand an existing admin role to a service you control.
- `UpdateAssumeRolePolicy` on `*` — rewrite a privileged role's trust policy to
  trust you, then assume it.
- `PutRolePermissionsBoundary` on `*` — create a role with the required boundary,
  then swap the boundary for a permissive one.

Fixed in [`bootstrap/github_oidc.tf`](../bootstrap/github_oidc.tf): all three are
now scoped to `workload_iam_name_patterns` (ARNs matching
`merchant-platform-*`), `PassRole` additionally carries an `iam:PassedToService`
condition, and `PutRolePermissionsBoundary` moved under the
`iam:PermissionsBoundary` condition so the apply role can only ever set the one
workload boundary.

---

## Deliverables (4)

| Deliverable | Status | Where |
|---|---|---|
| Terraform code | **Met** | 9 directories, ~6,800 lines. `fmt` clean, `validate` passing everywhere, dependency graph proven acyclic. Not applied to AWS — see the caveat below. |
| README.md | **Met** | [`README.md`](../README.md) — what is created, how to deploy, state management, secret handling, production readiness, assumptions, trade-offs. |
| Architecture diagram | **Met** | Mermaid in the [README](../README.md#architecture); ASCII network layout, request sequence diagrams and failure-mode diagrams in [`docs/architecture.md`](architecture.md). |
| Improvement list | **Met** | [`docs/improvements.md`](improvements.md) — 24 items in three tiers, each with effort and reasoning, plus an explicit out-of-scope list. |

---

## Constraints (5)

| Constraint | Status | Notes |
|---|---|---|
| No need to deploy | **Met** | Nothing applied. What *can* be verified without an account has been — see [Verification](../README.md#verification). |
| Realistic enough for normal review | **Met** | Judgement call, but: it passes two IaC scanners as blocking gates, a linter, and a mechanical tag audit. |
| Modules may be used, explain the structure | **Met** | Five component modules plus a composition module; rationale and the cost of that choice in the [README](../README.md#module-structure-and-why) and [`modules/platform/README.md`](../modules/platform/README.md). |
| Community modules may be used — explain why, pin versions | **Met** | None used, with the reasoning stated: a call to `terraform-aws-modules/vpc` would hide exactly the decisions being assessed. Where I *would* use them is named, along with the pinning policy (exact version, not `~>`, because a community module is third-party code with access to your cloud account). |
| Prefer clarity over cleverness | **Met with caveat** | Mostly held: no dynamic module sources, no deep interpolation, one convention for security group rules. Two places lean the other way and are documented — the grouped `optional()` variable objects, and `type = any` on the forwarded environment variables (which buys a single source of schema truth at the cost of type checking one layer out). |

---

## Discussion questions (8)

All answered in [`docs/discussion-questions.md`](discussion-questions.md):

| # | Question | Length of answer |
|---|---|---|
| 1 | Traffic flow from internet to application and database | Six-step inbound walkthrough, outbound paths, sequence diagrams |
| 2 | What is public and what is private | Table plus the routing-vs-security-groups distinction |
| 3 | Rotating database credentials | Two credentials with different mechanisms; multi-user rotation and why; IAM auth as the end state |
| 4 | Deploying application changes safely | What is implemented, the three timeouts that must agree, and the migration-ordering trap |
| 5 | Recovering from an AZ failure | Per-layer table, event timeline, and four honest limitations |
| 6 | Reducing cost without weakening reliability | 11 levers ordered by saving-per-unit-risk, plus what I would not cut and why |
| 7 | Adapting for multiple environments | Already implemented; what is deliberately identical vs different, and what staging therefore cannot test |
| 8 | Remaining risks | 14 risks, ordered by expected impact, each with a mitigation |

---

## The one thing that is genuinely not covered

**Nothing has been applied to AWS.** The brief does not require it, and everything
checkable without an account has been checked — but that is a real limit on
confidence, and it is worth being precise about what it does and does not cover.

**Verified locally**

| Check | Result |
|---|---|
| `terraform fmt -check -recursive` | clean, 9 directories |
| `terraform validate` | passes in all 9 |
| Dependency graph | 134 nodes / 193 edges, topological sort completes — **acyclic** |
| Tag coverage vs provider schema | 81 of 81 taggable resources tagged |
| gitleaks (full history + working tree) | clean |
| Trivy HIGH/CRITICAL | clean, with 2 documented suppressions |
| Checkov | clean, with 18 documented skips; 1 real finding fixed |

**Not verified — needs an AWS API call**

- Instance class availability in the target region.
- Whether the Fargate CPU/memory pairing is accepted (only specific
  combinations are valid).
- ACM certificate existence and validity.
- IAM policy evaluation — a policy can be syntactically valid and still deny
  something needed, or permit something it should not.
- Whether the ALB log-delivery principal is correct for the chosen region (the
  pre/post-August-2022 split; there is a variable for this).
- Service quotas. **The likeliest first failure**: the default Fargate On-Demand
  vCPU quota is low on new accounts, and production's `max_capacity = 12` at 1
  vCPU per task would exceed it. Autoscaling would then fail to place tasks
  during exactly the traffic spike it exists to absorb. This needs a quota
  increase request before launch, and is why the
  `<prefix>-ecs-at-max-capacity` alarm exists.

I would expect a first real `plan` to surface two or three of these. That is the
"normal environment adjustments" the brief anticipates, and it is the reason the
CI pipeline plans against all three environments on every pull request.