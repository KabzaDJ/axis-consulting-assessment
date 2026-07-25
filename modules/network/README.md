# Module: network

Three-tier VPC across two or more availability zones, plus the outbound egress
design and the network-level audit trail.

## What it creates

- VPC with DNS support and hostnames enabled (required for RDS endpoint
  resolution and interface-endpoint private DNS).
- Public, private-application and private-database subnets, one of each per AZ.
- Internet gateway; NAT gateways with Elastic IPs (`per_az` or `single`).
- Route tables: shared public, one per AZ for the application tier, and one for
  the database tier that deliberately has **no default route**.
- S3 gateway endpoint; optional interface endpoints with their own security
  group.
- VPC flow logs to CloudWatch Logs with a scoped delivery role.
- Restrictive network ACL on the database subnets.
- The VPC's default security group, emptied of all rules.

## Address plan

With a `/16` VPC and `subnet_newbits = 4` (the defaults), each subnet is a
`/20`. Offsets are fixed per tier so a subnet's CIDR is a pure function of its
tier and AZ index:

| Offset | Tier | Example (`10.20.0.0/16`, 2 AZs) |
|---|---|---|
| 0-3 | `public` | `10.20.0.0/20`, `10.20.16.0/20` |
| 4-7 | `private-app` | `10.20.64.0/20`, `10.20.80.0/20` |
| 8-11 | `private-db` | `10.20.128.0/20`, `10.20.144.0/20` |
| 12-15 | reserved | future tiers: cache, internal NLB, EKS pod CIDRs |

`/20` per subnet is more than the current workload needs. That is deliberate:
re-CIDR-ing a live VPC is a migration rather than a change, and IP exhaustion in
the application tier is a common way for a growing platform to hit a wall
(awsvpc gives every Fargate task its own ENI, and one ENI consumes one address).

## Design notes

**AZ names as `for_each` keys.** Subnets key off the AZ name, not a list index.
If `data.aws_availability_zones` ever returns a different ordering, or a third
AZ is added, existing subnets keep their identity instead of being destroyed and
recreated with different CIDRs.

**Pin `availability_zones` in production.** The default picks the first
`az_count` opt-in-not-required zones. That is convenient for a first apply and
fragile afterwards — capture the `availability_zones` output into the
environment's tfvars once applied.

**Private means "no route".** Security groups say who may connect; the routing
table says whether a path exists. The database route table has only the implicit
local route, so a misconfigured security group on RDS still cannot produce an
internet-reachable database.

**`map_public_ip_on_launch = false` on public subnets.** The ALB brings its own
managed addresses and NAT gateways use explicit EIPs. Nothing in that tier
should get an automatic public IP, so the only thing auto-assign could do is
help something land there by mistake.

## Cost dials

| Setting | Effect |
|---|---|
| `nat_gateway_mode = "single"` | Saves ~$32/month per AZ removed. Introduces a single point of failure for all outbound traffic and cross-AZ data transfer charges. Non-production only. |
| `enable_s3_gateway_endpoint` | Free. Keeps ECR layer pulls off NAT, which is billed per GB. Leave on. |
| `enable_interface_endpoints` | ~$7.50/month per service per AZ; the default seven services across two AZs is ~$105/month. Buys AWS API access with no internet route at all. |
| `flow_log_max_aggregation_interval = 600` | Roughly 10x fewer log records than `60`, at the cost of coarser incident timelines. |
| `flow_log_retention_days` | Direct multiplier on CloudWatch Logs storage. |

## Inputs worth calling out

| Variable | Notes |
|---|---|
| `kms_key_arn` | Required when `enable_flow_logs` is true. The key policy must allow `logs.<region>.amazonaws.com`; the platform composition handles this. |
| `iam_permissions_boundary_arn` | Must be set when the CI apply role requires a boundary on `iam:CreateRole`, otherwise flow-log role creation is denied. |
| `enable_db_network_acl` | Defence in depth. Safe to leave on: the database tier needs no outbound access, because RDS monitoring and log exports are driven by the AWS control plane rather than through subnet routes. |