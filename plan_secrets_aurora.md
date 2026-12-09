# Plan: Secrets Manager -> SSM Parameter Store, and a private Aurora

Status: BUILT AS CODE 2026-12-08 (Part A and Part B), NOT applied, NOT pushed. Owner runs `terraform plan`/`apply` and pushes.
Tested: all changed .tf files parse. NOT tested: terraform validate/plan, a real
SSM injection in ECS, the Query Editor against the private DB. Owner decided to skip the Cost Explorer gate for Part B.
Built: modules/secrets (SSM), ecs policy `ssm:GetParameters`, aurora `publicly_accessible=false` + `apply_immediately`, laptop
rule removed from networking, README section rewritten (Query Editor). (Original plan text follows.)
UPDATE: the in-VPC runner (`run_in_vpc.sh`, `run-facebook dbt`) was built and then REMOVED at the owner's request: dbt runs only
in the scheduled transform step, and one-off table rebuilds are done by hand in the console Query Editor (drop the table, the next
scheduled run recreates it). Related: `plan_ci_cost.md`, `plan_three_cities.md` (read the ORDER section).

## Part A - the 3 secrets: use SSM Parameter Store (not one merged secret)

Today (`modules/secrets/main.tf`): 3 Secrets Manager secrets (`database-url`, `gemini-api-key`, `apify-api-token`) = $0.40 each
a month. Only one thing reads them: the ECS agent, when a task starts (`modules/ecs/main.tf` task definition `secrets = [...]`
-> container environment variables). The API Lambda does NOT use them (its DB login is an environment variable). The RDS Data
API is switched on but nothing uses it (and it would need a differently shaped secret anyway), so nothing else depends on them.

Options compared (functionality is identical for the code: the container still sees the same 3 environment variables):
| Option | Monthly cost | Notes |
|---|---|---|
| Keep 3 secrets | $1.20 | today |
| 1 merged JSON secret | $0.40 | ECS can pick a key (`<arn>:KEY::`); saves $0.80 |
| SSM SecureString (standard tier) | $0.00 | free; ECS reads it the same way; saves $1.20 |
Recommendation: SSM. Lost: Secrets Manager rotation (not used by this project).

Steps:
1. `modules/secrets/main.tf`: replace the 3 `aws_secretsmanager_secret(+_version)` with 3 `aws_ssm_parameter`
   (`type = "SecureString"`, same names under `/${app_name}/...`, same values, default AWS-managed key `alias/aws/ssm`).
2. `modules/secrets/outputs.tf`: output the parameter ARNs under the same output names (so `main.tf` wiring does not change).
3. `modules/ecs/main.tf`: execution-role policy `secretsmanager:GetSecretValue` -> `ssm:GetParameters`; task-definition
   `valueFrom` stays "the ARN" (works for SSM parameter ARNs). No KMS permission is needed for the AWS-managed key.
4. Apply when NO data run is in progress (the Secrets Manager secrets are deleted immediately, `recovery_window_in_days = 0`,
   so a task starting mid-apply could fail). Pick a moment just after a run finished; schedule is every 8 h.
5. Verify: next scheduled run (or one manual Step Functions run) starts its tasks and scrapes; check the ECS task log has no
   "ResourceInitializationError". Rollback = revert the commit and apply (values come from tfvars, nothing is lost).
Note: the values still sit in the Terraform state, exactly as today.

## Part B - make Aurora private

Change: `modules/aurora/main.tf` `publicly_accessible = false` (in place, no replacement) and remove the "my laptop" ingress
rule in `modules/networking/main.tf`. Aurora's subnet group stays as is (changing it may force a new cluster).

What keeps working: the ECS tasks and the API Lambda already connect from INSIDE the VPC (the cluster hostname resolves to the
private address there), and their security-group rules stay. Savings: the public IPv4 address of Aurora, at most $0.12 a day
($3.60 a month), and ONLY if it is billed today (an auto-paused Aurora may not be billed; check Cost Explorer first, see gate).

What BREAKS (this is the real cost of the change): everything you run from your laptop against the database:
`psql "$DATABASE_URL" -f ...`, `dbt seed/run/test` by hand, manual Alembic, DataGrip/DBeaver. The deploy checklist of the city
work uses exactly these (Step 1 `dbt seed`/`dbt run`, `step1_market_report.sql`, the Step 3 dbt commands).

Replacement tooling to build FIRST (so there is never a moment without access):
1. `infra/run_in_vpc.sh "<command>"`: starts a one-off Fargate task from the existing task definition with a command override
   (same subnet, security group and public IP as the pipeline tasks), waits, and prints its CloudWatch log. For dbt we also need
   a small CLI command, e.g. `run-facebook dbt -- seed --select markets --full-refresh`, that sets the `DBT_DB_*` variables from
   `DATABASE_URL` (the existing `transform` command does that but takes no arguments), and `run-facebook sql <file>` for
   report queries (the `analytical_sql_queries/` folder is not in the image today; copy it in, which also adds it to the
   image path filter in `plan_ci_cost.md`, change 3).
2. For interactive SQL: AWS CloudShell in "VPC environment" mode (free; attach it to a subnet of this VPC and a security group
   that Aurora allows), install the psql client there. Verify this works in ca-central-1 before relying on it.
3. Not recommended: a bastion EC2 (needs its own public address or paid endpoints, which cancels the saving).

Gate before doing Part B at all:
1. Cost Explorer: does `PublicIPv4:InUseAddress` for the VPC line show roughly 24 h a day more than the task hours? If the
   saving is $0, skip Part B (it only costs convenience).
2. The tooling in B1 must exist and be tested first.

## ORDER (important)
1. Finish the city work deploy (its DB commands need laptop access) BEFORE Part B, or build B1 first and use it for them.
2. Part A can be done any time (independent), best right after a finished data run.
3. Part B last: build tooling -> test it against the still-public DB -> then flip `publicly_accessible` and remove the laptop rule
   -> check the next scheduled run and the website API (`/health` and one data call such as `/v1/markets`).
4. Update stale docs when done: `infra/terraform/README.md` (section "Connect to Aurora for debugging" already claims private
   and mentions Query Editor, which would need its own new billed secret) and `api_front_end.md` Section 13 (says the API uses
   the Data API; the Terraform shows it uses a direct connection with a reader login).
