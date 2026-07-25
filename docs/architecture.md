# Architecture

Companion to the Mermaid diagram in the [root README](../README.md#architecture).
This document covers the ASCII rendering, what is public and what is private, the
request walkthrough, and the failure modes.

---

## Network layout

```
                          Internet
                              │
                     HTTPS 443 │ (HTTP 80 → 301 redirect)
                              ▼
                   ┌──────────────────────┐
                   │   Route 53 (alias)   │
                   └──────────┬───────────┘
                              ▼
                   ┌──────────────────────┐
                   │   WAFv2 web ACL      │  rate limit, IP reputation,
                   │   (regional)         │  common rules, SQLi
                   └──────────┬───────────┘
                              ▼
╔═════════════════════════════════════════════════════════════════════════╗
║  VPC  10.20.0.0/16                                                      ║
║                                                                         ║
║   ── AZ eu-west-1a ─────────────┬─── AZ eu-west-1b ──────────────────   ║
║                                 │                                       ║
║  ┌───────────────────────────┐  │  ┌───────────────────────────┐        ║
║  │ PUBLIC  10.20.0.0/20      │  │  │ PUBLIC  10.20.16.0/20     │        ║
║  │                           │  │  │                           │        ║
║  │  ┌─────────────────────── ALB (internet-facing) ──────────┐  │       ║
║  │  │  :443 TLS 1.2/1.3   ·   :80 → 301   ·   access logs→S3 │  │       ║
║  │  └────────────────────────────┬───────────────────────────┘  │       ║
║  │                           │  │  │                           │        ║
║  │  ┌────────────────┐       │  │  │  ┌────────────────┐       │        ║
║  │  │ NAT gateway    │       │  │  │  │ NAT gateway    │       │        ║
║  │  │ + Elastic IP   │       │  │  │  │ + Elastic IP   │       │        ║
║  │  └───────┬────────┘       │  │  │  └───────┬────────┘       │        ║
║  └──────────│────────────────┘  │  └──────────│────────────────┘        ║
║             │                   │             │      route: 0.0.0.0/0   ║
║             │                   │             │          → IGW          ║
║ ════════════│═══════════════════│═════════════│════════════════════════ ║
║             │      HTTP 8080 to container port│                         ║
║             │              ▼    │             ▼                         ║
║  ┌──────────│────────────────┐  │  ┌──────────│────────────────┐        ║
║  │ PRIVATE APP 10.20.64.0/20 │  │  │ PRIVATE APP 10.20.80.0/20 │        ║
║  │                           │  │  │                           │        ║
║  │   ┌───────────────────┐   │  │  │   ┌───────────────────┐   │        ║
║  │   │  Fargate task     │   │  │  │   │  Fargate task     │   │        ║
║  │   │  awsvpc, own ENI  │   │  │  │   │  awsvpc, own ENI  │   │        ║
║  │   │  no public IP     │   │  │  │   │  no public IP     │   │        ║
║  │   │  non-root, RO FS  │   │  │  │   │  non-root, RO FS  │   │        ║
║  │   └─────┬────────┬────┘   │  │  │   └─────┬────────┬────┘   │        ║
║  │         │        │        │  │  │         │        │        │        ║
║  │   ┌─────▼──────────────┐  │  │  │   ┌─────▼──────────────┐  │        ║
║  │   │ Interface VPC      │  │  │  │   │ Interface VPC      │  │        ║
║  │   │ endpoints (ENIs)   │  │  │  │   │ endpoints (ENIs)   │  │        ║
║  │   │ ECR·Logs·Secrets   │  │  │  │   │ KMS·SSM            │  │        ║
║  │   └────────────────────┘  │  │  │   └────────────────────┘  │        ║
║  └───────────────│───────────┘  │  └───────────────│───────────┘        ║
║                  │              │                  │  route: 0.0.0.0/0  ║
║                  │              │                  │   → NAT (same AZ)  ║
║ ═════════════════│══════════════│══════════════════│═══════════════════ ║
║                  │ 5432, TLS required, SG-to-SG    │                    ║
║                  ▼              │                  ▼                    ║
║  ┌───────────────────────────┐  │  ┌───────────────────────────┐        ║
║  │ PRIVATE DB 10.20.128.0/20 │  │  │ PRIVATE DB 10.20.144.0/20 │        ║
║  │  ╔═════════════════════╗  │  │  │  ╔═════════════════════╗  │        ║
║  │  ║ RDS PostgreSQL      ║◄─┼──┼──┼─►║ synchronous standby ║  │        ║
║  │  ║ PRIMARY             ║  │  │  │  ║ (Multi-AZ)          ║  │        ║
║  │  ║ CMK-encrypted       ║  │  │  │  ║ CMK-encrypted       ║  │        ║
║  │  ╚═════════════════════╝  │  │  │  ╚═════════════════════╝  │        ║
║  │                           │  │  │                           │        ║
║  │  NO default route ────────┼──┼──┼── NO default route        │        ║
║  │  NACL: only 5432 from app │  │  │  NACL: only 5432 from app  │       ║
║  └───────────────────────────┘  │  └───────────────────────────┘        ║
║                                 │                                       ║
║  Reserved: offsets 12-15 (10.20.192.0/20+) for cache, internal NLB,     ║
║  or EKS pod CIDRs.                                                      ║
╚═════════════════════════════════════════════════════════════════════════╝
```

---

## What is public, and what is private

| | Publicly reachable | Public IP | Route to internet |
|---|---|---|---|
| Route 53 record | yes | — | — |
| WAF web ACL | yes (inline with ALB) | — | — |
| **Application Load Balancer** | **yes, 443 and 80 only** | yes (AWS-managed) | inbound + outbound |
| NAT gateway | no — no inbound path exists | yes (Elastic IP) | outbound only |
| **Fargate tasks** | **no** | no | outbound only, via NAT |
| Interface VPC endpoints | no | no | none (they *are* the destination) |
| **RDS PostgreSQL** | **no** | no | **none at all** |
| Secrets Manager / KMS / CloudWatch | AWS API, IAM-gated | — | — |
| ALB access log bucket | no — public access blocked | — | — |

The public subnets are named for what may live in them, not for what happens to be
there: load balancers and NAT gateways. Nothing else is placed there, and
`map_public_ip_on_launch = false` means anything that lands there by mistake does
not get an address.

**"Private" is enforced by routing, not only by security groups.** Security groups
say who may connect; the route table says whether a path exists. The database route
table holds only the implicit local route — so even a permissive security group on
RDS cannot produce an internet-reachable database.

---

## Request walkthrough

### Inbound: a merchant loads their dashboard

```mermaid
sequenceDiagram
    participant C as Client
    participant R as Route 53
    participant W as WAF
    participant A as ALB
    participant T as Fargate task
    participant D as RDS primary
    participant S as Secrets Manager

    Note over T,S: at task start, before any request
    T->>S: execution role resolves DB_USER / DB_PASSWORD
    S-->>T: values injected as env vars (never in the task definition)

    C->>R: DNS merchant.example.com
    R-->>C: ALB alias
    C->>A: TLS handshake (1.2/1.3, ELBSecurityPolicy-TLS13-1-2-2021-06)
    A->>W: evaluate request
    alt rate limit / managed rule match
        W-->>C: 403 (logged, credentials redacted)
    else allowed
        W-->>A: pass
        A->>A: pick target — least outstanding requests
        A->>T: HTTP 8080 to task ENI (private IP target)
        T->>D: 5432, TLS required by rds.force_ssl
        D-->>T: rows
        T-->>A: 200
        A-->>C: 200 over the original TLS connection
        A->>A: access log line → S3
    end
```

**Six things happen at the boundary, in order:** DNS resolution, TLS termination
against the ACM certificate, WAF evaluation, target selection, forwarding over
plain HTTP inside the VPC, and an access log write.

TLS terminates at the load balancer and the hop to the task is HTTP. That is a
deliberate simplification for a baseline: the traffic crosses only AWS-managed
network inside a single VPC, and re-encrypting requires certificate material inside
the container. End-to-end TLS is in [improvements](improvements.md) and is the right
next step if a compliance scope requires encryption in transit *within* the VPC.

### Outbound: the task calls a payment provider

```
Fargate task (private app subnet)
  → security group egress: 443 to 0.0.0.0/0 (explicitly enumerated, not "all")
  → route table for its own AZ: 0.0.0.0/0 → NAT gateway in the same AZ
  → NAT gateway performs source NAT to its Elastic IP
  → internet gateway
  → payment provider, which sees a stable EIP it can allow-list
```

Return traffic is stateful at both the NAT gateway and the security group; nothing
inbound is opened.

### Outbound: the task calls an AWS API

With interface endpoints enabled (production), `secretsmanager.eu-west-1.amazonaws.com`
resolves via private DNS to an endpoint ENI in the same subnet. The request never
leaves the VPC, never touches NAT, and incurs no NAT data processing charge. With
them disabled (staging), the same call goes out through NAT to the public AWS
endpoint.

### DNS, which is easy to get wrong

The task's security group must allow egress on **UDP and TCP 53 to the VPC CIDR**,
because the Route 53 Resolver sits at the VPC base address plus two. A task that can
reach 443 but not 53 cannot resolve the name it needs to connect to, and the failure
presents as a network problem rather than as a security group problem. TCP is
included because responses over 512 bytes — which includes many AWS endpoint answers
— fall back to it.

---

## Failure modes

### One availability zone fails

```
BEFORE                                    DURING AZ-a FAILURE
─────────────────────────────             ─────────────────────────────
ALB       in AZ-a and AZ-b                ALB       AZ-b node serves all traffic;
                                                    health checks stop returning
                                                    the AZ-a target
Tasks     2 in AZ-a, 1 in AZ-b            Tasks     1 healthy in AZ-b; ECS places
                                                    replacements in AZ-b
NAT       one per AZ                      NAT       AZ-b egress unaffected
                                                    (this is why per-AZ)
RDS       primary AZ-a, standby AZ-b      RDS       automatic failover to AZ-b,
                                                    60-120s, same DNS endpoint
```

No human action is required. The full sequence, timings and what to watch are in
[discussion-questions.md](discussion-questions.md).

### A deployment introduces a bad build

```
new tasks start → fail ALB health checks → never reach steady state
  → deployment circuit breaker trips
  → ECS restores the previous task definition automatically
  → old tasks were never stopped (minimum_healthy_percent = 100)
  → no customer impact; wait_for_steady_state fails the CI job
```

### The database becomes the bottleneck

`FreeableMemory` and `DatabaseConnections` alarms fire to the warning topic before
users notice, because connection exhaustion presents as a hard failure rather than
as slowness. Performance Insights names the specific query — which is why
`shared_preload_libraries = pg_stat_statements` is set.

### A container is compromised

What the attacker gets, and what stops the next step:

| Attempt | Blocked by |
|---|---|
| Write a tool to disk and run it | read-only root filesystem; only `/tmp` is writable, and it is ephemeral |
| Escalate to root inside the container | non-root UID (10001) |
| Reach another task directly | task security group has no ingress except from the ALB |
| Reach the database as an admin | the application connects as a least-privilege role with no DDL rights |
| Exfiltrate over an arbitrary port | egress is enumerated: 443 and DNS only |
| Read another environment's secrets | separate KMS keys, separate accounts in the target design |
| Assume a broader IAM role | the task role holds only the SSM channel actions; a permissions boundary caps whatever it could become |
| Do any of this unobserved | VPC flow logs, ALB access logs, CloudTrail, and the ECS Exec audit log |

The residual exposure is what the task role and the application's database role
legitimately hold. That is the correct thing to minimise, and it is why the task
role starts empty and application permissions must be passed in explicitly.

---

## Address plan

`/16` VPC, `subnet_newbits = 4`, so each subnet is a `/20`. Tier offsets are fixed,
which makes a subnet's CIDR a pure function of its tier and AZ index.

| Offset | Tier | AZ-a | AZ-b | AZ-c (if `az_count = 3`) |
|---|---|---|---|---|
| 0–3 | `public` | `10.20.0.0/20` | `10.20.16.0/20` | `10.20.32.0/20` |
| 4–7 | `private-app` | `10.20.64.0/20` | `10.20.80.0/20` | `10.20.96.0/20` |
| 8–11 | `private-db` | `10.20.128.0/20` | `10.20.144.0/20` | `10.20.160.0/20` |
| 12–15 | reserved | `10.20.192.0/20` onward — cache, internal NLB, EKS pod CIDRs |

Staging uses the identical layout under `10.30.0.0/16`.

`/20` (4091 usable addresses) is more than the current workload needs, deliberately.
Re-CIDR-ing a live VPC is a migration rather than a change, and IP exhaustion in the
application tier is a common way for a growing platform to hit a wall — `awsvpc`
gives every Fargate task its own ENI, and every ENI consumes an address.

Subnets use the **AZ name** as their `for_each` key rather than a list index, so
adding a third AZ appends subnets instead of renumbering and recreating the existing
ones.