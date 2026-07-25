# ---------------------------------------------------------------------------
# Credentials
#
# Two secrets, because the master user and the application are different
# principals with different risk profiles.
#
# 1. Master credentials -- created and owned by RDS via
#    manage_master_user_password. AWS generates the password, stores it in
#    Secrets Manager under our CMK, and rotates it on its own schedule.
#    Terraform never sees the value, so it cannot appear in state, in plan
#    output, or in a CI log. Used for migrations and administration only.
#
# 2. Application credentials -- a separate least-privilege role, so a leaked
#    application secret does not hand over DDL and superuser-adjacent rights.
#    Terraform creates the secret and generates the initial password; the SQL
#    role itself is created by a migration run with the master credentials (the
#    exact statements are in README.md).
#
# The honest trade-off on (2): the generated password does land in Terraform
# state. State is encrypted with a CMK in a versioned, TLS-only bucket that only
# the CI roles can read, and the plan role is explicitly denied
# secretsmanager:GetSecretValue. It is still a copy of a live credential in a
# second place, which is why rotation is wired to overwrite it out of band --
# after the first rotation, the value in state is stale. The end state that
# removes the trade-off entirely is IAM database authentication; see
# docs/improvements.md.
# ---------------------------------------------------------------------------

resource "random_password" "application" {
  length = 40

  # Excludes characters that break libpq connection strings, shell quoting, or
  # URL-encoded DSNs. A password that has to be escaped correctly in four places
  # will eventually be escaped incorrectly in one of them.
  override_special = "!#$%^&*()-_=+[]{}<>:?"
  special          = true
  min_upper        = 2
  min_lower        = 2
  min_numeric      = 2
  min_special      = 2
}

resource "aws_secretsmanager_secret" "application" {
  name        = "${var.name_prefix}/database/application"
  description = "Least-privilege application credentials for ${var.name_prefix} PostgreSQL"
  kms_key_id  = var.kms_key_arn

  # Long enough to recover from a rotation that broke the application, short
  # enough that a deliberately deleted secret does not linger.
  recovery_window_in_days = 14

  tags = merge(local.tags, { Name = "${var.name_prefix}-db-application-secret" })
}

resource "aws_secretsmanager_secret_version" "application" {
  secret_id = aws_secretsmanager_secret.application.id

  # The same JSON shape AWS uses for RDS-managed secrets, so a rotation Lambda
  # written against one works against the other.
  secret_string = jsonencode({
    engine   = "postgres"
    host     = aws_db_instance.this.address
    port     = aws_db_instance.this.port
    dbname   = var.database_name
    username = var.application_username
    password = random_password.application.result
  })

  lifecycle {
    # Once rotation is in place, the live password is whatever rotation last
    # wrote. Without this, every apply would overwrite it with the value
    # Terraform generated and lock the application out of its own database.
    ignore_changes = [secret_string]
  }
}