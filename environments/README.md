# Environments

One directory per environment. Each contains a backend block, a provider block, tfvars,
and a single call to `modules/platform`.

```
environments/
├── prod/       10.20.0.0/16   Multi-AZ, per-AZ NAT, on-demand Fargate
├── preprod/    10.40.0.0/16   production-shaped: same guard rails, fewer tasks
└── staging/    10.30.0.0/16   single-AZ, single NAT, mostly Spot
```

## Why pre-production exists

Staging is deliberately cheap, and that cheapness is what stops it validating
production. Three open risks were all the same sentence — *"staging cannot test
this because staging is cheaper"*:

| Risk | Staging | Pre-production |
|---|---|---|
| RDS Multi-AZ failover untested | single-AZ | **Multi-AZ** — failover is exercisable with `reboot-db-instance --force-failover` |
| Read-only root filesystem unvalidated | writable, so ECS Exec works | **read-only**, Exec off — matches production exactly |
| WAF Block mode never exercised | Count | **Block** — ahead of production, so Block is proven before merchants meet it |

Pre-production sets `is_production = true`, which engages the same plan-time guard
rails production runs under. That is the most important line in
`environments/preprod/main.tf`: an environment allowed to relax those is not a
pre-production environment, it is a second staging that gives false confidence.

Differences from production are limited to **quantity** — two tasks instead of
three, 50 GB of storage instead of 100, shorter retention. Never **shape**,
because a difference in shape is a difference this environment will not catch.

## Adding an environment

```bash
cp -r staging dev
cd dev
```

Then change, in order:

1. `backend.tf` — the state `key` (`env/dev/terraform.tfstate`)
2. `main.tf` — `environment`, `Environment` tag, `StatePath` tag
3. `terraform.tfvars` — `aws_account_id`, a non-overlapping `vpc_cidr`
   (`10.40.0.0/16`), the certificate ARN, the image reference, sizing

CIDRs are assigned deliberately non-overlapping so the VPCs can later be peered or
attached to a transit gateway without renumbering. Renumbering a live VPC is a
migration, not a change.

## Why directories and not workspaces

Workspaces share one backend configuration and one set of credentials. Production and
staging state would live in the same bucket path under the same access controls, and
`terraform workspace select` is one command away from applying the wrong thing.

Directories make the environment explicit in the path you `cd` into, allow genuinely
different backends and provider configurations per environment, and are a prerequisite
for the one-account-per-environment target. The cost is duplicating a backend and
provider file per environment — about fifteen lines.

Workspaces are a good fit for short-lived per-developer or per-PR stacks. That is a
different problem, and it wants a different composition module (shared network and
database, per-PR ECS services routed by ALB listener rules) rather than a full VPC per
pull request.

## The `type = any` variables

`variables.tf` in each environment declares the forwarded configuration objects as
`type = any`. The real schema — with `optional()` defaults and validation — lives once,
in `modules/platform/variables.tf`.

The alternative is copying those object type definitions into every environment, which
means three or more places to keep in sync, and they would eventually diverge. The cost
is that a tfvars typo surfaces at the platform module boundary rather than at the
environment boundary; the error message names the attribute either way.

## Production protections

`modules/platform` enforces production safety settings with plan-time preconditions —
Multi-AZ, deletion protection, final snapshots, backup retention, per-AZ NAT, minimum
task count, flow logs, a critical alert subscriber, and no `apply_immediately`. See
[modules/platform/README.md](../modules/platform/README.md#production-guard-rails).

Two protections deliberately live *outside* Terraform, because `lifecycle` blocks cannot
be made conditional on a variable and hardcoding them in a shared module would also
block `terraform destroy` in staging:

- **NAT Elastic IPs.** These are the addresses payment providers allow-list. Losing one
  means chasing allow-list changes with every partner. Protect them with an
  Organizations SCP or an IAM policy denying `ec2:ReleaseAddress` in the production
  account.
- **The production database.** `deletion_protection` covers the API path;
  `skip_final_snapshot = false` covers the Terraform path. An SCP denying
  `rds:DeleteDBInstance` outside a break-glass role closes the rest.

## Applying

```bash
cd environments/<env>
terraform init
terraform plan -out=tfplan
terraform apply tfplan
terraform output next_steps      # the manual post-apply actions
```

In normal operation this runs in CI, gated on a protected GitHub Environment. The AWS
apply role's trust policy only accepts OIDC tokens carrying `environment:<name>`, so
the approval gate is enforced by IAM rather than by workflow logic — it cannot be
bypassed by pushing a branch.