# Module: rds-postgres

Multi-AZ, encrypted RDS for PostgreSQL in the private database subnets, plus the
credential design.

## What it creates

- `aws_db_instance`: Multi-AZ, `storage_encrypted` with a CMK,
  `publicly_accessible = false`, deletion protection, 14 days of backups,
  Performance Insights, Enhanced Monitoring, engine logs to CloudWatch.
- Subnet group across the private database subnets.
- Parameter group enforcing TLS and useful logging.
- Security group: one ingress rule, from the application security group only, on
  one port. No egress rules.
- Enhanced Monitoring IAM role.
- Application credential secret, encrypted with the CMK.

## Why the database cannot be reached from the internet

Three independent reasons, any one of which would be sufficient:

1. `publicly_accessible = false` — no public address is allocated.
2. The database subnets have no route to an internet or NAT gateway. Even with a
   permissive security group, there is no path for a packet to leave the VPC or
   for a response to reach an internet client.
3. The security group's only ingress rule references the application security
   group. Not a CIDR — a security group ID, so it cannot accidentally match
   something else that lands in the same address range.

The `network` module adds a fourth at the subnet level: a restrictive NACL
permitting only PostgreSQL from the application subnets.

## Credentials

Two secrets, because the master user and the application are different
principals with different risk profiles.

**Master credentials** are created and owned by RDS via
`manage_master_user_password`. AWS generates the password, stores it in Secrets
Manager under our CMK, and rotates it on its own schedule. Terraform never sees
the value — there is no `password` argument and no `random_password` for the
master user — so it cannot appear in state, in plan output, or in a CI log. These
are for migrations and administration only.

**Application credentials** are a separate, least-privilege role. A leaked
application secret should not hand over DDL rights. Terraform creates the secret
and generates the initial password; the SQL role is created by the migration
below.

### The trade-off, stated plainly

The generated application password *does* land in Terraform state. Mitigations:
state is encrypted with a CMK in a versioned, TLS-only bucket that only the CI
roles can read, and the plan role carries an explicit `Deny` on
`secretsmanager:GetSecretValue`. It is still a copy of a live credential in a
second place. Two things follow:

- `ignore_changes = [secret_string]` is set on the secret version, so once
  rotation is in place the value in state is stale rather than authoritative.
- The end state that removes the trade-off is IAM database authentication —
  `iam_database_authentication_enabled` is already on, so the application can
  move to short-lived tokens signed with the task role and hold no password at
  all. See `docs/improvements.md`.

### One-time bootstrap

Run once, with the master credentials, after the first apply. The role and grants
are the application's blast radius, so they are worth reading rather than
copying:

```sql
-- Connect as the master user to the initial database.
CREATE ROLE merchant_app LOGIN PASSWORD 'from-secrets-manager';

-- Connect, but nothing else at the database level.
REVOKE ALL ON DATABASE merchant FROM PUBLIC;
GRANT CONNECT ON DATABASE merchant TO merchant_app;

-- Read and write rows. No CREATE, so the application cannot alter its own
-- schema -- migrations run as the master user, deliberately.
GRANT USAGE ON SCHEMA public TO merchant_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO merchant_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO merchant_app;

-- Without this, every future migration has to remember to re-grant.
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO merchant_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO merchant_app;

-- For the eventual move to IAM authentication.
GRANT rds_iam TO merchant_app;
```

Reach the database with `aws ecs execute-command` into a running task, or an SSM
port-forwarding session — there is no bastion host and no open SSH port.

## Rotation

- **Master**: handled by AWS. `manage_master_user_password` rotates on AWS's
  schedule with no code to maintain.
- **Application**: needs a rotation Lambda in the database subnets using the
  `SecretsManagerRDSPostgreSQLRotationSingleUser` template. Not included here —
  it needs a VPC-attached function, and wiring it is a self-contained piece of
  work rather than part of the baseline. `ignore_changes = [secret_string]` means
  adding it later requires no change to this module.
- **Alternating-users rotation** is the zero-downtime pattern: two roles,
  rotation swaps between them, so a connection pool holding the old credential
  keeps working until it recycles. Single-user rotation can cause a brief
  authentication failure window for pooled connections.

## Parameter group

`rds.force_ssl = 1` rejects any non-TLS connection. Without it, a misconfigured
client sends credentials and card-adjacent data in plaintext across the VPC and
nothing complains.

`log_statement = 'ddl'`, not `'all'`. `all` writes every statement including
parameter values into CloudWatch Logs, which for a merchant platform means
card-adjacent data in a log group with a much wider read audience than the
database.

`shared_preload_libraries = pg_stat_statements` is what lets Performance Insights
name the query behind a latency spike. It is a static parameter, so it is applied
`pending-reboot`.

## Engine version and drift

Only two combinations are coherent, and a cross-variable validation enforces
that the choice is explicit:

| `engine_version` | `auto_minor_version_upgrade` | Result |
|---|---|---|
| `"16"` | `true` | AWS tracks the latest minor. No drift — the provider matches on the major prefix. **Default.** |
| `"16.4"` | `false` | Every patch is a reviewed commit. More control, and someone has to do the reviewing. |
| `"16.4"` | `true` | Perpetual drift: AWS moves forward, the next plan tries to move back. Rejected at plan time. |

`engine_version` is deliberately **not** in an `ignore_changes` block. Ignoring it
would prevent the drift and also silently swallow intentional upgrades, which is
the worse failure.

## Reliability and cost dials

| Setting | Effect |
|---|---|
| `multi_az` | The most important setting here. Off means an AZ failure is a full outage plus a restore, rather than a failover of 60-120 seconds. Roughly doubles instance cost. |
| `instance_class` | `db.t4g.*` are burstable. Running out of CPU credits presents as sudden unexplained latency with no corresponding traffic change — fine for non-production, risky for a production write path. `db.m7g.*` for steady load. |
| `backup_retention_period` | Also the point-in-time-recovery window. Validation rejects 0. |
| `max_allocated_storage` | Lets RDS grow the volume automatically. Running out of disk is one of the few ways to hard-stop a database. |
| `performance_insights_retention_period` | 7 days is free; 465/731 are billed and useful for correlating against month-end load. |
| `storage_iops` / `storage_throughput` | Leave null below 400 GiB — gp3 volumes under that size use fixed baseline performance and RDS rejects an explicit value. |

## Blue/green upgrades

`enable_blue_green_updates` makes RDS stage engine changes on a synchronised
replica and cut over in about a minute, instead of an in-place upgrade with a
multi-minute outage. It requires `rds.logical_replication = 1`, which this module
then sets — that parameter needs a reboot to take effect and increases WAL
volume, so it is off by default. Turn it on deliberately, ahead of a planned
upgrade, not as a permanent default.