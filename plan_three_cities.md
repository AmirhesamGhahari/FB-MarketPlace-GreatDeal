> **NOTE (2026-12-08): Aurora is being made private (see `plan_secrets_aurora.md`).** Once that is applied, commands below that run
> `dbt ...` or `psql ...` from the laptop no longer work. The scheduled transform runs seed + run + test by itself; for one-off
> full refreshes drop the table in the console Query Editor and let the next run rebuild it (never drop `fct_deal_candidates`),
> or run the city DB steps BEFORE applying the private-Aurora change.

# Plan: Toronto, Vancouver and Calgary (every number follows the city)

Status (2026-12-09): **Steps 0 to 5 built and deployed, Vancouver and Calgary switched on in `markets.csv` (Step 6), Step 7 code cleanup done (`market` required in the API, `dim_toronto_area_cities` removed). Left: owner checks (`check:site`, Lighthouse) and the one-time table drops listed in the deploy notes.** Originally: PLAN CONFIRMED BY OWNER 2026-12-07. Build one step at a time: explain, owner says go, build, verify, log.
This replaces the Issue A (cities) part of `plan_city_and_availability.md` and the Phase 10 sketch in `api_front_end.md` (which assumed Canada-wide rollups and `/cities/...` URLs). The sold-listings part (Issue B) of `plan_city_and_availability.md` is untouched and comes after this.

---

## 1. The problem in one paragraph

Every listing we scrape lands in one big pile. The scraper searches "Toronto, Ontario" within 100 km, but Facebook also returns shipping items and nearby foreign ones (the October sample had Quebec and US listings in a Toronto search). `benchmark_listings` and every `serving.*` table have **no location filter**, so averages, the cheapest-25% cutoff, charts, top deals and listings all mix places. A $465 listing in Louisville can become "the best deal in Canada". Fixing this is not one bug, it is adding **place as a first-class idea** from the scraper to the page.

## 2. Decisions (all confirmed)

| # | Decision | Choice | Why in one line |
|---|---|---|---|
| 1 | Cities | **Toronto, Vancouver, Calgary** (Montreal swapped for Calgary: French listings would need extra AI checks) | Three big English-language markets |
| 2 | Area per city | **65 km from downtown, same for all** (the owner chose 70; the Apify actor only accepts 1, 2, 5, 10, 20, 40, 65, 100, 250 or 500 km, so 65 is the nearest valid value) | About a one-hour drive; easy to explain; keeps strays out |
| 3 | URLs | **City in the path**: `/toronto/iphone/iphone-16-pro-max/`. The home page `/` is a **city picker** (a real page, not a pop-up), and the choice is remembered in the browser | Best for Google, caches simply, and the site is not indexed yet so changing URLs now costs nothing |
| 4 | Launch | Site **stays hidden** (no `site_live`, `noindex`, `robots.txt` Disallow, no sitemap submission) while we develop. Cities go on the site **Toronto first, then Vancouver and Calgary** as their data fills in | Matches how data accumulates |

**Defaults I chose (tell me if you disagree, otherwise they stand):**
- **No Canada-wide numbers.** With three cities, "Canada" would really mean "these three cities mixed", which is the problem we are removing. Instead every page is one city; a "compare cities" table can come later.
- **A listing's city comes from its own coordinates, never from the search that found it.**
- **One shared "normal price range" per product** (the 0.3x to 3x median outlier rule pooled across the three cities) so one city cannot redefine "normal".
- **One day bucket: Toronto time** for all cities (Vancouver is 3 hours behind, Calgary 2). A Vancouver listing posted at 9 pm may count as the next day. Fine for v1; state it on the Methodology page.
- **A city page for a model exists only with at least 10 listings in 30 days there**; otherwise it is not built, not in menus, not in the sitemap (avoids thin pages, and 10 is already the minimum for the cheapest-25% cutoff).
- **All 7 categories everywhere, but pilot with iPhone** in Vancouver and Calgary first, watch the Apify cost for a few days, then widen.
- **Email deal alerts stay Toronto-only** for now.

## 3. What the code looks like today (found by reading it)

| Area | Today |
|---|---|
| Scraper | `cli.py` `_build_run_input` uses `cities[0]` and one `radius_km: "100"` per config; the actor takes **one location per run** |
| Configs | 7 active categories (`iphone, macbook, ipad, gaming_console, apple_watch, airpods, smart_rings`); all search only Toronto |
| Orchestration | EventBridge `cron(0 */4 * * ? *)` (every 4 hours) -> fan-out Lambda -> one task per category -> Step Functions Map with `MaxConcurrency = 3`; DynamoDB mode key `{config}#facebook_legacy` |
| Raw table | `location_city`, `location_state`; **no coordinates column**, but `raw_payload.extraListingData.location` holds `latitude` and `longitude` (336 of 352 sample rows) |
| dbt | `benchmark_listings` has no location rule; `fct_products_daily` grain is `(product_model, stat_date)` with about 20 repeated lookups on `product_model`; `fct_deal_candidates` uses `dim_toronto_area_cities` (Toronto-only alerts) |
| Serving marts | keyed by `slug` (`mart_product_summary` has a unique index on `slug`) |
| API | 7 endpoints, all filter by `slug` or `category_key`, none by place; validation uses FastAPI `Literal` types giving a 422 with the allowed list; `Cache-Control` is set in `errors.py` |
| CDN | the API cache policy already includes **all query strings** in the cache key (`modules/cdn/main.tf`), so `?market=` caches per city with no infrastructure change |
| Website | `[category]` is a top-level route (so cities cannot simply be added beside it: they replace the top level); about 12 components build links by hand; build makes about 224 API calls (about 320 pages); listings load from `/data/listings/{category}/{slug}.json` |
| Docker image | already contains `configs/`, `transform/` and `alembic/`; **Alembic migrations run automatically at the start of every pipeline command**, so a migration applies on the next pipeline run |

## 4. Design in plain words (the "why")

1. **Keep raw facts raw, decide the business rule in dbt.** The raw table stores what Facebook gave us. "Which city is this?" is a rule (65 km, which cities count), and rules change. If the rule lived in the scraper or in a database column, changing the radius would mean rewriting history. As a dbt model on top of a small CSV, changing 70 to 60 is one edit and one re-run.
2. **Location of the listing, not of the search.** Facebook mixes in items from outside the radius and the same item can be found by two searches. So each listing is placed using its own latitude/longitude: distance to each city centre (a standard distance-on-a-sphere formula, "haversine"; no special database extension needed), nearest city within 65 km wins, otherwise the listing belongs to no city and is **excluded from every number**. A coordinate-less listing (about 5%) falls back to a city-name lookup; failing that it is excluded.
3. **Distance alone is not enough.** Blaine, Washington is about 50 km from Vancouver, inside a 65 km circle. So the rule also requires a Canadian province code (`ON`, `BC`, `AB`, ...). This is exactly the "US listings" problem (13.1), fixed as a side effect.
4. **Grain.** The "grain" of a table is what one row means. `fct_products_daily` today means "one product on one day". It becomes "one product in one city on one day". Adding `market_key` to the key is what makes every average and percentile be computed inside one city. This is the heart of the whole change.
5. **API: query parameter. Website: path.** The API is dynamic, so `?market=vancouver` is natural and CloudFront already caches each query string separately. The website is **static files**: one HTML file per URL, built ahead of time. A static file cannot read `?city=` at build time, and Google treats query variants as duplicates, so each city needs its own real path.
6. **Caching per layer.** API: `/api/v1/...?market=toronto` and `...?market=vancouver` are different cache entries (6 hours, cleared after each pipeline run, as today). Website: `/toronto/...` and `/vancouver/...` are different files in S3. The remembered city lives only in the visitor's browser (`localStorage`), so it never changes what is cached.
7. **Scrape early, build later.** The scraper change (Step 2) goes right after the data foundation, **before** the dbt/API/website work, so Vancouver and Calgary collect data for weeks while we build the rest.
8. **Toronto first, "enabled" flag.** Each city has an `enabled` flag in the city list. Only enabled cities with enough data appear on the site, so we can ship Toronto, then switch the others on without code changes.

## 5. Steps

Size: S = a short session, M = a session or two, L = several sessions. "Owner-run" = you run it (Terraform, Aurora, dbt against Aurora are not available in my shell).

### Step 0: Housekeeping and a baseline (S)
- **Repair the git index. DONE 2026-12-07.** Cause: a stale `.git/index.lock` from an interrupted git command on 2026-11-26 (and the index file was missing, so every file looked staged for deletion). The lock was moved aside as a backup and `git reset` rebuilt the index; `git fsck` is clean. If it returns: check `ps aux | grep "[g]it "`, then `rm .git/index.lock` and `git reset`. The repo lives in iCloud Drive, which can interrupt git writes; a normal folder outside iCloud is the lasting fix.
- **Baseline numbers (owner-run, read-only).** The script `analytical_sql_queries/step0_baseline.sql` measures the problem before the fix: states, top cities, coordinate coverage, **distance from downtown Toronto in bands**, the effect on the average and cheapest-25% cutoff for three products (all listings vs Canada within 65 km), how the scraper behaves per mode (the duplicate-memory question), runs per day, and the rollout checks. Run it from the repo folder:
  ```bash
  set -a; source .env; set +a
  psql "$DATABASE_URL" -f analytical_sql_queries/step0_baseline.sql > analytical_sql_queries/step0_baseline_results.txt 2>&1
  ```
  (`DATABASE_URL` in `.env` uses the `postgresql://` form, so `psql` accepts it. The first query may take 10 to 15 seconds while Aurora wakes. If the connection is refused, your current IP may not be allowed by the database's security group.) Then tell me when it is done and I will read the results file. It contains listing data only, no secrets, but check before committing it.
- **Confirm earlier rollouts (owner-run):**
  1. SQL part: section 9 of the baseline script (expects 69 products, max deal rank 25, column `lowest_5_avg_1d` present).
  2. `https://techdealradar.ca/api/v1/products/iphone-16-pro-max/listings/all` answers JSON, not `route_not_found` (13.2). Open it in a browser.
  3. `aws codepipeline list-pipelines` shows `<app>-api-pipeline` and `<app>-web-pipeline` (Phase 6.1 and 6.2 applied).
  4. Terraform: `cd infra/terraform && terraform plan` reports no pending changes except what you expect.
  Anything not done is noted in Section 13 of `api_front_end.md`; none of it blocks Step 1.
- Keep `site_live` unset (hidden). Nothing in this plan changes that.
- **How to see:** a results file with the "before" picture: how many listings are foreign or far, and how much they move the numbers.

### Step 1: Geo foundation in dbt, Toronto world (M)
**What:** `transform/seeds/markets.csv` (the single list of cities: key, display name, province, centre latitude and longitude, `radius_km` = 70, `search_location` text for Apify, `enabled`); `transform/seeds/city_market_map.csv` (city-name fallback, built from the data); new model `dim_listing_markets` (one row per listing: latitude/longitude pulled from `raw_payload`, province check, nearest city within radius, reason when excluded); `dim_classified_listings` and `benchmark_listings` gain `market_key` and drop listings with no city. dbt tests: a listing has at most one city; report of excluded cities.
**Why:** fixes the "far away and US listings" problem today for Toronto, with no scraper or migration change, and applies to all existing history because the coordinates are already in `raw_payload`.
**Status: BUILT 2026-12-07 (code only; not applied, not pushed). Tested** on a throwaway local Postgres with 16 made-up listings (a US town inside the Toronto circle, Blaine WA inside the Vancouver circle, garbage coordinates, missing coordinates, a BC province code with Toronto coordinates): every case was assigned or excluded as intended, and `benchmark_listings` kept only Toronto listings with the temporary guard on and all three cities with it off. dbt itself could not run in my shell (the launcher in `.venv1` points to a Python path that no longer exists), so `dbt parse` is not yet confirmed; your first `dbt seed` and `dbt run` is that check.

**The city rule (owner's wording, 2026-12-07, kept deliberately simple):** a listing WITH coordinates belongs to a city when it is within 65 km of the centre and its province code equals the city's province (so US towns never count). A listing WITHOUT coordinates belongs to a city when its city name and province code are in `city_market_map.csv`, the list of towns known to be within 65 km. A town missing from the list is excluded until it is added; the report lists the excluded towns with counts, so the list grows from real data. (I had added a third, data-learned tier and removed it again as unnecessary.) Tested with made-up listings.

**Files:** `transform/seeds/markets.csv` (3 cities, 65 km, plus `scrape_enabled` and `site_enabled` switches), `transform/seeds/city_market_map.csv` (68 starter city names, last-resort fallback), `transform/macros/haversine_km.sql`, `transform/models/transformed/dim_listing_markets.sql`, `benchmark_listings.sql` (now joins the market model and drops listings outside every city), `dbt_project.yml` (province codes; the temporary `benchmark_market_filter` guard was removed in Step 3), tests and descriptions in both `schema.yml` files, `tests/city_market_map_unique.sql`, and the report `analytical_sql_queries/step1_market_report.sql`.

**The temporary guard (REMOVED in Step 3):** `benchmark_market_filter: 'toronto'` kept Vancouver and Calgary out of the product-level numbers until Step 3 gives the statistics a city grain. Without it, once Step 2 starts scraping them, three cities would be averaged together, which is the problem we are removing. Step 3 deletes it.

**What to rebuild and what never to touch (your question):**
- **Never truncate or delete** `facebook.fb_listings_raw`, `facebook.fb_listings_classified`, `deal_alerts`, `notification_log`, `categories`, `pipeline_runs`. The raw and classified tables are the only copy of the scraped history (Facebook no longer shows sold listings) and cost AI calls to recreate. Listings outside the cities simply stop counting; nothing needs deleting, and changing the radius later is a seed edit.
- **Rebuild (safe, fully derived):** `benchmark_listings`, `fct_products_daily` (with a full refresh, because it is incremental and normally recomputes only the last 3 days, so old days would keep their old mixed numbers), and all `serving.*` tables.
- **Leave alone:** `fct_deal_candidates` (alert history; a full refresh could re-evaluate old listings) and `dim_classified_listings` (not changed).

**Your commands (owner-run, in this order, from the repo folder).** Run them **before** you commit and push: the 4-hourly pipeline runs dbt automatically after a push but does not do the full refresh, so history would stay mixed.
```bash
cd transform
dbt seed --select markets city_market_map
dbt run --select dim_listing_markets
```
Then read the report and check it makes sense (excluded cities, distances, the iPhone 16 Pro Max effect):
```bash
cd ..
set -a; source .env; set +a
psql "$DATABASE_URL" -f analytical_sql_queries/step1_market_report.sql > analytical_sql_queries/step1_market_report_results.txt 2>&1
```
If the exclusions look right, rebuild the numbers:
```bash
cd transform
dbt run --select benchmark_listings
dbt run --select fct_products_daily --full-refresh
dbt run --select path:models/serving
dbt test --select markets city_market_map dim_listing_markets benchmark_listings
```
(The full refresh runs the heavy percentile queries over all history; the earlier timezone rollout did the same.) Optional afterwards: clear the CloudFront `/api/*` cache (or wait up to 6 hours) and rebuild the site to see the new numbers.
**How to see:** the report file; no US-town deals left in `serving.mart_top_deals`; Toronto averages move slightly (strays removed) and I will explain the difference.
**Done when:** every serving number is computed from listings inside the Toronto 65 km circle and in Canada only.

### Step 2: Scraper and orchestration for several cities (M to L)
**STATUS 2026-12-07: BUILT as code (not applied, not pushed).** Changes vs the text below: the per-category cities are a `markets:` mapping (key -> Apify search text) in each `configs/*.yaml` (Terraform reads its keys with `yamldecode` into `local.market_rollout`; no separate `market_rollout` tfvars); `iphone` lists all three cities (the pilot), every other category lists only `toronto`; `radius_km` is "65" in all configs; `markets.csv` lost its `search_location` and `scrape_enabled` columns (so run `dbt seed --select markets --full-refresh`); the migration no longer backfills old rows (NULL = before multi-city, Toronto search). Owner-run: `terraform apply`, push (image rebuilds, migration `d5f2b8a1c3e7` runs at the next CLI start).

**What the actor allows (from its own input page, pasted by the owner 2026-12-07):** one `location` per run ("City, Province", for example `Vancouver, British Columbia`); `radiusKm` only **1, 2, 5, 10, 20, 40, 65, 100, 250 or 500** (that is why the city radius is 65, not 70); `daysListed` only **"1", "7" or "30"**; `listingsPerSearch` 1 to 500; `maxListingAge` (1h to 30d) needs detailed fetch and is not used by us; residential proxies required. The CLI will check radius and `daysListed` against these lists before calling the actor, so a typo fails at once instead of wasting a run.

**What to change:**
- **Config files (`configs/*.yaml`): yes, but they get simpler.** Replace the `cities:` lists with `markets: [toronto, vancouver, calgary]` (the search location text comes from `markets.csv`). **Keep `radius_km` in each config (owner decision 2026-12-07)**: it is the search radius sent to the actor, set to 65 in all configs; the dbt filter radius in `markets.csv` stays separate, and a check in Step 2 warns if a config's radius is larger than the `markets.csv` radius. Keep search terms, `listings_per_search`, `days_listed`, filters and timeouts.
- **Which city each category scrapes** is a new Terraform variable `market_rollout`, in the style of `category_configs` (for example `{ iphone = ["toronto", "vancouver", "calgary"], macbook = ["toronto"], ... }`), handed to the fan-out Lambda as an environment variable (the Lambda cannot read repo files). Adding a city to a category later is an edit to `terraform.tfvars` and an apply.
- Alembic migration (applies on the next pipeline run): `pipeline_runs.market_key` and `fb_listings_raw.search_market_key`, both nullable (audit and per-city cost tracking only; the listing's own location still decides its city).
- `cli.py`: new option `--market`; `location` comes from `markets.csv` (by `--market`) instead of `cities[0]`; `radiusKm` still comes from the config's `radius_km` (changed from "100" to "65"). Python reads the same CSV as dbt (it is in the image).
- `fanout/handler.py`: one task per (category, city in its rollout); DynamoDB key `{config}#facebook_legacy#{market}` (the Step Functions state already writes `mode = periodic` per `state_key` after a success, so per-city modes work without changing it); an old key without a city is read as `toronto`, so Toronto does **not** re-backfill; Vancouver and Calgary start in `initial` mode.
- Step Functions: tasks per run go from 7 to up to 21; `MaxConcurrency` can rise safely because the Apify account has **64 GB of memory** (an initial run asks for 4 GB each).
- **Pilot:** `iphone` only in Vancouver and Calgary, 2 to 3 days of watching cost and data, then widen to all 7 categories.

**Why:** the earliest step that starts collecting new data, so history builds while we do Steps 3 to 5.
**Owner-run:** Terraform apply (fan-out Lambda, Step Functions, the new variable); the image rebuilds by itself on push.
**How to see:** `pipeline_runs` grouped by `market_key`; Vancouver rows with `location_state = 'BC'` in `fb_listings_raw`; the Apify console showing the new runs and their cost.

**Apify budget (important, found on the owner's console page):** the usage meter reads **$28 of $34**. That is the monthly usage limit, and Toronto-only scraping has already used most of it. Three cities will cost roughly 1.6x as much (estimate: Vancouver about 0.4x of Toronto, Calgary about 0.25x). **Before the pilot, raise the limit** (Apify console, Billing, "Increase limits"); otherwise runs fail the moment the cap is hit. I do not know where in the billing cycle $28 was measured, so Toronto's real monthly rate may already be above $34. To decide the new limit, note the figure at the end of the billing cycle; we will set the limit from that, plus the pilot's measured cost.

**Other actors seen on the same page (not tested, for later cost work):** `memo23/facebook-marketplace-status-check` (about $0.30 per 1,000 checks; returns ACTIVE, SOLD, PENDING or REMOVED plus the price and title for a list of listing IDs: exactly what the sold-listings work needs, cheaper than I estimated); `hydedata/facebook-marketplace-scraper` (about $0.30 per 1,000, a monitor mode that returns only new listings and price drops); `blackfalcondata/facebook-marketplace-scraper` (about $0.90, tracks new and price-changed items); `futurafree/...` (about $0.45); `curious_coder/facebook-marketplace` ($1.50 per 1,000, new listings only). A different discovery actor changes the output format that `stage1.py` parses, so that is a trial for later; the current actor stays for now.

**Known limits:** a new city's first weeks are biased toward still-unsold listings (we can only see what is active when we first look); I will add a "data since" note. The actor's duplicate memory (`useDeduplication`) is undocumented per location, so I will check it in the pilot.

### Step 3: dbt city grain and serving tables (M)
**STATUS 2026-12-07: BUILT as code (not applied, not pushed).** Built: `fct_products_daily` grain `(product_model, market_key, stat_date)`; `benchmark_listings` guard removed (outlier rule stays pooled over all cities); `mart_product_summary` (key `(slug, market_key)`, new `has_enough_data` = 10 listings in 30 days), `mart_product_daily`, `mart_product_listings`, `mart_top_deals` all carry `market_key` in their keys; new `serving.dim_markets`; `fct_deal_candidates` now benchmarks against the listing's own city, gets a `market_key` column (`on_schema_change='append_new_columns'`, never full-refreshed) and its column `within_90km_toronto` now means "in the Toronto market" (name kept for the notify stage); `dim_toronto_area_cities` is unused (removed in Step 7); var `benchmark_market_filter` replaced by `min_listings_for_page: 10`. Tested on a throwaway Postgres with made-up data: Toronto avg 575 vs Vancouver 765 stay separate, Calgary (4 listings) has no cutoff, no top deals and `has_enough_data = false`.
**Owner-run (at the end, after the Step 1 commands):** `dbt run --select benchmark_listings`, `dbt run --select fct_products_daily --full-refresh`, `dbt run --select path:models/serving`, `dbt run --select fct_deal_candidates` (adds the column; no full refresh), `dbt test`.
**DEPLOY ORDER WARNING:** the serving tables change shape (`slug` alone is no longer unique), so the CURRENT API and website break against them. Pushing the dbt change alone would make the next scheduled run rebuild the serving tables in the new shape under the old API. So Step 3 must go live together with Step 4 (API) and Step 5 (website), not before.
**What:** `fct_products_daily` grain becomes `(product_model, market_key, stat_date)` (new key and index, partitions and every window lookup also match on city, one full refresh); `fct_deal_candidates` joins on city and keeps its Toronto-only alert column as `market_key = 'toronto'`; every `serving.mart_*` gets `market_key` in its key (`(slug, market_key)`, `(slug, market_key, stat_date)`, and so on); a new `serving.dim_markets`; `has_enough_data` per (model, city) using the 10-listings rule; tests per city.
**Why:** this is where "numbers mixed across places" truly ends: each average, cutoff, series and deal list is computed inside one city only.
**Owner-run:** dbt run, full refresh, serving tests.
**How to see:** SQL spot checks per city; the Toronto numbers match Step 1.

### Step 4: API with a `market` parameter (S to M)
**STATUS 2026-12-07: BUILT as code (not deployed).** `GET /v1/markets` (site-enabled cities, with `products_with_enough_data` slugs); optional `market` query parameter (`Literal` of toronto/vancouver/calgary, default `toronto`) on products, series, listings, listings/all, category products and deals; `market_key` in those responses plus `has_enough_data` on product summary and category cards; `api_contract.md` updated (also the cache note: max-age 300). Tested end to end (FastAPI test client on a local Postgres with made-up serving tables): Toronto 575 vs Vancouver 765, Calgary `has_enough_data` false, unknown city gives 422 with the allowed list. Adding a city later = add its key to `Market` in `repository.py` and the website. There were no committed API tests to update.
**What:** `GET /v1/markets` (enabled cities with name, province, and which models have enough data); optional `market` query parameter on every data endpoint (default `toronto` during the transition, made required in Step 7); an invalid city gives the existing 422 with the allowed list; responses carry a `market` object; the contract `api_contract.md` and tests updated (also fix its cache note: the code sets `max-age=300`, the contract says 120). No CDN change.
**Why:** the website must ask for one city at a time; the default keeps today's calls working during the switch.
**Owner-run:** none beyond the normal deploy (the API pipeline). **Ordering rule:** the new serving tables (Step 3) must exist before the new API is deployed.
**How to see:** `uvicorn` locally or the live API: `/v1/products/iphone-16-pro-max?market=vancouver`.

### Step 5: Website by city (L)
**STATUS 2026-12-07: BUILT as code (not deployed).** Pages moved with `git mv` under `web/src/pages/[market]/` (home, categories, the three hubs, `[category]/[slug]` tree, styleguide); new city picker at `/` (`pages/index.astro`: cards from `/v1/markets`, remembers the last city in localStorage and redirects a returning visitor unless opened with `?choose`); `lib/markets.ts` (cities, `marketOf(Astro)`; a city with no model that has enough data gets no pages); `lib/api.ts` and `lib/catalog.ts` take the city first and cache per city; a category with no model that has data in a city does not exist there; header city selector (desktop menu + mobile drawer) and pages outside a city show a "Choose your city" link; `{place}` is the city name in every title/description/H1; "Canada" copy updated on city pages, About and How it works; listing files at `/data/listings/{market}/{category}/{slug}.json`; search is limited to the current city (Pagefind filter `city`, hidden filter panel); `check:site` knows the new paths and fails on a link from one city into another. Tested: build against a local API with 3 cities (67 pages, `check:site` passes, different numbers per city, Calgary shows only its 1 model, picker and redirect and per-city search work in the browser). `robots.txt`, `noindex` and the sitemap switch are unchanged (site stays hidden). Old addresses such as `/iphone/` no longer exist (404 page).
**What:**
- Routes: everything moves under `src/pages/[market]/...` (the `[category]` tree, the hubs, categories). The root `/` becomes the **city picker** (cards for enabled cities with a few headline numbers; a returning visitor with a saved city is sent to it). About, Privacy, Terms and the other trust pages stay at the root; city keys can never equal a root page name.
- One helper builds every link (`marketPath(...)`) replacing about a dozen hand-written link builders (header, breadcrumbs, product tabs, cards, footer, hubs).
- Data layer: `api.ts` and `catalog.ts` take a market and cache per (city, slug); a model page is built only for (model, city) with enough data.
- City selector in the header (next to search) and in the mobile drawer.
- Text: `place` becomes the city ("Used iPhone 16 Pro Max price in Toronto"); the roughly 25 hard-coded "Canada" strings are reviewed one by one; the home and trust pages keep a general "in Canada" tone where it is true.
- Listings files become `/data/listings/{market}/{category}/{slug}.json`; the listings table reads the same path.
- Search (Pagefind) is filtered by city so Vancouver results do not show Toronto pages.
- `check:site` updated for the new paths. `robots.txt` and the hidden `noindex` stay exactly as they are.
- Build size: about 224 API calls per city, so roughly 600 to 700 for three, about 7 to 8 minutes at today's API throttle. Acceptable; raising the throttle or a bulk endpoint is an optional later improvement.
**Why:** this is the part visitors see; building it after the data layers means each page gets real city numbers.
**How to see:** `npm run dev`: `/` picker, `/toronto/`, `/toronto/iphone/iphone-16-pro-max/`, the selector switching cities, a city with no data absent from the picker.
**Care:** the web pipeline starts on every push that touches `web/**` and fails if the API it needs is not deployed. Keep web changes off `main` until Step 4 is deployed.

### Step 6: Switch Vancouver and Calgary on (S)
**DONE 2026-12-09** (the owner's readiness query showed about 4 weeks of Vancouver and Calgary iPhone history, 18 and 13 models with 10+ listings; both set to `site_enabled = true`). Set `enabled` for each city in `markets.csv` when it has enough data (about 2 to 3 weeks after the pilot), rebuild, read the pages and numbers, check they look sensible. No code change. Toronto is already on from Step 5.

### Step 7: Tidy and record (S)
**STATUS 2026-12-09:** done in code: `market` is required in every data endpoint (`DEFAULT_MARKET` removed from `repository.py` and the routes), `dim_toronto_area_cities` model file and schema entry removed (drop the old table by hand: `DROP TABLE IF EXISTS transformed.dim_toronto_area_cities;`), `api_contract.md` and `api_front_end.md` updated. Still the owner's: `npm run check:site` after a web build, Lighthouse on one page per type. Deploy the API before the next web build is not required (the site already sends `?market=` on every call).
Make the `market` parameter required in the API, remove leftover national code and strings, update `api_front_end.md` (build log, Phase 10 marked done in this form), `api_contract.md`, the README and the memory notes, run `check:site` and Lighthouse. **Going live (the launch switch) is a separate decision of yours** and its checklist stays in `api_front_end.md` Step 6.0.

## 6. Risks and how each is handled

| Risk | Handling |
|---|---|
| Apify cost rises | Pilot with iPhone only; measure; city tiers if needed; hard cap per run stays in config |
| A thin city shows noisy numbers | 10-listing rule per (model, city); pages are not built below it; `has_enough_data` flag in the API |
| Rules excluded too much (65 km too tight?) | Excluded listings and cities are reported after every run; the radius is a CSV edit and a re-run |
| Deploy ordering breaks the hidden site | Order: dbt (Step 3) then API (Step 4) then web (Step 5); web stays off `main` until the API is live; the site is hidden anyway |
| Long first build | Only (model, city) pairs with data are built; throttle can be raised later |
| First weeks of a new city are biased | "Data since" note; do not enable the city until it has about 2 to 3 weeks |

## 7. Not in this plan (still pending elsewhere)

- Sold and unavailable listings: `plan_city_and_availability.md` Issue B (it needs the same listing-level tables; do it after Step 3).
- Going live (launch switch), Search Console, the 6A wording read-through, 6B visuals, the git repair (Step 0).
- A "compare cities" table, per-city alerts, more cities (the CSV makes adding one a row plus the pilot routine).
