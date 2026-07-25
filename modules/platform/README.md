# Module: platform

Composition module. It creates the environment's KMS keys, wires the five component
modules together, and enforces the production guard rails. It creates no
infrastructure of its own beyond the keys.

## Why this layer exists

Without it, each environment directory calls `network`, `alb`, `ecs-service`,
`rds-postgres` and `observability` directly and repeats the wiring between them. That
gives per-environment freedom and guarantees the environments drift apart: someone adds
a component to production, staging does not get it, and the gap surfaces during an
incident.

With it, an environment is a backend block, a provider block, tfvars, and one module
call. Divergence becomes something you write down in tfvars rather than something that
happens by omission.

**The cost:** one more layer of indirection. Tracing a value from
`environments/prod/terraform.tfvars` to the resource it configures means passing
through `main.tf` here. That is a real readability cost, paid once per reader, against
a drift cost paid continuously.

## The wiring

```
network ──┬─→ alb              public subnet IDs
          ├─→ ecs-service      private app subnet IDs, VPC ID, VPC CIDR (for DNS egress)
          ├─→ rds-postgres     private db subnet IDs
          └─→ observability    NAT gateway IDs (port-exhaustion alarms)

alb ──────┬─→ ecs-service      security group ID, target group ARN, ARN suffixes
          └─→ observability    ALB + target group ARN suffixes (CloudWatch dimensions)

ecs ──────┬─→ rds-postgres     app security group ID (rds writes BOTH rule sides)
          └─→ observability    cluster name, service name, log group name

rds ──────┬─→ ecs-service      endpoint + secret ARNs (as task configuration)
          └─→ observability    instance ID and ARN
```

**Note the two-way edge between compute and database.** ECS needs the database
endpoint and secret ARNs; RDS needs the ECS security group. This is not a cycle,
because the dependencies resolve at the *resource* level: `aws_security_group.app` is
created by the compute module and depends on nothing in the database module, while
`aws_db_instance.this` is what the compute module's task definition waits on. Verified
by topologically sorting `terraform graph` — see the root README's Verification
section. It is the kind of arrangement that works right up until it does not, so it is
checked rather than assumed.

**Security group rule convention:** the module that owns the *destination* writes both
sides of the pair. `ecs-service` writes ALB→task egress and task←ALB ingress;
`rds-postgres` writes task→database egress and database←task ingress. Without a
convention like this, two modules each need the other's security group ID and the graph
really would be cyclic.

## Encryption keys

Two customer-managed keys per environment, split by **audience** rather than by service:

| Key | Protects | Read by |
|---|---|---|
| `logs` | CloudWatch log groups, ECS Exec channel, SNS topics | many engineers, routinely |
| `data` | RDS storage, Performance Insights, credential secrets | a handful of principals, and AWS services on their behalf |

One key for both would work and cost a dollar less per month. It would also mean the
key is not a meaningful access boundary: anyone able to decrypt a log group could
decrypt a database snapshot. Splitting them keeps "can read logs" and "can read
customer data" as separate grants.

Customer-managed rather than AWS-managed, because AWS-managed keys cannot have a key
policy, cannot be shared cross-account for disaster-recovery snapshot copies, and their
rotation is not under our control.

The `logs` key policy needs explicit service-principal statements — `logs.<region>`,
`delivery.logs` (for WAF), and the SNS publishers. CloudWatch Logs and SNS encrypt on
their own behalf rather than the caller's, so an IAM policy on the writer is not
sufficient. Getting the SNS statement wrong is a particularly nasty failure: alarms
fire and the notification silently fails to deliver.

## Production guard rails

`terraform_data.production_guard_rails` carries `precondition` blocks that fail the
plan when `is_production = true` and a safety setting has been relaxed:

| Precondition | Prevents |
|---|---|
| `database.multi_az` | an AZ failure becoming an outage plus a restore |
| `database.deletion_protection` | an API call deleting the database |
| `!database.skip_final_snapshot` | an accidental destroy becoming permanent data loss |
| `database.backup_retention_period >= 7` | a point-in-time-recovery window too short to be useful |
| `load_balancer.enable_deletion_protection` | the same, for the entry point |
| `network.nat_gateway_mode == "per_az"` | all outbound traffic depending on one AZ |
| `compute.min_capacity >= 2` | one task loss being an outage |
| `network.enable_flow_logs` | having no record of what connected to what |
| `alerting.critical_emails` non-empty | alarms with no subscriber |
| `!database.apply_immediately` | a parameter change triggering an unplanned mid-day reboot |

These exist because "someone will catch it in the pull request" is not a control. The
practical scenario they prevent: copying staging's tfvars into production and adjusting
a few values, which without these would silently produce a single-AZ, unprotected
production database that plans and applies cleanly.

They are attached to `terraform_data` rather than to a real resource so they evaluate
before anything is created, and produce a clear message rather than a mid-apply
failure.

## Grouped variables

Configuration is grouped into `network`, `load_balancer`, `compute`, `database` and
`alerting` objects rather than flattened into forty prefixed variables. The environment
tfvars is the artifact a reviewer reads most carefully, and

```hcl
database = {
  multi_az                = true
  backup_retention_period = 30
}
```

reads better there than `database_multi_az` and `database_backup_retention_period` in a
flat list. `optional()` supplies every default, so an environment only states what
differs from the baseline.

The tag contract is validated here: `Project`, `Environment`, `Owner`, `CostCentre` and
`ManagedBy` are mandatory. A tagging strategy that is not enforced is a tagging
convention, and conventions decay.

## Outputs

Beyond the usual identifiers, `next_steps` returns an ordered list of the manual actions
required after a first apply — creating the application database role, pointing DNS,
confirming SNS subscriptions, pinning AZs, distributing NAT EIPs, and moving WAF to
Block. It is an output rather than a README section so it appears at the end of every
apply and cannot be missed.