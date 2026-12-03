# GrowIt infrastructure (production)

Terraform for everything in AWS except secrets. State lives in S3 (`infra/bootstrap`
created the bucket). Region `eu-central-1`, AWS CLI profile `growit`.
The full plan, with the reasoning behind each choice, is in `docs/deploy-plan.md` (Polish).

| Piece | Where | Monthly cost |
|---|---|---|
| Database | Neon Free, Postgres 18, `neondb`, scale-to-zero | $0 (100 CU-h, 0.5 GB) |
| API | Lambda `growit-api` (dotnet10, arm64, 1 GB, 30 s, reserved concurrency 5) + Function URL | $0 (free tier: 1M requests, 400k GB-s) |
| API logs | CloudWatch `/aws/lambda/growit-api`, 14 days | $0 (up to 5 GB) |
| Auth | Cognito `growit-prod`, Lite tier, e-mail only | $0 (up to 10k MAU) |
| DB secret | SSM `/growit/prod/ConnectionStrings/DefaultConnection`, SecureString, Standard | $0 |
| Terraform state | S3 `growit-tfstate-d6e02fc1` | ~$0 |
| Guardrails | SNS, 3 Python Lambdas, 6 alarms, 2 schedules, budget, see [Guardrails](#guardrails) | ~$0 |

Secrets never go through Terraform (its state would store them). They live in the macOS
Keychain (account `growit`) and reach AWS through the scripts below.

Non-secret settings without a default (the alert e-mail) live in `infra/terraform.tfvars`,
ignored by git: copy `terraform.tfvars.example` on a fresh clone.

## Scripts

| Script | What it does |
|---|---|
| `scripts/deploy-api.sh` | builds `artifacts/growit-api.zip` and runs `terraform apply`; `--ref <tag>` builds older code (rollback) |
| `scripts/release.sh` | the full release, see below |
| `scripts/backup-db.sh` | `pg_dump` of production into `~/growit-backups/` (needs `brew install postgresql@18`) |
| `infra/scripts/put-db-secret.sh` | copies the app connection string from Keychain into SSM |
| `infra/scripts/create-test-user.sh` | creates a Cognito account or sets its password (own terminal) |
| `infra/scripts/smoke-api.sh` | signs in as a real user and calls an endpoint that needs the DB |
| `infra/scripts/reopen-api.sh` | switches the API back on after the kill switch (`--yes` skips the question) |
| `infra/scripts/signup-open.sh` | opens self sign-up; refuses unless both sign-up alarms are OK |
| `infra/scripts/signup-close.sh` | closes self sign-up by hand |

**Any `terraform apply` deploys `artifacts/growit-api.zip`** (`lambda.tf` hashes it), also
one made for an unrelated change. `deploy-api.sh` keeps that file equal to the deployed
code: if its apply is declined or fails, it puts the previous zip back. Still, in every
plan, a `~ source_code_hash` you did not intend means "this would change the API code".
On a fresh clone (no zip yet) run `scripts/deploy-api.sh` before a plain plan/apply.

## Guardrails

The repo is public and self sign-up can be open, so anyone can hit the API or create accounts.
The guardrails make sure that neither a bill nor an outage arrives without an e-mail first.
Every automatic action only **switches something off and mails**; switching back on is
always a deliberate step with a script. All mail goes to `var.alert_email` through the SNS
topic `growit-alerts` (`alerts.tf`).

| Risk | Guardrail | Threshold (variable) | Reacts in | Action |
|---|---|---|---|---|
| Flood of API requests | alarms `growit-api-invocations-5m` / `-1h` + `growit-kill-switch` | 3000 / 5 min, 8000 / hour (`api_kill_threshold_*`) | ~5 min | API reserved concurrency 0: every request gets an unbilled 429 |
| API at its concurrency cap | alarm `growit-api-throttles` | any 429 in 5 min | ~5 min | mail only |
| Sign-up spam (Cognito MAU cost, ~$860/h unprotected) | alarms `growit-signup-attempts-1m` / `-1h` + `growit-signup-breaker` | 10 / min, 30 / hour (`signup_breaker_threshold_*`) | ~3 min | sign-up closed (admin-only); existing users unaffected |
| Slow account creation, or a sign-up alarm watching the wrong metric | `growit-watchdog`, every 10 min | 150 accounts (`signup_user_cap`) | ≤10 min | breaker closes sign-up (only while it is open) |
| Neon Free running out of 100 CU-h (database off until the 1st) | `growit-watchdog`, daily 07:00 Warsaw | forecast > 90 CU-h (`neon_warn_cu_hours`) | daily | mail (a report is mailed every day) |
| Anything else that costs money | budget `growit-monthly` | 4 USD actual (`budget_limit_usd`) | 8-12 h | API off + sign-up closed + mail; mails also at 80% and forecast 100% |
| Leaked keys / runaway spend outside the API | budget `growit-kill-switch-5usd` (made by hand, not Terraform) | 5 USD actual | 8-12 h | Deny-all policy on the `growit-dev` IAM user; only ROOT can undo |
| The watchdog itself broken | alarm `growit-watchdog-errors` | any error in an hour | ~1 h | mail; also: the daily report stops arriving |

`growit-1usd` (also by hand) mails at 0.80 USD as the earliest warning.

### Got an alert e-mail: what now

| E-mail subject starts with | Meaning | Do |
|---|---|---|
| `GrowIt: API switched OFF` | kill switch fired (alarm or budget) | 1. `aws logs tail /aws/lambda/growit-api --since 1h --profile growit`: who and what. 2. When it was not an attack or it stopped: `infra/scripts/reopen-api.sh`. It also re-arms the alarms. |
| `ALARM: "growit-api-throttles"` | API refused requests at its cap, or it is switched off and requests still arrive | Nothing if the API is off on purpose. Otherwise check traffic; repeated throttles under normal use = raise `api_reserved_concurrency` (and the reserved value with `put-function-concurrency`). |
| `GrowIt: sign-up CLOSED` | breaker closed sign-up (alarm, budget or watchdog) | Check Cognito users (console or `aws cognito-idp list-users`); delete fake ones. Reopen with `infra/scripts/signup-open.sh` once both alarms are OK. If the watchdog closed it, raise `signup_user_cap` first, or it closes again within 10 minutes. |
| `GrowIt: WARNING sign-up ...pool settings changed` | the breaker changed more than the sign-up flag | `terraform plan` in `infra/` shows what; `terraform apply` puts Terraform-managed settings back. Then fix the allow-list in `lambdas/signup_breaker/handler.py`. |
| `GrowIt: WARNING daily report` | Neon CU-hours may run out this month | Neon console › Usage; look for a client polling the API every few minutes. Upgrading to Neon Launch would make that traffic billable, find the cause first. |
| `AWS Budgets: growit-monthly ...` | real spend reached 80% / 100% of 4 USD | Billing console › Cost Explorer by service. At 100% the API and sign-up are already off. The 100% alert fires once a month: after reopening, only the alarms protect you until the 1st. |
| `AWS Budgets: growit-kill-switch-5usd ...` at 100% | `growit-dev` is locked (Deny-all) | Sign in as ROOT: IAM › Users › growit-dev › remove `growit-kill-switch-deny-all`; reset the budget action, or it fires again. Then find the cost. |
| `ALARM: "growit-watchdog-errors"` | the watchdog fails | `aws logs tail /aws/lambda/growit-watchdog --since 2h --profile growit` |
| `OK: ...` | an alarm went back to normal | Nothing. |

Do not click "unsubscribe" in these e-mails: SNS removes the subscription without asking
again. If it happens, `terraform apply` creates it again (confirm the new link).

### Testing the guardrails

Safe to repeat; each switches something off, so reopen afterwards.

```sh
cd infra   # terraform output needs it
export AWS_PROFILE=growit AWS_REGION=eu-central-1
# Kill switch: API -> 429 within seconds, mail; then infra/scripts/reopen-api.sh
aws cloudwatch set-alarm-state --alarm-name growit-api-invocations-5m --state-value ALARM --state-reason test
# Budget path (without waiting for real spend): API off AND sign-up closed
aws sns publish --topic-arn "$(terraform output -raw budget_topic_arn)" --subject "test" --message "test"
# Breaker (open sign-up first): sign-up closed, mail
aws cloudwatch set-alarm-state --alarm-name growit-signup-attempts-1m --state-value ALARM --state-reason test
# Watchdog with the cap at 0 for one run (closes sign-up only if it is open)
aws lambda invoke --function-name growit-watchdog --cli-binary-format raw-in-base64-out \
  --payload '{"task":"users","cap_override":0}' /dev/stdout
# Daily report now instead of 07:00
aws lambda invoke --function-name growit-watchdog --cli-binary-format raw-in-base64-out \
  --payload '{"task":"daily"}' /dev/stdout
```

Tested 2026-12-02: all of the above, plus a load test of 60 req/s for 30 s on `/health`
(1714 × 200, 86 × 429 only during the first 2 s of cold starts, throttles alarm only,
kill switch not triggered).

### Watchdog history

Every watchdog run logs one JSON line (kept 90 days): account count, and for the daily
task the Neon estimate.

```sh
aws logs filter-log-events --log-group-name /aws/lambda/growit-watchdog \
  --filter-pattern '"report"' --profile growit --region eu-central-1 \
  --query 'events[].message' --output text
```

The Neon number is an estimate from API traffic (each 5-minute window with requests =
5 minutes of a 0.25 CU compute). Compare it with Neon › Usage during the first month.

### Thresholds

All thresholds are variables in `variables.tf`, first guesses for ~20 users. Review them
after the first weeks of real traffic, change, `terraform apply`.

## Release and rollback

### Release

```sh
docker compose up -d db      # the tests need the local Postgres
scripts/release.sh
```

In order, stopping at the first failure:

1. Checks: on `master`, clean tree, same commit as `growit/master` (the tag must point at
   code that is on GitHub), local Postgres running.
2. `dotnet test`.
3. `scripts/backup-db.sh`: Neon Free keeps only 6 hours of history, older mistakes can
   only be undone from these dumps.
4. Pending EF migrations, applied through the DIRECT host as the owner role (the app role
   `growit_app` cannot change the schema). Asks for confirmation first.
5. `scripts/deploy-api.sh`: Terraform shows the plan and asks `yes`.
6. Tag `release-YYYYMMDD-N`, pushed to GitHub, then a `/health` check.

**Migrations must be additive (expand/contract).** Add nullable columns or columns with
defaults, new tables, new indexes. Renaming or dropping something takes two releases:
first stop using it in code, release; only then drop it in a later release. Otherwise
rolling the code back breaks on a schema it does not know.

Back up by hand once a week as well: `scripts/backup-db.sh`.

### Rolling back the code

```sh
git tag --list 'release-*'                          # pick the previous good one
scripts/deploy-api.sh --ref release-20261121-1
```

`--ref` builds the API code of that tag in a temporary git worktree, while Terraform
applies the current `infra/` files. Do not `git checkout` the old tag and deploy from
there: that would also roll back the infrastructure and remove everything added since.

The database stays as it is, which is why migrations must be additive. To go forward
again, run `scripts/deploy-api.sh` on `master`.

### Rolling back the data

- **Mistake from the last 6 hours:** Neon console → project `growit` → Restore (to a
  point in time), or create a branch from that point first and inspect it.
- **Older:** restore a dump from `~/growit-backups/`. Restore into a new Neon branch or a
  local database first and check it; only then replace production data. Use
  `/opt/homebrew/opt/postgresql@18/bin/pg_restore` (it must not be older than the server).

### Rotating the database password

1. Neon console: reset the password of `growit_app`, put the new connection string in
   Keychain item `growit-neon-app-pooled` (via `pbpaste`, never typed: the Keychain
   prompt truncates at 128 characters).
2. `infra/scripts/put-db-secret.sh`
3. Bump `config_revision` in `infra/variables.tf`, then `scripts/deploy-api.sh`. Changing
   an environment variable makes Lambda start fresh environments, which read SSM again.

For the owner role (`neondb_owner`) only update Keychain item `growit-neon-owner-direct`:
it is used from this laptop only (migrations, backups).

## Logs

```sh
aws logs tail /aws/lambda/growit-api --follow --profile growit --region eu-central-1
```

Text format. The API writes only Warning and above (`appsettings.Production.json`); every
500 is logged at Error by `ApiExceptionHandler`. Lambda adds `START`/`END`/`REPORT` per
request; `REPORT` with `Init Duration` marks a cold start.
