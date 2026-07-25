# Bootstrap

One-time, run-once-per-account stack. It creates the things the environment
stacks assume already exist:

| Resource | Why it is here and not in an environment |
|---|---|
| S3 state bucket + KMS key | Chicken-and-egg: an environment's backend cannot store state in a bucket that environment has not created yet. |
| GitHub Actions OIDC provider | Only one may exist per AWS account, so it cannot be owned by a per-environment stack. |
| CI plan / apply roles | Shared across environments; they are the identity that applies the environment stacks. |
| Workload permissions boundary | Must exist before any workload role can be created with it attached. |

## Applying it

Bootstrap starts on **local state**, then moves its own state into the bucket it
just created.

```bash
cd bootstrap
cp terraform.tfvars.example terraform.tfvars   # fill in account ID, bucket name, repo

terraform init
terraform plan -out=tfplan
terraform apply tfplan
```

Then adopt the remote backend. Create `backend.tf` from the
`backend_config_snippet` output, using `key = "env/bootstrap/terraform.tfstate"`:

```bash
terraform output -raw backend_config_snippet   # shows the block to paste
terraform init -migrate-state
```

Keep `terraform.tfstate.backup` from the local run somewhere safe until the
migration is confirmed with `terraform plan` reporting no changes.

## Handing values to the environments

```bash
terraform output state_bucket_name
terraform output state_kms_key_arn
terraform output workload_permissions_boundary_arn
terraform output ci_plan_role_arn
terraform output ci_apply_role_arn
```

- The first two go into `environments/<env>/backend.tf`.
- The boundary ARN goes into `environments/<env>/terraform.tfvars` as
  `iam_permissions_boundary_arn`.
- The role ARNs go into the GitHub repository as the `AWS_PLAN_ROLE_ARN` and
  `AWS_APPLY_ROLE_ARN` variables used by `.github/workflows/terraform.yml`.

## Notes and known limits

- **`prevent_destroy` is set on the state bucket.** Removing it is a deliberate
  two-step edit, which is the intent — losing state is materially worse than
  losing the infrastructure it describes, because the infrastructure can be
  re-imported and state cannot be reconstructed.
- **Single-account layout.** This stack assumes one account for simplicity. The
  target design is a shared *management* account holding the state bucket and CI
  roles, with per-environment workload accounts that the apply role assumes
  into. See the environment separation section of the root README.
- **Auditing state access** is not configured here. In a real account, a
  CloudTrail S3 data-event selector on this bucket is the control you want, and
  it belongs in the org-level security baseline rather than in this stack.
- **The `plan` role carries `ReadOnlyAccess`**, which is broader than ideal. A
  plan genuinely needs to describe every resource type in the stack, so the
  mitigation is an explicit `Deny` on the data plane (secret values, object
  contents, table items, `kms:Decrypt` outside the state key) rather than a
  narrower allow list that would break on the next resource type added.