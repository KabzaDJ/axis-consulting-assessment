# Merchant Platform — AWS Baseline Infrastructure

Terraform for the production baseline of a merchant-facing web platform on AWS:
a three-tier VPC across multiple availability zones, an internet-facing
Application Load Balancer, an ECS Fargate application tier, and Multi-AZ RDS for
PostgreSQL — with the security, observability and operational scaffolding needed
to run it.

Written for the Senior Infrastructure Engineer Terraform assessment. Nothing here
has been applied to a live account; everything has been formatted, validated and
graph-checked locally (see [Verification](#verification)).

---

## Contents

- [Architecture](#architecture)
- [What gets created](#what-gets-created)
- [Repository layout](#repository-layout)
- [Module structure, and why](#module-structure-and-why)
- [How to deploy](#how-to-deploy)
- [Remote state design](#remote-state-design)
- [Environment separation](#environment-separation)
- [Secret handling](#secret-handling)
- [Security posture](#security-posture)
- [Observability and operations](#observability-and-operations)
- [Tagging strategy](#tagging-strategy)
- [Cost](#cost)
- [Production readiness](#production-readiness)
- [Assumptions](#assumptions)
- [Key trade-offs](#key-trade-offs)
- [Verification](#verification)
- [Further reading](#further-reading)

---

## Architecture

```mermaid
flowchart TB
    client(["Merchant browser / API client"])
    dns["Route 53<br/>merchant.example.com"]
    acm["ACM certificate"]
    waf["WAFv2 web ACL<br/>rate limit · IP reputation<br/>common rules · SQLi"]

    client -->|"HTTPS 443"| dns
    dns -->|"alias record"| waf

    subgraph vpc["VPC — 10.20.0.0/16"]
      direction TB

      subgraph public["PUBLIC subnets · /20 per AZ · load balancers only"]
        direction LR
        alb["Application Load Balancer<br/>:443 TLS 1.2 / 1.3<br/>:80 → 301 redirect"]
        nata["NAT gateway<br/>AZ-a"]
        natb["NAT gateway<br/>AZ-b"]
      end

      subgraph appt["PRIVATE APP subnets · no inbound from internet"]
        direction LR
        taska["Fargate task<br/>AZ-a"]
        taskb["Fargate task<br/>AZ-b"]
        vpce["Interface VPC endpoints<br/>ECR · Logs · Secrets · KMS · SSM"]
      end

      subgraph dbt["PRIVATE DB subnets · no route to the internet"]
        direction LR
        rdsp[("RDS PostgreSQL<br/>primary · AZ-a")]
        rdss[("synchronous standby<br/>AZ-b")]
      end
    end

    igw["Internet gateway"]
    internet(["Internet<br/>ECR · payment providers"])

    waf --> alb
    acm -.->|"TLS termination"| alb
    alb -->|"HTTP 8080<br/>IP targets"| taska
    alb -->|"HTTP 8080"| taskb

    taska -->|"5432 · TLS required"| rdsp
    taskb -->|"5432 · TLS required"| rdsp
    rdsp <-.->|"synchronous replication"| rdss

    taska -->|"443 outbound"| nata
    taskb -->|"443 outbound"| natb
    taska -.->|"AWS APIs, no internet route"| vpce
    taskb -.-> vpce

    nata --> igw
    natb --> igw
    igw --> internet

    sm["Secrets Manager<br/>master + application credentials"]
    kms["KMS CMKs<br/>logs key · data key"]
    cw["CloudWatch<br/>logs · metrics · alarms · dashboard"]
    sns["SNS<br/>critical → pager<br/>warning → chat"]

    taska -.->|"resolved at task start<br/>by the execution role"| sm
    rdsp -.->|"encrypted at rest"| kms
    sm -.-> kms
    taska -.-> cw
    alb -.->|"access logs → S3"| cw
    rdsp -.-> cw
    cw --> sns

    classDef pub fill:#fff4e6,stroke:#d9822b,color:#000
    classDef prv fill:#eaf4ff,stroke:#2b6cb0,color:#000
    classDef data fill:#f0e6ff,stroke:#6b46c1,color:#000
    class public pub
    class appt prv
    class dbt data
```

An ASCII rendering, the request/response walkthrough and the failure-mode
diagrams are in [docs/architecture.md](docs/architecture.md).

**The one-line summary:** only the load balancer is reachable from the internet.
Application tasks have no inbound path and reach out through NAT. The database has
no route to the internet at all.

---

## What gets created

| Layer | Resources |
|---|---|
| **Network** | VPC; public / private-app / private-db subnets per AZ; internet gateway; NAT gateways with EIPs; per-AZ application route tables; a database route table with no default route; S3 gateway endpoint; optional interface endpoints; VPC flow logs; a restrictive database NACL; the default security group emptied |
| **Edge** | Internet-facing ALB with deletion protection; HTTPS listener on TLS 1.2/1.3; HTTP→HTTPS redirect; IP-type target group; S3 access log bucket with lifecycle rules; WAFv2 web ACL with rate limiting and four managed rule groups; WAF logging with credentials redacted |
| **Compute** | ECS cluster with Container Insights and an encrypted, audited ECS Exec channel; Fargate task definition (non-root, read-only root filesystem, init process); service with rolling deploys and a rollback circuit breaker; CPU and request-count autoscaling; scoped execution and task roles |
| **Data** | Multi-AZ RDS for PostgreSQL — CMK-encrypted, private, deletion-protected, 30 days of backups, Performance Insights, Enhanced Monitoring, engine logs to CloudWatch; parameter group enforcing TLS; subnet group; application credential secret |
| **Security** | Two KMS CMKs split by audience; a permissions boundary on every workload role; security groups with least-privilege ingress and enumerated egress |
| **Operations** | Two SNS topics by severity; 15 CloudWatch alarms; RDS event subscription; a log metric filter for application errors; a CloudWatch dashboard laid out in triage order |
| **Foundation** (`bootstrap/`) | S3 state bucket with KMS, versioning and a TLS-only policy; GitHub Actions OIDC provider; CI plan and apply roles; the workload permissions boundary |

---

## Repository layout

```
.
├── bootstrap/                  Run once per account: state backend, OIDC, CI roles
├── modules/
│   ├── platform/               Composition — wires the five below together
│   ├── network/                VPC, subnets, NAT, endpoints, flow logs, NACL
│   ├── alb/                    Load balancer, listeners, access logs, WAF
│   ├── ecs-service/            Fargate cluster, task, service, IAM, autoscaling
│   ├── rds-postgres/           Database, parameters, credentials
│   └── observability/          Alarms, SNS routing, dashboard
├── environments/
│   ├── prod/                   backend + provider + tfvars + one module call
│   ├── preprod/                production-shaped: the gate that proves a release
│   └── staging/                same code, smaller and cheaper
├── docs/
│   ├── requirements-coverage.md Audit against the brief, with file references
│   ├── pipeline.md              AWS/GitHub OIDC, scanning, approval gates, drift
│   ├── architecture.md          Diagrams and traffic flow
│   ├── discussion-questions.md  Answers to the eight questions in the brief
│   └── improvements.md          What I would add next, and why
└── .github/
    ├── CODEOWNERS               Review requirements per path
    └── workflows/
        ├── terraform.yml        CI on PR; CD to staging then gated production
        └── drift.yml            Scheduled plan; opens an issue on drift
```

Every module has its own `README.md` covering its decisions and its cost dials.
Those are worth reading alongside the code — the reasoning lives next to what it
justifies rather than all in this file.

---

## Module structure, and why

**Five focused modules plus one composition module.** The five map to things that
fail independently and are owned by different concerns — network, edge, compute,
data, operations. Each has a narrow interface and can be validated on its own.

**`modules/platform` is the composition layer.** It holds the wiring — which
subnet IDs go where, which security group may reach which — and the production
guard rails. Environments then contain a backend block, a provider block, tfvars,
and one module call.

The alternative is for each environment to call the five modules directly. That
gives per-environment freedom and guarantees the environments drift apart: someone
adds a component to production, staging does not get it, and the gap surfaces
during an incident. The composition module makes divergence something you have to
write down in tfvars rather than something that happens by omission.

**The cost of this choice** is one more layer of indirection: tracing a value from
`environments/prod/terraform.tfvars` to the resource it configures means passing
through `modules/platform/main.tf`. That is a real readability cost, paid once per
reader, against a drift cost paid continuously.

**Security group rules follow one convention: the module that owns the
*destination* writes both sides of the pair.** So `ecs-service` writes both the
ALB→task egress rule and the task←ALB ingress rule; `rds-postgres` writes both the
task→database egress rule and the database←task ingress rule. Without a convention
like this, two modules each need the other's security group ID and the module graph
becomes cyclic. (The graph is [verified acyclic](#verification).)

**Separate rule resources, never inline `ingress`/`egress` blocks.**
`aws_vpc_security_group_ingress_rule` and its egress counterpart are used
throughout. Inline blocks make the security group authoritative over its entire
rule set, which silently reverts anything added out of band and makes it
impossible for another module to attach a rule.

**No community modules.** `terraform-aws-modules/vpc` and its siblings are good,
widely used code, and I use them on real projects. Here I wrote the resources
directly, for two reasons. First, the assessment is explicitly about judgment
rather than syntax, and a call to a community module hides exactly the decisions
being assessed — subnet layout, route table topology, egress design. Second, those
modules carry a large surface of variables for use cases this platform does not
have, and reading around that surface costs a reviewer more than reading the
resources.

Where I would reach for them in production: `terraform-aws-modules/vpc/aws` once
the network grows an IPv6 or transit-gateway dimension, and
`terraform-aws-modules/eks/aws` if the compute decision were ever revisited —
both cases where the module encodes genuinely fiddly knowledge. Both would be
pinned to an exact version (`version = "5.13.0"`, not `~>`), with each upgrade as
a reviewed commit, because a community module is third-party code with access to
your cloud account.

---

## How to deploy

### Prerequisites

- Terraform >= 1.10 (the S3-native state locking used here requires it)
- AWS credentials for the target account
- A validated ACM certificate in the target region
- A container image in ECR

### 1. Bootstrap, once per account

```bash
cd bootstrap
# edit terraform.tfvars: account ID, bucket name, GitHub repo
terraform init
terraform apply
```

Then move bootstrap's own state into the bucket it just created:

```bash
terraform output -raw backend_config_snippet   # paste into backend.tf
terraform init -migrate-state
```

Details and reasoning: [bootstrap/README.md](bootstrap/README.md).

### 2. Wire the outputs through

```bash
terraform -chdir=bootstrap output state_bucket_name
terraform -chdir=bootstrap output state_kms_key_arn
terraform -chdir=bootstrap output workload_permissions_boundary_arn
terraform -chdir=bootstrap output ci_plan_role_arn
terraform -chdir=bootstrap output ci_apply_role_arn
```

- First two → `environments/<env>/backend.tf`
- Boundary ARN → `iam_permissions_boundary_arn` in the environment tfvars
- Role ARNs → repository variables `AWS_PLAN_ROLE_ARN` / `AWS_APPLY_ROLE_ARN`

### 3. Fill in the environment

Every account-specific value is marked `REPLACE`:

```bash
grep -n REPLACE environments/prod/terraform.tfvars
```

### 4. Apply

Staging first — it is the same code, so it is a genuine rehearsal.

```bash
cd environments/staging
terraform init
terraform plan -out=tfplan
terraform apply tfplan
```

Then production. In normal operation that happens through CI, gated on a protected
GitHub Environment, not from a laptop.

### 5. Post-apply steps

`terraform output next_steps` prints these, so they cannot be forgotten:

1. **Create the application database role.** Fetch the master secret and run the
   SQL in [modules/rds-postgres/README.md](modules/rds-postgres/README.md). Until
   this is done, tasks will fail to authenticate.
2. **Point DNS at the load balancer** with a Route 53 alias record.
3. **Confirm the SNS email subscriptions.** AWS delivers nothing until each address
   is confirmed, and an unconfirmed alarm is a silent one.
4. **Pin the availability zones** into `network.availability_zones`.
5. **Give payment providers the NAT EIPs** to allow-list.
6. **Move WAF from Count to Block** after reviewing sampled requests.

---

## Remote state design

| Decision | Choice | Reasoning |
|---|---|---|
| Backend | S3 | Versioning gives a rollback path for a corrupted state file; encryption and access use the same IAM primitives as everything else. |
| Locking | S3-native `use_lockfile` | Terraform 1.10+ locks via S3 conditional writes. No DynamoDB table to provision, pay for, or forget before a first apply. DynamoDB remains the answer below 1.10. |
| Encryption | Customer-managed KMS key | State holds RDS endpoints, ARNs and any generated password. A CMK means the key policy, rotation and deletion are ours, and the key is a second gate on access. |
| Isolation | One key prefix per environment: `env/<name>/terraform.tfstate` | A mistake while applying staging cannot lock or corrupt production state. |
| Bucket protections | Versioning, `prevent_destroy`, public access blocked, TLS-only and correct-key-only bucket policy | State loss is unrecoverable in a way infrastructure loss is not: resources can be re-imported, state cannot be reconstructed. |
| History | 90 days of noncurrent versions | This is the recovery window for a bad apply. |

**Not Terraform workspaces.** Workspaces share one backend configuration and one
set of credentials, so production and staging state live in the same bucket under
the same access controls, and `terraform workspace select` is one command away from
applying the wrong thing. Directory-per-environment makes the environment explicit
in the path you `cd` into, allows genuinely different backends and provider
configurations per environment, and is a prerequisite for the multi-account layout
below. Workspaces are a good fit for short-lived per-developer or per-PR stacks,
which is a different problem.

**State is a secrets-bearing artifact** and is treated as one. Access is limited to
the two CI roles; the plan role additionally carries an explicit `Deny` on
`secretsmanager:GetSecretValue` and on `kms:Decrypt` outside the state key.

---

## Environment separation

**Implemented here:** directory per environment, separate state file, separate VPC
with a non-overlapping CIDR, separate KMS keys, separate everything. All three
environments call the same composition module; the only differences are in tfvars,
and every difference is annotated with why.

| | `staging` | `preprod` | `prod` |
|---|---|---|---|
| CIDR | `10.30.0.0/16` | `10.40.0.0/16` | `10.20.0.0/16` |
| `is_production` guard rails | off | **on** | on |
| RDS | single-AZ, `db.t4g.small` | **Multi-AZ**, `db.m7g.large` | Multi-AZ, `db.m7g.large` |
| NAT | single | per-AZ | per-AZ |
| Interface endpoints | off | on | on |
| Root filesystem | writable (ECS Exec on) | **read-only** (Exec off) | read-only (Exec off) |
| WAF managed rules | Count | **Block** | Count → Block once proven |
| Fargate | mostly Spot | on-demand | on-demand |
| Promotion gate | automatic | automatic | two independent approvals |
| ~Cost/month | ~$130 | ~$560 | ~$690 |

**Why three, and why pre-production is expensive.** Staging is cheap so it can be
noisy and disposable, and that cheapness is exactly what stops it validating
production. Three risks in the original design were all the same sentence —
*"staging cannot test this because staging is cheaper"*: Multi-AZ failover, the
read-only root filesystem, and WAF in Block mode. Pre-production runs
`is_production = true` and tests all three before production sees them. A
pre-production environment cheap enough to be free is a second staging.

Pre-production runs WAF **ahead** of production, on purpose: staging collects
false positives in Count, pre-production runs Block and finds out what Block
actually breaks, and production flips only once pre-production has run clean.
Without that step, the first time managed rules block anything in anger is
against a real merchant.

**Production guard rails are enforced in code, not in review.**
`modules/platform/main.tf` carries preconditions that fail the plan when
`is_production = true` and a safety setting has been relaxed — single NAT gateway,
single-AZ database, deletion protection off, a skippable final snapshot, fewer than
7 days of backups, fewer than two tasks, flow logs off, no critical alert
subscriber, or `apply_immediately`. "Someone will catch it in the pull request" is
not a control.

**Non-overlapping CIDRs** (`10.20.0.0/16` production, `10.30.0.0/16` staging) so the
VPCs can be peered or attached to a transit gateway later without renumbering.
Renumbering a live VPC is a migration, not a change.

**Target state: one AWS account per environment.** This repository is written for a
single account so it stays applicable without an AWS Organizations setup, and the
directory structure is already the right shape for the move — each environment has
its own provider block and `allowed_account_ids` guard. What changes:

- Accounts under AWS Organizations, with SCPs denying region and service use
  outside policy.
- The state bucket and CI roles move to a shared *management* account; the CI apply
  role assumes an execution role in each workload account.
- Each environment's provider block gains an `assume_role` block.

Why this matters more than the tidiness suggests: an account is AWS's only hard
blast-radius boundary. Service quotas, IAM mistakes and runaway spend are all
account-scoped. Within one account, a sufficiently broad IAM policy in staging can
reach production; across accounts it cannot.

---

## Secret handling

**Nothing sensitive is in this repository.** The committed `terraform.tfvars` files
contain sizing, thresholds and ARNs. Every credential is generated by AWS or by
Terraform directly into Secrets Manager and referenced by ARN.

**Database master credentials never pass through Terraform.**
`manage_master_user_password = true` has RDS generate the password, store it in
Secrets Manager under our CMK, and rotate it on AWS's schedule. There is no
`password` argument and no `random_password` for the master user, so the value
cannot appear in state, in plan output, or in a CI log.

**The application connects as a separate least-privilege role**, so a leaked
application secret does not also hand over DDL rights. The SQL creating that role
is in [modules/rds-postgres/README.md](modules/rds-postgres/README.md).

**The task never receives a secret as a literal.** `secret_references` maps an
environment variable name to a Secrets Manager ARN — including the `:json-key::`
suffix to pull a single field. The ECS agent resolves it at task start using the
*execution* role, so the value never enters the task definition or
`aws ecs describe-task-definition` output. The execution role's
`secretsmanager:GetSecretValue` is scoped to exactly the secrets referenced.

**The honest gap.** The application password *is* generated by Terraform and so *is*
in state. Mitigations: state is CMK-encrypted in a versioned, TLS-only bucket
readable only by the CI roles; the plan role is explicitly denied secret reads; and
`ignore_changes = [secret_string]` means that once rotation is running, the value in
state is stale rather than authoritative. The end state that removes the gap is IAM
database authentication — already enabled on the instance, with the `rds_iam` grant
in the bootstrap SQL, so the application can move to short-lived tokens signed by
its task role and hold no password at all. Tracked in
[docs/improvements.md](docs/improvements.md).

---

## Security posture

Against the brief's stated expectations:

| Expectation | How it is met |
|---|---|
| **No publicly exposed databases** | Four independent controls: `publicly_accessible = false`; database subnets with no default route; a security group whose only ingress rule references the application security group; and a subnet NACL permitting only 5432 from the application subnets. |
| **No SSH open to the internet** | No port 22 rule exists, from any source, on any security group. There is no bastion and no key material anywhere. Shell access, where enabled, is ECS Exec over SSM — IAM-authorised, CMK-encrypted, every session recorded to a log group retained for a year. **Note:** AWS does not support ECS Exec on a read-only root filesystem, so the two are mutually exclusive and a variable validation enforces the choice. Production keeps the hardened filesystem and has Exec *off*; obtaining a shell there is a reviewed, two-approval change. Staging runs the inverse so the path is exercised. |
| **No hardcoded secrets** | See [Secret handling](#secret-handling). Master password generated and rotated by AWS; application credentials referenced by ARN and resolved by the ECS agent at task start. |
| **No overly broad IAM policies** | Execution and task roles are hand-scoped rather than using `AmazonECSTaskExecutionRolePolicy`, which grants `logs:*` on `*` and ECR reads on every repository. Every role carries a permissions boundary. The two unavoidable `"*"` resources — `ecr:GetAuthorizationToken` and the `ssmmessages` channel actions — are called out with the reason in `modules/ecs-service/iam.tf`. The CI apply role is service- and region-scoped with explicit denies on self-modification and on destroying the state backend. |
| **No application workloads in public subnets** | Tasks run in private subnets with `assign_public_ip = false`. The public tier holds only the load balancer and NAT gateways, and even there `map_public_ip_on_launch = false`. |
| **No unencrypted production data stores** | RDS storage, Performance Insights, both credential secrets, all CloudWatch log groups and both SNS topics use customer-managed KMS keys with rotation enabled. Terraform state is CMK-encrypted. The one exception is the ALB access log bucket, which uses SSE-S3 because ALB log delivery does not support a CMK — documented in [modules/alb/README.md](modules/alb/README.md). |

Beyond the checklist:

- **Two KMS keys split by audience**, not by service: a `logs` key (read routinely
  by many engineers) and a `data` key (database and credentials). One key for both
  would work, and would mean the key is not a meaningful access boundary.
- **A permissions boundary on every workload role.** Without one, "the CI role can
  create IAM roles" is equivalent to "the CI role is an administrator" — create a
  role with `AdministratorAccess`, assume it, done.
- **Enumerated egress.** The AWS default of "all traffic to anywhere" is the
  posture that turns a compromised container into an exfiltration route.
- **Container hardening**: non-root UID, read-only root filesystem with an
  ephemeral `/tmp`, and an init process so SIGTERM actually reaches the
  application.
- **`desync_mitigation_mode = "strictest"`** plus `drop_invalid_header_fields`,
  which together close request smuggling.
- **WAF request logs redact** `authorization`, `cookie` and `x-api-key`, so
  credentials do not land in a widely readable log group.
- **Confused-deputy conditions** (`aws:SourceAccount` / `aws:SourceArn`) on every
  service trust policy.

---

## Observability and operations

**Two severities, not one.** A single channel mixing "customers cannot check out"
with "disk is at 70%" trains people to ignore both. `critical` pages; `warning`
goes to a ticket queue.

**Alarms are on rates and symptoms.** The 5xx alarm uses metric math —
`IF(requests > 0, 100 * errors / requests, 0)` — so it means the same thing at 10
requests per second as at 1000. Latency alarms on p95, not average, because an
average hides the tail users notice.

**`treat_missing_data` is set deliberately per alarm.** Traffic-derived metrics use
`notBreaching` (no traffic is not a fault). `RunningTaskCount` and
`FreeStorageSpace` use `breaching`, because a metric that stops arriving *is* the
condition being alarmed on.

**Thresholds sit above the autoscaling target.** ECS CPU alarms at 85% while
autoscaling targets 65%: at the target, the service is working as designed.
Alarming at the target would page on success.

The alarm inventory, and the two inputs that must be updated when the database
instance class changes, are in
[modules/observability/README.md](modules/observability/README.md).

**Operational access without SSH:**

```bash
aws ecs execute-command \
  --cluster  "$(terraform output -raw ecs_cluster_name)" \
  --task     "<task-id>" \
  --container app \
  --interactive \
  --command "/bin/sh"
```

Authorised by IAM, encrypted with the platform key, recorded to the exec audit log
group.

---

## Tagging strategy

**Five mandatory tags, enforced by a variable validation** in
`modules/platform/variables.tf`. A tagging strategy that is not enforced is a
tagging convention, and conventions decay.

| Tag | Answers |
|---|---|
| `Project` | What is this part of? |
| `Environment` | Can I safely touch it? |
| `Owner` | Who do I wake up? |
| `CostCentre` | Who pays for it? |
| `ManagedBy` | Will my console change be reverted? (`terraform` — yes) |

Plus `Repository` and `StatePath`, so anyone who finds a resource in the console
can find the code and the state file that own it.

**Applied via provider `default_tags`**, so nothing has to remember. Modules add:

| Tag | Applied to | Purpose |
|---|---|---|
| `Name` | everything | Console readability |
| `Component` | everything | `network`, `alb`, `compute`, `database`, `observability`, `security` |
| `Tier` / `Role` | subnets, route tables | Makes a mis-placed resource visible |
| `DataClassification` | data stores, secrets, keys | `confidential`, `internal`, `audit` — drives review scope |
| `Severity` | SNS topics | Alert routing |
| `KeyScope` | KMS keys | Which key protects what |

The same map is passed to the platform module as well as being set as
`default_tags`. That is deliberate: `default_tags` guarantees coverage, and passing
it explicitly is what allows the contract to be *validated*. Identical key/value
pairs between the two are a no-op.

**Two things still needed** that Terraform cannot do: activate `CostCentre`,
`Project` and `Environment` as **cost allocation tags** in Billing — until then
they are labels, not report dimensions — and add an Organizations **tag policy** so
untagged resources cannot be created outside Terraform.

---

## Cost

Indicative `eu-west-1` on-demand list prices, excluding data transfer and
request-volume charges. **Verify with the AWS Pricing Calculator before
budgeting** — these are estimates to show where the money goes, not a quote.

| Component | Production | Pre-production | Staging |
|---|---|---|---|
| RDS PostgreSQL | ~$310 (`db.m7g.large` Multi-AZ + 100 GB gp3) | ~$295 (same class, Multi-AZ, 50 GB) | ~$30 (`db.t4g.small` single-AZ + 20 GB) |
| Fargate tasks | ~$110 (3 × 1 vCPU / 2 GB) | ~$73 (2 × 1 vCPU / 2 GB) | ~$12 (2 × 0.5 vCPU / 1 GB, mostly Spot) |
| NAT gateways | ~$66 (2, one per AZ) | ~$66 (2, one per AZ) | ~$33 (1) |
| Interface VPC endpoints | ~$112 (7 services × 2 AZs) | ~$112 (7 × 2 AZs) | $0 (disabled) |
| Application Load Balancer | ~$25 | ~$22 | ~$20 |
| CloudWatch (logs, Insights, alarms) | ~$45 | ~$25 | ~$15 |
| WAF | ~$11 | ~$11 | ~$11 |
| KMS, Secrets Manager, S3 | ~$8 | ~$7 | ~$6 |
| **Approximate total** | **~$690/month** | **~$560/month** | **~$130/month** |

**The three largest levers, in order:**

1. **RDS instance class and Multi-AZ** — the biggest single line. Multi-AZ roughly
   doubles instance cost and is the one thing I would not remove from production. A
   Reserved Instance or Savings Plan on a stable production database is a 30–40%
   saving with no reliability cost at all, and is the first thing to do.
2. **Interface VPC endpoints (~$112)** — a security improvement, not a
   requirement. Trimming the set to ECR, Logs and Secrets Manager saves roughly
   $64/month; disabling them entirely saves all of it, at the cost of AWS API
   traffic going over NAT.
3. **Fargate** — `ARM64` is ~20% cheaper for the same capacity, and Compute Savings
   Plans apply to Fargate. Spot is ~70% cheaper and appropriate once the
   application's SIGTERM handling is proven, which is what staging is for.

What I would *not* cut: Multi-AZ, backup retention, flow logs, or per-AZ NAT in
production. Each is cheap relative to the failure it prevents. Full reasoning in
[docs/discussion-questions.md](docs/discussion-questions.md).

### Are these the right SKUs?

The sizes in tfvars are **starting points chosen from a specification, not from
measurements**, and they should be treated as provisional until there is load-test
data. What each choice is actually trading:

| Component | Chosen | Why not smaller | Why not larger |
|---|---|---|---|
| RDS `db.m7g.large` (2 vCPU / 8 GiB) | prod | `db.t4g.*` is burstable: exhausting CPU credits drops the instance to baseline and presents as sudden unexplained latency with no traffic change. That is a bad failure mode for a payments write path. | 2 vCPU is ample for a platform "starting small". Scale up on the triggers below, not pre-emptively. |
| Fargate 1 vCPU / 2 GiB × 3 | prod | Below ~0.5 vCPU, JVM/Node startup and GC contend with request serving. 3 tasks across 2 AZs means losing an AZ still leaves one serving. | Horizontal beats vertical here — more small tasks give better failure granularity and finer autoscaling steps. |
| `db.t4g.small` / 0.5 vCPU tasks | staging | Cheaper would stop exercising rolling deploys and cross-AZ balancing. | Staging exists to be cheap. |

**`db.t4g.large` in unlimited mode is a legitimate ~50% cheaper alternative for
production** and I would put it on the table in a real conversation. It is not the
default here because it trades a predictable cost for an unpredictable latency
cliff, and for merchant traffic I would rather pay for the predictability. If the
team accepts it, the `<prefix>-rds-cpu-credits-low` alarm now fires automatically
for any `db.t*` class — that guard exists precisely so the cheaper option is
monitorable rather than a silent risk.

**Right-size on triggers, not on a calendar:**

| Signal | Action |
|---|---|
| RDS CPU sustained > 70% at expected peak | Next instance size up, or find the query in Performance Insights first |
| `FreeableMemory` trending toward 10% | Size up — PostgreSQL will start spilling to disk |
| `DatabaseConnections` > 80% of max | Add RDS Proxy before adding instance size |
| Fargate CPU consistently < 30% at peak | Reduce `task_cpu` before reducing task count |
| `<prefix>-ecs-at-max-capacity` firing | Raise `max_capacity` — **and check the Fargate vCPU quota below** |

### Scalability limits, and the one that will bite first

| Layer | Scales by | Real ceiling |
|---|---|---|
| ALB | automatic | none in practice; pre-warm only for instant order-of-magnitude spikes |
| Fargate tasks | autoscaling, 3 → 12 | **the account's Fargate vCPU service quota**, not `max_capacity` |
| RDS writes | vertical only | instance size. Beyond that: read replicas, then partitioning |
| RDS connections | — | `max_connections`, hit long before CPU. This is the actual first ceiling |
| Subnet IPs | `/20` per subnet | ~4,091 addresses; `awsvpc` gives each task its own ENI and therefore one IP |
| NAT gateway | automatic | 55,000 concurrent connections *per destination*; `ErrorPortAllocation` alarms on it |

**The Fargate quota is the trap.** New AWS accounts have a low default On-Demand
Fargate vCPU quota, and production's `max_capacity = 12` at 1 vCPU per task can
exceed it. Autoscaling would then fail to place tasks during exactly the traffic
spike it exists to absorb — and the failure appears as ECS service events, not as
a metric anyone is watching. **Request a quota increase before launch**; it is a
support ticket with a lead time, not a config change. This is why the
`<prefix>-ecs-at-max-capacity` alarm was added.

**Connection exhaustion is the ceiling before CPU.** 12 tasks × a pool of 20 is
240 connections. `db.m7g.large` allows roughly 850, so there is headroom now — but
the margin shrinks with every task added, and exhaustion presents to users as a
hard failure rather than as slowness. RDS Proxy is item 3 in
[docs/improvements.md](docs/improvements.md) for this reason.

---

## Production readiness

**Ready as written**

- Multi-AZ at every layer: subnets, load balancer, tasks, database.
- Encryption at rest and in transit throughout, with customer-managed keys.
- No public database, no SSH, no plaintext secrets, no wildcard workload IAM.
- Rolling deployments with automatic rollback on failure.
- Autoscaling on two independent signals.
- Backups with a 30-day point-in-time-recovery window; deletion protection.
- Alarms routed by severity, with a dashboard laid out for triage.
- Flow logs, ALB access logs, WAF logs and an ECS Exec audit trail.
- Least-privilege CI identity with no long-lived keys.
- Production safety settings enforced by plan-time preconditions.

**Required before taking real merchant traffic**

1. **Route the critical SNS topic to a pager.** Email is a starting point, not an
   on-call rotation.
2. **Restore from a backup, in staging, and time it.** An untested backup is a
   hypothesis. This is the single highest-value item on the list.
3. **Load test to find the real limits**, then set `max_capacity`,
   `db_max_connections` and the WAF rate limit from measurements rather than from
   the estimates currently in tfvars.
4. **Move WAF managed rules from Count to Block** after reviewing sampled requests.
5. **Confirm `error_log_pattern` matches the application's log format.** A filter
   that never matches looks like coverage and is not.
6. **Add a connection pooler** (RDS Proxy or PgBouncer). Fargate task count times
   per-task pool size is how PostgreSQL connection limits get hit, and it happens
   during the traffic spike rather than before it.
7. **Write the runbooks** the dashboard links to.

Reasoning for each, and the next tier of work, is in
[docs/improvements.md](docs/improvements.md).

---

## Assumptions

Stated because these are what I would confirm in the first conversation with the
team.

1. **A single stateless HTTP application**, listening on 8080, that can run more
   than one replica and tolerates being stopped. If it holds session state in
   memory or has a singleton background worker, the ECS service configuration
   changes.
2. **The team has no dedicated platform group yet.** This drives the Fargate choice
   more than any technical factor.
3. **PostgreSQL is the only datastore.** No Redis, no queue, no search. The address
   plan reserves subnet offsets 12–15 for exactly this.
4. **Single region.** Multi-region is a different design and a much larger
   conversation, not an increment on this one.
5. **A container image already exists in ECR.** The image build pipeline is out of
   scope; this repository consumes an image reference.
6. **An ACM certificate and a hosted zone exist.** Certificate validation requires
   DNS control, usually owned outside the infrastructure repository, so the DNS
   record is a post-apply step rather than created here.
7. **Structured JSON application logs** with a `level` field. The error metric
   filter depends on this.
8. **PCI DSS is likely to matter eventually**, given "merchant-facing". I have
   assumed cardholder data is *not* stored in this database and that card
   processing is delegated to a provider. If that is wrong, the design needs
   network segmentation, a formal key management procedure, file integrity
   monitoring and quarterly scanning — a compliance programme, not a Terraform
   change.
9. **`eu-west-1`**, as a placeholder. Merchant data residency should drive this.

---

## Key trade-offs

The decisions where a reasonable engineer could disagree, with what I chose and
what it costs.

| Decision | Chosen | Alternative | Why, and the cost |
|---|---|---|---|
| Compute | **ECS Fargate** | EKS, EC2 ASG | No host patching, no control plane to run, per-task IAM. Costs a premium per vCPU-hour that becomes material at scale; the migration path is an EC2 capacity provider on the same cluster. Full comparison in [modules/ecs-service/README.md](modules/ecs-service/README.md). |
| Environment separation | **Directory per environment** | Terraform workspaces | Explicit, allows different backends and providers per environment, and is the shape the multi-account move needs. Costs some duplication of backend/provider files. |
| Composition layer | **`modules/platform`** | Environments call the five modules directly | Prevents silent drift between environments. Costs one layer of indirection for a reader. |
| State locking | **S3 native (`use_lockfile`)** | DynamoDB lock table | One less resource to provision and pay for. Requires Terraform >= 1.10. |
| KMS keys | **Two, split by audience** | One per environment; or one per service | Keeps "can read logs" and "can read customer data" as separate grants. Costs $1/month and a slightly larger policy surface. |
| Master DB password | **RDS-managed** | `random_password` in Terraform | The value never touches state or CI logs. Costs the ability to read it from a Terraform output — which is the point. |
| Application DB password | **Terraform-generated into Secrets Manager** | Placeholder secret populated out of band; or IAM auth from day one | Works on first apply with no manual step. Costs a copy of a live credential in state — mitigated, and removed entirely by the IAM-auth path. |
| Image tag ownership | **Terraform owns it** | CI calls `update-service`; Terraform ignores `task_definition` | One source of truth; rollback is a git revert. Costs coupling application deploys to infrastructure applies. Either is defensible; mixing them is not. |
| Modules | **Written from scratch** | `terraform-aws-modules/*` | The assessment is about the decisions a community module would hide. Costs re-implementing well-tested code. |
| Deployment strategy | **Rolling + circuit breaker** | CodeDeploy blue/green | Zero extra infrastructure, automatic rollback, no new failure modes. Costs the ability to shift a percentage of traffic and watch metrics before committing. |
| Flow log destination | **CloudWatch Logs** | S3 + Athena | An on-call engineer can query with Logs Insights instead of standing up Athena mid-incident. Costs materially more at sustained high volume. |
| Interface endpoints | **On in production, off in staging** | On everywhere; off everywhere | Production gets AWS API access with no internet route; staging saves ~$105/month. Costs a difference between environments — the only one in the AWS-API path. |
| WAF managed rules | **Count mode initially** | Block from the start | Blocking on day one risks blocking real merchants over a managed-rule false positive. Costs a window where the rules observe rather than protect. |
| Forwarded environment variables | **`type = any`** | Duplicate the object schema per environment | The schema lives in exactly one place and cannot drift. Costs type checking at the environment boundary; errors surface one layer in. |

---

## Verification

Not applied to AWS — the brief does not require it. Everything that *can* be
checked without an account has been, and the security scanners were **actually
run**, not merely wired into CI:

| Check | Result |
|---|---|
| `terraform fmt -check -recursive` | clean, 9 directories |
| `terraform validate` | passes in bootstrap, all 6 modules, all three environments |
| Dependency graph | 134 nodes / 193 edges; topological sort completes — **acyclic** |
| Tag coverage vs AWS provider schema | **81 of 81** taggable resources tagged |
| gitleaks — full git history *and* working tree | clean |
| Trivy — HIGH/CRITICAL | clean, with 2 suppressions carrying reasons and expiry dates |
| Checkov | 463 passed / 35 failed → all 20 triaged; **1 real defect fixed**, 18 documented skips; gate now clean |

**The Checkov run earned its keep.** It found that the CI apply role could call
`iam:PassRole`, `iam:UpdateAssumeRolePolicy` and `iam:PutRolePermissionsBoundary`
on `"*"` — each independently sufficient to escalate to administrator. All three
are now scoped to a name pattern, with `PassRole` further constrained by
`iam:PassedToService`. Full detail in
[docs/requirements-coverage.md](docs/requirements-coverage.md#the-iam-finding-in-full).

The graph check matters because of the deliberate two-way wiring between the
compute and database modules: ECS needs the database endpoint and secret ARNs,
while RDS needs the ECS security group. That is only safe because the dependencies
resolve at the resource level rather than the module level, and it is the kind of
thing that works right up until it does not — so it is verified rather than
assumed.

**Not verified:** anything requiring an AWS API call — instance class availability
in the region, ACM certificate validity, Fargate CPU/memory pairing acceptance,
IAM policy *evaluation* (a policy can be valid and still deny what is needed), and
whether the ALB log-delivery principal is right for the chosen region.

The likeliest first failure is a **service quota**, not a syntax error: the default
Fargate On-Demand vCPU quota on a new account can be lower than production's
`max_capacity = 12`, which would make autoscaling fail to place tasks during
exactly the spike it exists to absorb. That needs a quota increase request with a
lead time — see [Scalability limits](#scalability-limits-and-the-one-that-will-bite-first).

`tflint` with `deep_check` and a real plan against a sandbox account are the next
gates; both are wired into CI.

---

## Further reading

| Document | Contents |
|---|---|
| [docs/requirements-coverage.md](docs/requirements-coverage.md) | Line-by-line audit against the brief, with file references and honest status |
| [docs/pipeline.md](docs/pipeline.md) | **How AWS and GitHub authenticate**, the scanning layers, the two-person production gate, drift prevention |
| [docs/architecture.md](docs/architecture.md) | ASCII and Mermaid diagrams, request walkthrough, failure modes |
| [docs/discussion-questions.md](docs/discussion-questions.md) | The eight questions from the brief, answered |
| [docs/improvements.md](docs/improvements.md) | What I would add next, prioritised, with reasoning |
| [bootstrap/README.md](bootstrap/README.md) | State backend and CI identity |
| [modules/network/README.md](modules/network/README.md) | Address plan, egress design, cost dials |
| [modules/alb/README.md](modules/alb/README.md) | TLS, WAF rollout, the timeouts that must agree |
| [modules/ecs-service/README.md](modules/ecs-service/README.md) | **Why Fargate**, container hardening, deployment behaviour |
| [modules/rds-postgres/README.md](modules/rds-postgres/README.md) | Credential design, bootstrap SQL, engine version drift |
| [modules/observability/README.md](modules/observability/README.md) | Alarm design, `treat_missing_data`, severity routing |