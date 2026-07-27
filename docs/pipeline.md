# Pipeline: security, approvals, and how AWS and GitHub talk

Covers the CI/CD design, the scanning layers, how GitHub authenticates to AWS,
the two-person production gate, and how out-of-band changes are prevented and
detected.

---

## How AWS and GitHub communicate

**Short answer: they don't, in the sense of a persistent connection. GitHub calls
AWS, one-way, using a short-lived token it exchanges for temporary credentials.
There are no AWS access keys stored in GitHub.**

### The mechanism: OpenID Connect federation

`bootstrap/github_oidc.tf` registers GitHub's token service as an OIDC identity
provider in the AWS account. AWS then trusts tokens signed by GitHub, and IAM
role trust policies decide *which* tokens are acceptable.

```mermaid
sequenceDiagram
    participant W as GitHub Actions job
    participant G as token.actions.githubusercontent.com
    participant S as AWS STS
    participant A as AWS APIs

    Note over W: job declares permissions: id-token: write
    W->>G: request OIDC token for audience sts.amazonaws.com
    G-->>W: JWT, signed by GitHub, ~5 min lifetime
    Note over W: claims include repo, ref, environment,<br/>workflow, actor, run_id

    W->>S: AssumeRoleWithWebIdentity(role_arn, JWT)
    S->>G: fetch GitHub's public signing keys (JWKS)
    S->>S: verify signature, expiry, audience
    S->>S: evaluate the role's trust policy against the token claims
    alt claims match the trust policy
        S-->>W: temporary credentials, 1 hour max
        W->>A: terraform plan / apply
    else claims do not match
        S-->>W: AccessDenied
    end
```

### What the trust policy actually checks

Two conditions, and the second is the one that matters:

```hcl
condition {                              # who is asking
  test     = "StringEquals"
  variable = "token.actions.githubusercontent.com:aud"
  values   = ["sts.amazonaws.com"]
}

condition {                              # from where, exactly
  test     = "StringEquals"
  variable = "token.actions.githubusercontent.com:sub"
  values   = ["repo:OWNER/REPO:environment:prod"]
}
```

Without the `sub` condition, **any GitHub repository on the internet** could
assume the role — the OIDC provider trusts GitHub, and every repository's token
is signed by the same GitHub. The `sub` claim is what narrows that to one
repository and one context.

The two roles are deliberately asymmetric in what they accept:

| Role | Accepted `sub` claims | Why |
|---|---|---|
| `terraform-ci-plan` | `repo:OWNER/REPO:pull_request`, `repo:OWNER/REPO:ref:refs/heads/main` | Any PR needs a plan. Read-only, so a wide trust is acceptable. |
| `terraform-ci-apply` | `repo:OWNER/REPO:environment:staging`, `...:environment:preprod`, `...:environment:prod` | **Environment, not branch.** GitHub only issues a token with an `environment:` claim *after* the environment's protection rules have been satisfied. |

That last row is the important design point. **The approval gate is enforced by
IAM, not by workflow logic.** A workflow cannot skip the approval by removing a
job condition or by pushing to a differently-named branch — without an approved
deployment there is no token carrying `environment:prod`, and without that claim
STS refuses the role. Someone who can edit the workflow file still cannot deploy
to production unapproved.

### Why not access keys

An IAM user access key in GitHub secrets is a long-lived credential sitting in a
system with a large attack surface (actions, forks, third-party marketplace
actions, anyone with repository admin). It does not expire, it does not identify
*which* workflow used it, and rotating it is a manual job that gets deferred.
OIDC credentials last one hour, are scoped to a single job, and every use appears
in CloudTrail with the `role-session-name` this pipeline sets
(`tf-apply-prod-<run_id>`) — so an API call can be traced back to a specific
workflow run.

### Traffic in the other direction

AWS does not call GitHub. The only AWS→outside paths are SNS notifications to
alert destinations, and they carry no GitHub credentials. Nothing in AWS holds a
GitHub token.

If AWS ever needs to trigger GitHub — for example, an ECR push starting a
deployment — the right shape is EventBridge → Lambda → GitHub `repository_dispatch`
with a fine-grained GitHub App token in Secrets Manager. That is deliberately not
in this design: it would create the long-lived credential that OIDC exists to
avoid, in the direction with fewer controls.

---

## Required GitHub configuration

The workflow depends on repository settings that are not code. **Without them the
pipeline still runs but the gates are decorative.**

### Repository variables

| Variable | Value |
|---|---|
| `AWS_PLAN_ROLE_ARN` | `terraform-ci-plan` role ARN, from the bootstrap output |
| `AWS_APPLY_ROLE_ARN` | `terraform-ci-apply` role ARN, from the bootstrap output |

Variables, not secrets: role ARNs are not sensitive, and putting them in secrets
only makes debugging harder by masking them in logs.

### Environments

| Environment | Required reviewers | Other settings |
|---|---|---|
| `staging` | none — deploys automatically | Deployment branches: `main` only |
| `preprod` | none — deploys automatically after staging verifies | Deployment branches: `main` only. Runs `is_production = true`, so it is the stage that actually proves a release candidate. |
| `prod-approval` | `@platform-engineers` | Prevent self-review: **on** |
| `prod` | `@platform-leads` | Prevent self-review: **on**. Deployment branches: `main` only |

**The two reviewer teams must not overlap.** See the next section.

### Branch protection on `main`

- Require a pull request before merging
- **Require 2 approvals**
- Dismiss stale approvals on new commits
- Require review from Code Owners (uses `.github/CODEOWNERS`)
- Require status checks: `secret scan`, `format, validate, lint`,
  `IaC security scan`, `plan (staging)`, `plan (preprod)`, `plan (prod)`
- Require branches to be up to date before merging
- Do not allow bypassing the above (including for administrators)

### Repository security settings

- **Secret scanning: on**
- **Push protection: on** — blocks recognised provider tokens at `git push`,
  before they ever reach the repository. This is strictly better than catching
  them in CI, because a secret that reaches the remote is already compromised.
  The gitleaks job is the backstop for what push protection does not recognise.
- **Dependabot: on** for GitHub Actions, so pinned action versions get updated
  rather than quietly rotting.

---

## Two-person approval for production

The requirement: production deployment needs at least two people to review and
approve, and only after every other check has passed.

### The constraint nobody tells you about

**GitHub Environments do not support "N of M" approval.** When several reviewers
are listed on an environment, *any one of them* can approve. Listing six people
does not mean six approvals — it means any one of six.

### How two independent approvals are actually enforced

Three separate human gates, using two different mechanisms:

```
  ┌─ merge to main ──────────────────────────────────────┐
  │  Branch protection: 2 approving reviews              │  gate 1 + 2
  │  + CODEOWNERS review for /bootstrap, /.github,       │  (2 people,
  │    /environments/prod, /environments/preprod,        │   author excluded)
  │    /modules/platform                                 │
  └──────────────────────────────────────────────────────┘
                          ↓
  ┌─ all checks must pass ───────────────────────────────┐
  │  secret scan · fmt/validate/lint · terraform test    │  no humans
  │  · Trivy · Checkov · plan(staging/preprod/prod)      │
  │  · deploy staging · verify staging                   │
  └──────────────────────────────────────────────────────┘
                          ↓
  ┌─ pre-production ─────────────────────────────────────┐
  │  is_production = true: Multi-AZ, per-AZ NAT,         │  no humans
  │  read-only filesystem, WAF in Block mode             │
  │  verify: steady state · healthy targets ·            │
  │          Multi-AZ asserted · no alarms firing        │
  └──────────────────────────────────────────────────────┘
                          ↓
  ┌─ environment: prod-approval ─────────────────────────┐
  │  reviewer from @platform-engineers                   │  gate 3
  │  prevent self-review: on                             │
  └──────────────────────────────────────────────────────┘
                          ↓
  ┌─ environment: prod ──────────────────────────────────┐
  │  reviewer from @platform-leads  (DISJOINT team)      │  gate 4
  │  prevent self-review: on                             │
  └──────────────────────────────────────────────────────┘
                          ↓
                    terraform apply
```

Two sequential environment gates with **disjoint** reviewer teams is what turns
"any one reviewer" into two genuinely independent approvals.

**What makes the approval meaningful is the stage before it.** By the time a
human is asked, the release candidate has already been deployed to a
production-shaped environment and verified there — Multi-AZ confirmed by an
explicit assertion, two tasks healthy, no alarms firing, WAF managed rules in
Block rather than Count. Without pre-production the approvers would be signing
off on a build only ever proven in a single-AZ staging environment running a
different filesystem mode and a different WAF posture.

**The failure mode to guard against:** one person who is a member of both
`@platform-engineers` and `@platform-leads` can approve both gates, silently
reducing this back to a single approval. The teams must not overlap, and that
membership needs periodic review — it is not enforceable in the workflow file.

### "Provided all other checks have succeeded"

Enforced by the `needs:` graph plus an explicit result check, not by hope:

```yaml
approve-prod:
  needs: [secrets, static, iac-scan, plan, verify-staging]
  if: |
    !cancelled() &&
    github.ref == 'refs/heads/main' &&
    needs.secrets.result == 'success' &&
    needs.static.result == 'success' &&
    needs.iac-scan.result == 'success' &&
    needs.plan.result == 'success' &&
    needs.verify-staging.result == 'success'
```

Two details that are easy to get wrong:

**The explicit `result ==` checks are load-bearing.** `needs:` alone does not
enforce success once any `if:` override is present, because a *skipped*
dependency is not a failure — the downstream job would run.

**`!cancelled()`, not `always()`.** `always()` also evaluates when someone
cancels the run, which would offer a production approval for a pipeline that was
deliberately stopped. `!cancelled()` is the correct idiom for "run even if an
upstream job failed, but not if the run was abandoned".

**There is no bypass switch.** An earlier version of this workflow had a
`skip_staging` dispatch input to "promote without redeploying staging". It was
removed, for three reasons:

1. It was a self-service bypass of a safety gate. Anyone with write access could
   dispatch the workflow, tick a box, and reach the production approval without
   staging having been deployed or verified — a weaker control than the two
   approvals sitting beside it. A gate one person can switch off is not a gate.
2. GitHub already solves the stated problem, better. "Re-run failed jobs"
   re-runs only what failed, leaves the successful staging deploy untouched, and
   re-requests the environment approvals — which is exactly what a second attempt
   at production should require.
3. The premise was wrong. Redeploying staging is not expensive: if nothing
   changed, `terraform apply` is a no-op. The cost was a couple of minutes of
   plan time, not a deployment.

If a genuine break-glass path is ever needed, the right shape is a separate
workflow requiring a written `reason` input and gated on its own protected
environment with different reviewers — so using the bypass itself needs approval
and leaves a record.

---

## Concurrency: two levels, protecting different things

Terraform state is the shared mutable resource, and with `use_lockfile = true`
**`plan` takes a lock too, not only `apply`**. That drives the design.

| Level | Group | `cancel-in-progress` | Protects against |
|---|---|---|---|
| Workflow | `terraform-${{ github.ref }}` | `false` | duplicate runs of this workflow on the same ref (rapid pushes to main) |
| Job (`plan`, `deploy-*`) | `tfstate-<environment>` | `false` | two jobs touching the same state file at once |

**Keying only on `github.ref` is not enough**, which is the mistake this
originally made. A plan on `refs/pull/7/merge` and an apply on `refs/heads/main`
are different refs, so they land in different groups and run concurrently —
against the same state file. One then fails on `-lock-timeout=5m` after stalling
for five minutes. Two open pull requests plus a merge is enough to hit it.

Concurrency groups are **repository-scoped**, so the job-level `tfstate-prod`
group is shared across `terraform.yml` *and* the scheduled `drift.yml`. That is
deliberate: a drift plan must not collide with a deploy that happens to be
running.

**`cancel-in-progress: false` everywhere, and it must stay false.** Cancelling a
`terraform apply` mid-flight leaves a held state lock and a half-applied change.
Cancelling a `plan` is less destructive but can still leave a stale lock file,
which blocks every subsequent plan and apply for that environment until someone
runs `terraform force-unlock`.

The cost is real and accepted: pushing three commits to a pull request queues
three full runs sequentially when only the last matters. `cancel-in-progress: true`
scoped to `pull_request` events would reclaim those CI minutes, and the trade is
a small chance of a stale lock against a modest saving. Given that a stuck lock
blocks *everyone* for that environment, the safe default wins here.

---

## Is this CI/CD, or just CI?

Both, and the split is deliberate.

| | Trigger | Gate |
|---|---|---|
| **CI** | every pull request | secret scan → static → IaC scan → plan all three environments |
| **CD — staging** | merge to `main` | none. Deploys automatically, then verifies |
| **CD — production** | same run, after staging verifies | two disjoint human approvals |

**Staging deploys with no approval on purpose.** A staging deployment that needs
sign-off is a staging deployment that stops happening, and a stale staging
environment is not a pre-production gate — it is a second thing to maintain that
tells you nothing.

**Production is continuous *delivery*, not continuous *deployment*.** Every merge
produces a release candidate that is deployed to staging, verified, and then held
at an approval gate. For infrastructure carrying merchant traffic, a human
deciding "yes, now" is the right trade — the cost of an unattended bad apply is
much higher than the cost of waiting for an approval.

### Verification, not just application

`terraform apply` succeeding means the resources exist, not that the platform
works. Both environments are verified after deploy:

- ECS service reaches steady state (`aws ecs wait services-stable`)
- Running task count meets the minimum
- Zero unhealthy load balancer targets
- No CloudWatch alarms in `ALARM` state (staging only — a pre-existing production
  alarm should not block a fix being deployed)

Production is not offered for approval until staging has passed all of these. The
approval is a decision about a known-good build rather than a hopeful one.

---

## Security scanning layers

Five layers, each catching a different class of problem.

| Layer | Tool | Blocking | Catches |
|---|---|---|---|
| Push time | GitHub push protection | yes, at `git push` | recognised provider tokens, before they reach the remote |
| Secrets | gitleaks, **full history** | **yes** | credentials in any commit, plus the uncommitted working tree |
| Terraform correctness | `fmt`, `validate`, `tflint` | **yes** | syntax, unused declarations, undocumented variables, provider misuse |
| IaC misconfiguration | Trivy **and** Checkov | **yes** on HIGH/CRITICAL | public exposure, missing encryption, IAM shape |
| Rendered plan | Checkov against `plan.json` | **yes** | what will *actually* exist after variables and conditionals resolve |

### Why two IaC scanners

Their rule sets overlap but are not identical, and the disagreements are usually
the interesting findings. Checkov's graph checks (`CKV2_*`) reason about
relationships between resources — "is this WAF attached", "is this security group
used" — which single-resource rules miss. Trivy is faster and has a different
policy library. Running both costs a minute of CI time.

### Why scan the plan as well as the source

Static analysis reads the configuration. The plan knows what will exist after
variables, `optional()` defaults, ternaries and `for_each` have been resolved.
A module whose `encrypted` argument is `var.encrypted` looks unencrypted to a
config scanner and correct in the plan — and the reverse is also possible, which
is the case worth catching.

### Blocking, with a documented escape hatch

Blocking on HIGH/CRITICAL is a real choice with a real cost: a false positive
stops the pipeline. The alternative — non-blocking scans whose findings pile up
in a tab nobody opens — is not a control at all.

False positives are handled by an explicit suppression in `.trivyignore.yaml` or
`.checkov.yml`, each with a written reason, and in Trivy's case an **expiry date**.
The expiry is the important part: a suppression without one becomes permanent, and
the reason it was added stops being true long before anyone notices. Both files
are owned by `@platform-leads` in CODEOWNERS, so adding a skip is reviewed as a
security decision rather than as a config tweak.

### What running the scanners actually found

Not hypothetical — these were run against this repository:

| | Result |
|---|---|
| gitleaks (full history + working tree) | clean |
| Trivy HIGH/CRITICAL | 2 distinct findings, both accepted with documented reasons |
| Checkov | 463 passed, 35 failed across 20 checks |

Of the 20 Checkov findings, **one was a genuine defect and was fixed**: the CI
apply role could call `iam:PassRole`, `iam:UpdateAssumeRolePolicy` and
`iam:PutRolePermissionsBoundary` on `"*"`. Each of those is on its own sufficient
to escalate to administrator — pass an existing admin role to a service you
control, or rewrite a privileged role's trust policy to trust you. They are now
scoped to a name pattern (`workload_iam_name_patterns`), and
`PutRolePermissionsBoundary` moved under the `iam:PermissionsBoundary` condition
so the apply role can only ever set the workload boundary.

One finding — `CKV2_AWS_57`, no automatic rotation on the application database
secret — independently confirmed a gap already recorded in
[discussion-questions.md](discussion-questions.md#3-how-would-you-rotate-database-credentials).
It is suppressed with an expiry pointing at
[improvements.md](improvements.md) rather than quietly skipped.

The remaining 18 are documented in `.checkov.yml`, each with its reason.

---

## Preventing and detecting out-of-band changes

Drift has two halves, and both are needed.

### Preventive: nobody but Terraform may mutate

`bootstrap/guardrails.tf` builds a policy denying every mutating API call across
the services this platform uses, with an `aws:PrincipalArn` exemption for the
Terraform apply role and any named break-glass role.

**Reads are untouched.** The console stays fully usable for investigation, which
is what people actually need it for during an incident. So do the operational
actions that would otherwise push people to request admin: `ecs:ExecuteCommand`,
`secretsmanager:GetSecretValue`, `rds:CreateDBSnapshot`, Logs Insights queries.

The same document is rendered two ways, because *where* it is enforced determines
how strong it is:

| Form | Binds | Weakness |
|---|---|---|
| **SCP** (correct; needs Organizations) | every principal in the account, including root | none from inside the account — it cannot be detached there |
| **IAM policy** (available today, single account) | only the roles it is attached to | an administrator can detach it |

`terraform output -raw console_mutation_scp_json > scp.json` produces the SCP form.
Attaching it to the workload OU is the single highest-value change once
Organizations is in place.

The action list is **pattern-based** (`ec2:Create*`, `rds:Modify*`, …) rather than
an exhaustive enumeration, so an API AWS adds next month is caught without anyone
editing this file.

### Detective: a scheduled plan

Prevention is never complete. The guardrail is opt-in per role until it is an SCP,
break-glass access exists by design, and **AWS itself changes things** — storage
autoscaling grows a volume, a minor engine version is patched in the maintenance
window.

`.github/workflows/drift.yml` runs `terraform plan -detailed-exitcode` against
all three environments every weekday at 07:00 UTC, using the **read-only plan role** —
a scheduled unattended job should not hold credentials that can change anything.

On drift it opens a GitHub issue with the plan output, and updates that same issue
on subsequent runs rather than opening a new one every weekday. When the plan goes
clean again it closes the issue.

**It never auto-applies.** Automatically reverting an out-of-band change is how
you undo an emergency fix someone made at 3am for a good reason. The issue body
says so, and gives the triage order: check CloudTrail for who and why, then decide
whether to codify the change or let the next apply revert it.

### Still missing

A CloudTrail/EventBridge rule alerting in real time on any mutating call whose
`userIdentity` is not the Terraform role. That is the fast detective control — the
scheduled plan has up to a 24-hour blind spot. It belongs in the organisation-level
security baseline alongside CloudTrail itself, which this repository does not own.
Listed in [improvements.md](improvements.md).