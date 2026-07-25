# Module: observability

Alert routing, alarms and an operational dashboard. The scope is deliberately
"enough to run this in production on day one", not a full observability
platform — see `docs/improvements.md` for what comes next.

## What it creates

- Two SNS topics, `critical` and `warning`, KMS-encrypted, with policies
  permitting CloudWatch and RDS to publish.
- An RDS event subscription for failover, low storage and maintenance events.
- Eleven metric alarms plus one per NAT gateway.
- A log metric filter turning application error lines into an alarmable metric.
- A CloudWatch dashboard laid out in on-call triage order.

## Two severities, not one

A single alert channel that mixes "customers cannot check out" with "disk is at
70%" trains people to ignore both, and the second one is the one that matters.

| | Routes to | Means |
|---|---|---|
| `critical` | page someone | customer-visible impact, or about to be |
| `warning` | ticket or chat | needs attention today |

Critical: 5xx rate, ELB-generated 5xx, running tasks below minimum, free storage
low, NAT port allocation failures, RDS failover events.
Warning: p95 latency, unhealthy targets, CPU/memory pressure, connection count,
application error volume.

Email subscriptions are the starting point because they need no third-party
integration. Before go-live, point the critical topic at PagerDuty or Opsgenie so
an alert has an owner and an escalation path rather than an inbox.

## Alarm design

**Rates, not counts.** The 5xx alarm uses metric math —
`IF(requests > 0, 100 * errors / requests, 0)` — so it means the same thing at 10
requests per second as at 1000. A fixed count of "50 errors in 5 minutes" is
either noise at high traffic or blindness at low traffic. The `IF` guard also
avoids dividing by zero overnight, which would otherwise park the alarm in
`INSUFFICIENT_DATA`.

**p95, not average.** An average response time hides the tail that users
actually notice. p50, p95 and p99 are all on the dashboard; p95 is what alarms.

**`treat_missing_data` is set per alarm, not left at the default.** This is the
setting most often left wrong:

| Alarm | Setting | Why |
|---|---|---|
| Traffic-derived (5xx, latency, unhealthy) | `notBreaching` | No data means no traffic, which is not a fault. |
| `RunningTaskCount` low | `breaching` | If the metric stops arriving, the thing reporting it has gone away — which is exactly the condition. |
| `FreeStorageSpace` low | `breaching` | Running out of disk stops a database dead. Assume the bad case. |
| Database CPU, memory, connections | `missing` | Retains prior state rather than inventing one. |

**Thresholds above the autoscaling target.** ECS CPU alarms at 85% while
autoscaling targets 65%. At the target the service is working as designed;
sustained well above it means scaling is not keeping up, usually because
`max_capacity` has been reached. Alarming at the target would page on success.

**Derived thresholds.** The free-storage threshold is a percentage of
`allocated_storage`, not a byte count. A hardcoded "10 GB free" alarm silently
becomes a 2% alarm the first time storage is resized.

**The NAT port allocation alarm** is there for a specific silent failure: a NAT
gateway runs out of source ports against one popular destination, the application
starts seeing intermittent connection timeouts to a payment provider, and nothing
in the application logs explains it. `ErrorPortAllocation > 0` names it
immediately.

**Memory has no autoscaling policy**, so `ecs_memory_high` is the only warning
before tasks are OOM-killed — which presents as random restarts rather than as a
resource problem.

## Metrics versus logs

Metrics show that requests failed; logs show why. The log metric filter closes a
specific gap: failures that never reach the load balancer as a 5xx — a failing
background job, an unhandled error in an async path.

`error_log_pattern` defaults to a structured-JSON filter (`{ $.level = "ERROR" }`).
**Adjust it to the application's actual log format.** A pattern that never matches
is worse than no alarm at all, because the dashboard looks like coverage.

`default_value = 0` on the metric transformation matters: without it, quiet
periods report no data instead of zero, and the alarm sits in
`INSUFFICIENT_DATA` rather than `OK`.

## Instance-derived inputs

`db_instance_memory_gb` and `db_max_connections` have to be passed in because
CloudWatch does not publish them. PostgreSQL on RDS derives `max_connections`
from instance memory (roughly `memory_bytes / 9531392`), so **both need updating
when the instance class changes**, or the connection alarm quietly stops being
meaningful. This is the module's least satisfying seam; the alternative is
maintaining an instance-class lookup table, which goes stale differently.