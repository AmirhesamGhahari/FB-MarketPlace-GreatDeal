# Plan: cheaper CodeBuild / CodePipeline (3 changes)

Status: BUILT AS CODE 2026-12-08, NOT applied, NOT pushed. Owner runs `terraform apply` (infra/terraform) and pushes.
Tested: web change checked with a stub server (URLs unchanged without API_CACHE_BUST, `v=` added with it, `&` when a query
exists), `astro check` 0 errors, both .tf files parse and both buildspecs are valid YAML. NOT tested: `terraform validate/plan`
(terraform is not installed in the assistant shell: run `terraform plan` first and read it) and a real pipeline run.
Extra, not in the first plan: a lifecycle rule on the artifact bucket (modules/codepipeline/main.tf: old versions after 3 days,
objects after 30 days), because the S3 npm cache is rewritten every build into a versioned bucket and would pile up.
Original plan text follows.

(Original status line:) PLAN ONLY, nothing built. The 8-hour data schedule stays (web build runs after every data run = 3 a day).
Independent of `plan_three_cities.md` (touches different files; only the final "push + terraform apply" is shared, so
apply both together or separately, order does not matter).

Expected saving is small (about $2-3 a month in total): the big lever (how often the site is built) was kept as is.

## Change 1 - skip the CloudFront wait in the web build

Today (`infra/terraform/modules/deploy/buildspec_web.yml`): create an invalidation of `/api/*`, then
`aws cloudfront wait invalidation-completed` (billed idle time, usually 1-3 min), only so the site build does not read
cached API answers.

Why the query-string trick works: the `/api/*` cache policy has `query_string_behavior = "all"`
(`modules/cdn/main.tf`), so `/api/v1/x?v=123` and `/api/v1/x?v=456` are two different cache entries. A fresh `v` per
build means CloudFront always asks the API Lambda, with nothing to clear or wait for. The API load is the same as today
(after an invalidation the cache is empty too).

Steps:
1. `web/src/lib/api.ts`, function `get()`: when `API_CACHE_BUST` is set (build time only, `typeof window === "undefined"`),
   add `v=<that value>` to the URL. Use `new URL(...)` + `searchParams.set` because some paths already have `?market=`.
   One value per build process (read once at module load) so identical calls inside one build can still share an entry.
   Opt-in through the env var: local `npm run dev/build` behaves exactly as before.
2. `buildspec_web.yml`: delete the `create-invalidation` + `wait` lines, add `export API_CACHE_BUST=$CODEBUILD_BUILD_ID`
   (or put it in the `environment_variable` block of the CodeBuild project).
3. Keep: the final `/*` invalidation in `infra/deploy_web.sh` (pages must refresh; it is not waited on) and the `/api/*`
   invalidation in `buildspec_api.yml` (needed when the API code changes).
4. Optional tidy: `cloudfront:GetInvalidation` is no longer needed in the `web_build` IAM policy.
5. Check before relying on it: confirm the API ignores unknown query params (FastAPI does by default, but verify with
   `curl "<api>/v1/markets?v=1"` returning 200). Verify after deploy: run the web pipeline, in CloudWatch logs the build
   has no "invalidation" wait phase, and `data_as_of` in the built pages is current.
Risk: low. Rollback = put the two buildspec lines back.

## Change 2 - cache npm downloads between web builds

`npm ci` always deletes `node_modules` and reinstalls, so caching `node_modules` itself does nothing. What can be cached
is npm's download cache `~/.npm`, which skips the downloads (saves roughly 10-30 s, not minutes; honest: small).

Steps:
1. `infra/terraform/modules/deploy/main.tf`, `aws_codebuild_project.web`: add
   `cache { type = "S3"  location = "<artifact bucket>/cache/web" }`. Reuse the existing pipeline artifact bucket:
   the web build role already has Get/Put on it, so no new IAM and no new bucket.
2. `buildspec_web.yml`: add `cache: paths: ['/root/.npm/**/*']` and make the install command `npm ci --prefer-offline`.
3. Do the same for the API project only if it installs packages with pip (it does not cache today; skip unless slow).
4. Verify: second build's install phase is shorter in the build log's phase timings.
Do not use `LOCAL_*` cache: builds are 8 h apart, the build host is rarely reused, so it would almost never hit.
Risk: low (a bad cache is ignored/rebuilt; delete `cache/web/` in the bucket to reset).

## Change 3 - do not rebuild the Docker image for web-only / api-only pushes

Finding: the current skip rule (`modules/codepipeline/buildspec.yml`, `git diff HEAD~1 HEAD`) is very likely NOT working.
The source action uses the default zip output of the CodeStar connection, which has no `.git` folder, so `git diff`
fails, the `|| echo ALL` fallback fires, and the image is built on every push (even infra-only). Even with git history it
would only look at the LAST commit of a multi-commit push.

Better fix: path filters on the pipeline itself (same method the API and web pipelines already use).
Steps:
1. `modules/codepipeline/main.tf`: set `pipeline_type = "V2"`, `execution_mode = "QUEUED"` and add a `trigger` with
   `file_paths.includes` = exactly what the Dockerfile copies:
   `src/**`, `configs/**`, `alembic/**`, `transform/**`, `alembic.ini`, `pyproject.toml`, `Dockerfile`
   (add `.dockerignore` if it exists). Branch `main` as today.
2. `buildspec.yml`: delete the whole `git diff` block (now dead and misleading).
3. Billing note: V1 is a flat $1/month (first pipeline free); V2 is about $0.002 per action-minute, charged only when it
   runs, so with fewer runs it is about the same or cheaper. Switching V1 to V2 is allowed in place (the reverse is not).
4. Verify: push a change under `web/` only, the data pipeline must NOT start; push a change under `src/` or `configs/`, it
   must. A manual "Release change" always works.
Note: the three-cities work changes `configs/`, `src/`, `alembic/`, `transform/`, so it will (correctly) start the image build.
Risk: low-medium: if a path the image needs is missing from the filter, a push would not rebuild. Keep the list in sync
with the Dockerfile `COPY` lines (add a comment in both places).

## Order and rollout
1 -> 2 -> 3, one commit each (all are `infra/` + `web/src/lib/api.ts`; the web change starts the web pipeline once, fine).
`terraform apply` is needed for 2 and 3 (CodeBuild cache block, pipeline type/trigger); change 1 is code + buildspec,
and the buildspec is read from Terraform, so it also needs the apply.
After rollout: compare the CodeBuild build duration and the daily cost line after about a week.

## Further levers (not in this plan, decide later)
- Web build on the SMALL machine (half the per-minute price) after measuring peak memory of `astro build`.
- Skip the web build when the data run changed nothing.
- Fewer web builds a day (the 8 h schedule gives 3; once a day would give 1).
