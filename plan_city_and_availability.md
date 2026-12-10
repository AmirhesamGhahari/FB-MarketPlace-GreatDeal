# Plan: Canada-wide cities, "is it still for sale?", and getting indexed

Status: **ANALYSIS AND OPTIONS, nothing built.** Written 2026-11-30 after re-reading `api_front_end.md`, `api_contract.md`, the scraper, the raw table, the dbt models, the fan-out Lambda, and the sample payloads.
This file extends Phase 8 (availability, Sec. 11.1/11.3) and Phase 10 (multi-city) of `api_front_end.md`. It does not replace them: where they already hold a decision, this file points to it and adds what was missing (costs, the shared data model, the order of work, what to measure first).

**Update 2026-12-09:** the sold-listings half (Sec. 3 and Sec. 9) is REPLACED by `plan_sold_listings.md` (re-check by URL with a status actor, append-only checks table, statistics left unchanged). Read that file instead.

**Update 2026-12-07:** the cities half (Issue A) is superseded by `plan_three_cities.md` (Toronto, Vancouver, Calgary; 70 km; city in the URL path; no Canada-wide rollup). The sold-listings half (Issue B) and the dedup addendum (Sec. 9) still stand.

Legend: **[REC]** = my recommendation. **[OWNER]** = a decision only you can make. Money figures are **estimates built from public price lists and the row counts we have**; Step 2 replaces them with measured numbers.

---

## 0. Short version

| | Finding | Recommendation |
|---|---|---|
| **Not indexed** | The launch switch is still off. `site_live` in `infra/terraform/variables.tf` defaults to `false` and `terraform.tfvars` has no override, so every automatic build ships `noindex` and `robots.txt: Disallow: /`. This is by design (Step 6.0), not a bug. It was waiting on 13.1 (US listings) and the wording review. | Do the **minimum country filter first (Step 0)**, then flip the switch. National URLs (`/iphone/...`) survive Phase 10 unchanged, so launching now wastes nothing, and Google needs weeks to index. |
| **Cities** | The scraper searches one place (Toronto, 100 km). The actor takes **one location per run**, so Canada-wide = many runs. Every listing already carries state and (with detail fetch) latitude/longitude, so we can assign a market from the listing itself. | Metro **markets** from a seed, **city in the URL** (`/cities/toronto/...`), selector in the header, no forced pop-up. Pilot with 3 markets, then grow. Phase 10 is right; this file sharpens the order and cost control. |
| **Sold** | `isSold`/`isPending` are `false` in **352 of 352** sample rows (search results only show live items), and a vanished listing keeps `valid_to IS NULL` forever. The actor we use **cannot check a listing by URL**, but other Apify actors can. | Three layers: (1) free text-signal flag and `last_seen_at` now, (2) a one-off **sold-rate-by-age calibration** (about $1), (3) paid **verification of only the listings we display**, with a hard cap. Show "available / may be sold / sold / unverified" on the site. |
| **Both issues** | Both need new columns on the listing, and both multiply cost with the number of markets. | Design **one** schema change (a `listing_status` table plus geo columns) so nothing is migrated twice. |

---

## 1. Why Google does not index the site yet

What I verified:
- `web/src/lib/site.ts`: `SITE_LIVE = import.meta.env.PUBLIC_SITE_LIVE === "true"`. When false, every page gets `noindex, nofollow` and `web/src/pages/robots.txt.ts` returns `Disallow: /`.
- `infra/terraform/variables.tf`: `site_live` default `false`; `terraform.tfvars` has no `site_live` line. The automatic web pipeline (Step 6.2) therefore always builds the hidden version, **even if you once ran `infra/deploy_web.sh live` by hand: the next pipeline run overwrites it.**
- I could not open `https://techdealradar.ca/robots.txt` from here (the company network isolates the page), so **please check it yourself** (see the checklist). If it says `Disallow: /`, this is the cause.

Launch checklist (from Step 6.0, repeated because it is the whole fix):
1. Finish the gate: country filter (Step 0 below) and a read of the wording (6A).
2. `site_live = true` in `terraform.tfvars`, `terraform apply`, then start the web pipeline once (`aws codepipeline start-pipeline-execution --name <app>-web-pipeline`).
3. Verify: `/robots.txt` shows `Allow: /` and a `Sitemap:` line; page source has no `noindex` (listings pages keep theirs on purpose).
4. Google Search Console: add the DNS TXT record through `extra_dns_records`, submit `https://techdealradar.ca/sitemap-index.xml`; do the same in Bing Webmaster Tools.
5. Expect days to weeks before pages appear; a new domain with about 320 pages is normal. Use the "URL inspection" tool in Search Console to see why a page is not indexed.

**Why launch before the city work:** Phase 10 option A keeps the national pages at their current URLs and adds `/cities/...` beside them. Everything indexed now keeps its ranking later. The only change is wording ("Canada" becomes a real rollup of all Canadian listings), which the `{place}` placeholder already prepared.

---

## 2. Issue A: cities across Canada

### 2.1 What the code and data say (facts, not guesses)

| Fact | Where | Consequence |
|---|---|---|
| One search place per config: `cities[0]` + one `radius_km` | `cli.py` `_build_run_input` | Multi-city needs a loop over markets |
| The actor handles **one `location` per run**; there is no multi-location input | Apify actor page (`raidr-api/facebook-marketplace-scraper`) | Each (category, market) pair is its own run (as Phase 10 already says) |
| Fan-out makes one task per category; DynamoDB key `{config}#facebook_legacy` has no market | `infra/lambda/fanout/handler.py` | State key and tasks need a market part |
| Raw table has `location_city`, `location_state`; no country, no lat/lon | `fb_listing_raw.py`, `stage1.py` | Add columns; backfill from `raw_payload` |
| `extraListingData.location` holds `latitude`/`longitude` in the sample (336 of 352 rows) | `sample_data/SAMPLE_RAW.csv` | Coordinates need no extra scraping; the 16 rows without are the ones without detail data |
| States in the sample: ON 326, QC 23, IN 1, TX 1, PA 1 | same | **Search location is not listing location.** Quebec and US items appear in a Toronto search, so the market must come from the listing's own location, never from the search that found it |
| `benchmark_listings` and all `serving.*` have no location filter; the 25th-percentile cutoff is the most sensitive number | dbt models, 13.1 | A single US listing at the cheapest end moves the cutoff and the top-deals list |
| Listings JSON already has `location_city` per row | `mart_product_listings` | A city filter on the listings table is cheap even before multi-city data exists |

### 2.2 Decision 1: what is a "place" on the site? (market definition)

| Option | Pros | Cons | Verdict |
|---|---|---|---|
| A. Exact city (Mississauga, Brampton...) | Precise | Too few listings per model; one metro splits into 10 thin pages | No |
| **B. Metro market from a seed table** | Enough data per page; matches how people shop; simple wording ("Greater Toronto") | Needs a mapping table and edge-case rules | **[REC]** |
| C. Free radius around any point | Best precision | Cannot be pre-built or cached; each query unique | Later, maybe |
| D. Province only | Few pages, easy | Too coarse for pick-up ("Ontario" is 1,500 km wide) | A rollup level only |

Hierarchy **[REC]**: listing -> market -> province -> Canada. "Canada" is a real group computed from all Canadian listings, never an average of market averages.

Starting list **[OWNER]** (Phase 10 open question 1, population order, roughly 45% of Canadians live in the first six): Greater Toronto and Hamilton, Montreal, Vancouver, Calgary, Edmonton, Ottawa-Gatineau. Wave 2: Winnipeg, Quebec City, Kitchener-Waterloo, London, Halifax, Victoria. Wave 3: Saskatoon, Regina, Windsor, St. John's and others as data shows. Everything else is "Rest of Canada", counted only in Canada totals.

### 2.3 Decision 2: how do we collect Canada-wide data? (scraping strategy)

| Option | How | Cost shape | Pros | Cons | Verdict |
|---|---|---|---|---|---|
| S1. One big national search | Location "Canada", radius max | Cheap | Simplest | Facebook ranks by distance from a point; no real national mode; dense metros starve small ones; no control per city | No |
| **S2. Tiered metro searches** | One run per (category, market); big markets every run, small markets daily/weekly; per-market `listings_per_search` | Grows with markets | Control per city; matches the page design; incremental rollout | More runs, more orchestration | **[REC]** |
| S3. Every Canadian city | Hundreds of runs | Very high | Complete | Long tail, overlap, unaffordable | No |
| S4. S2 plus a cheap weekly "rest of Canada" sweep | Extra low-cap runs in small cities | Small extra | Fills gaps in the Canada rollup | Low value early | Later |

How S2 stays affordable:
- `useDeduplication: true` is already set, so seen listings should not pay the detailed-fetch price again (verify this in Step 2; it is the biggest cost lever).
- Periodic runs use `days_listed` small (1 to 3 days) for markets that run often; a long window only for the first backfill of a new market.
- Tiers in the markets seed (`tier`: every run / daily / weekly), and a hard per-run cap in config.
- New markets start in `initial` mode (backfill) through the new DynamoDB key; existing Toronto history is untouched.

**Cost model (estimate).** Public numbers for this actor: about **$0.40 per 1,000 listings standard, about $1.50 per 1,000 with detailed fetch**, and we use detailed fetch (needed for description and coordinates). Observed volume for Toronto: about 800 to 1,500 current rows per day across all categories.
- Toronto alone: 800 to 1,500 new listings/day x $1.50/1,000 = about **$1.2 to $2.3 per day, $36 to $68 per month** (plus search-page overhead per run).
- Other markets scale roughly with population. Relative to Toronto: Montreal about 0.6, Vancouver about 0.4, Calgary, Ottawa and Edmonton about 0.2 each. Six markets is about 2.7x Toronto, so **about $100 to $190 per month**; twelve markets about 3.5x to 4x.
- Add: Gemini classification (cents per 1,000 listings), Fargate seconds, a little more Aurora time while awake. These are small next to Apify.
- Your real Apify bill replaces all of this in Step 2. If the measured Toronto number is much higher than $36 to $68, the cause is probably repeated detailed fetches or too many search terms, which is worth fixing before adding markets.

### 2.4 Decision 3: how does a visitor choose a city? (website)

You suggested "enter the website, choose the city". Options:

| Option | What happens | SEO | Effort | Verdict |
|---|---|---|---|---|
| U1. Full-screen "choose your city" pop-up on entry | Everyone must pick first | **Bad.** Google can penalise intrusive interstitials and Googlebot sees the pop-up, not the content; also annoys visitors who arrive from a search | Small | No |
| **U2. City in the URL + selector + memory** | `/cities/toronto/iphone/iphone-16-pro-max/`; header selector; remembers the choice in the browser; a non-blocking suggestion ("Prices near you: Toronto?") | **Best.** Each city page is a real page that can rank for "used iphone 16 pro max toronto" | Large | **[REC]** |
| U3. Selector only, same URL (JavaScript swaps numbers) | Google sees one national page | Poor; no local landing pages | Medium | Only as a stop-gap |
| U4. Subdomains per city | `toronto.techdealradar.ca` | Splits authority, more DNS and certificate work | Large | No |

Rules for U2 (already in Phase 10, restated):
- National pages stay the "Canada" version at their current URLs.
- A city page is built **only when the (model, city) has enough data** (start: about 20 listings in 30 days); otherwise no page, no sitemap entry, and the link goes to the Canada page. This avoids thin duplicate pages.
- Each city page gets its own title, text and numbers, plus a comparison with Canada ("Toronto $1,090 vs Canada $1,098") and breadcrumbs markup.
- Listings pages stay `noindex`.
- The city suggestion never redirects automatically (Google must always see the same page for a URL).
- **Page budget:** 69 models x 12 markets x 4 tabs is about 3,300 pages. First pass: build only the model overview and a city hub per market (about 800 at most, fewer after thresholds); add the other tabs for the biggest markets later.

**Quick win available before any new data [REC, optional]:** a city dropdown on the listings tables using the `location_city` already in each row. It shows the idea to visitors at no scraping cost, but it does not change the statistics, so it is not a substitute for U2.

### 2.5 End-to-end change list, layer by layer

| Layer | Change | Notes |
|---|---|---|
| **Seeds** | `markets.csv` (key, display name, province, lat, lon, `search_location`, `radius_km`, `tier`, `enabled`); `city_market_map.csv` for exact names ("Montréal", "St Catharines") | Coordinates (nearest enabled market within its radius) are the fallback; else `other` |
| **Alembic** | Raw: `location_lat`, `location_lon`, `country`, `search_market_key`; backfill from `raw_payload->'extraListingData'->'location'` | Existing rows keep working |
| **Country rule** | Province code `ON/QC/BC/AB/...` means Canada; US state codes mean not Canada; coordinates as second check | Fixes 13.1 properly |
| **Scraper** | `markets:` list in each config with per-market `radius_km` and `listings_per_search`; `cli.py` loops markets | Remove the `cities[0]` assumption |
| **Fan-out and state** | One task per (config, market); DynamoDB key `{config}#facebook_legacy#{market}`; a key without a market is read as `toronto` | New market starts `initial`; no re-backfill of Toronto |
| **dbt** | `dim_classified_listings` gets country, province, market; `benchmark_listings` filters Canada and adds `market_key`; `fct_products_daily` grain becomes (model, market, day) with a Canada group | Implementation tip: expand each listing into two rows (its market and `canada`) and reuse the existing window logic with `market_key` as an extra partition key; much less new SQL than a second model. Keep the outlier rule (0.3x to 3x median) **national** |
| **Serving** | `market_key` in every mart and unique index; `has_enough_data` flags | Data volume stays tiny (under 60,000 daily rows); the percentile queries need a timing test |
| **API** | `GET /v1/markets`; optional `market` parameter (default `canada`) on all data endpoints; unknown market gives 404 `unknown_market`; responses carry the market and a `sample_ok` flag | CloudFront already caches by query string; no infra change |
| **Build data path** | The build must stop calling the API per page (thousands of pages at 2 requests per second is hours). Last pipeline step writes JSON **snapshots per market** to S3, and the site reads them | Decide snapshot vs bulk endpoint in Step 3; this also makes "serve everything static" real |
| **Website** | `/cities/` routes, selector, text helpers take `place`, "cheapest cities for this model" table, per-market templates in `seo_templates.yaml` | `{place}` placeholder is already in place |
| **Time zone** | Keep the single Toronto day bucket for v1 | A Vancouver evening listing counts for the next day; acceptable, state it in Methodology |

### 2.6 Risks specific to this issue

| Risk | Mitigation |
|---|---|
| Apify cost multiplies with markets | Measure first; tiers; per-run cap; pilot 3 markets; dedup check |
| Thin markets give noisy averages | Minimum sample thresholds; `sample_ok`; no page below the threshold |
| Quebec listings in French | Test Gemini accuracy on a French sample before enabling Montreal and Quebec City |
| Shipping-only listings distort a city | Count a listing in its seller's market (REC); optionally exclude shipping-only from market stats |
| Wrong market for odd city names | Seed map, coordinate fallback, a dbt test, and a report of unmapped cities after every run |
| Duplicate listing found by two markets' searches | Already safe: unique on (category, listing id); market comes from the listing's own location |

---

## 3. Issue B: is this listing still for sale?

### 3.1 What the code and data say

- `is_sold` is captured but is `false` in **352 of 352** sample rows; `isLive` is always `true` and `isPending` always `false`. Facebook's search results only return live items, so the flags carry no information at the moment we scrape.
- `stage1.py`: a listing seen again with no change is counted as `skipped` and **nothing is written** (no `last_seen_at`). A listing that vanished keeps `valid_to IS NULL` forever, so `dim_classified_listings` treats it as current.
- Sellers often edit the title or description to say "SOLD" / "pending" **before** the listing disappears. `title` and `description` are CDC fields, so a re-seen edit creates a new row version, but only if the listing is seen again.
- **Coverage problem for "not seen = sold":** periodic runs cap each search at 100 results (`listings_per_search: 100`) and the busiest product has about 780 listings in 30 days. A live listing can easily fall outside the 100 returned in a given run, so absence from one run proves little. (I did not check the actor's sort order; Step 2 measures it.)
- The actor we use takes no listing URLs, so it cannot re-check a single listing. Other Apify actors can; the ones I found (names from their Apify pages, **not tested**): [`scrapingmonkey/facebook-marketplace-scraper`](https://apify.com/scrapingmonkey/facebook-marketplace-scraper) (a `status` mode that takes listing IDs or URLs and returns price and availability), [`kaitoeasyapi/facebook-marketplace-listings-scraper`](https://apify.com/kaitoeasyapi/facebook-marketplace-listings-scraper) (takes item URLs, returns live / pending / sold), [`deepmine/facebook-marketplace-scraper`](https://apify.com/deepmine/facebook-marketplace-scraper/api) (item details and a sold tracker). Their prices and reliability are unknown until a trial.

### 3.2 Signals and options (cost and benefit)

| # | Signal / method | What it catches | Misses / risks | Cost | Effort | Verdict |
|---|---|---|---|---|---|---|
| B1 | **Text flag**: regex on title and description (`sold`, `pending`, `no longer available`, `sold ppu`, `gone`...), in dbt like `has_defect_keyword` | Sellers who wrote it; owner already saw this case | Listings that vanish without edits; false hits ("not sold separately", "sold out of box") need careful patterns | Free | Small | **[REC] now** |
| B2 | **Last seen**: separate table updated on every sighting, status derived from age of last sighting relative to the last successful run of that listing's market | Dead listings younger than the search window, when the run covers them | Cap coverage (3.1); blind for old listings; a failed or short run must not mark everything stale | Free | Small to medium | **[REC] now, as a signal not a verdict** |
| B3 | **Age rule**: after N days show "may be sold" | Crude but honest | Hides long-lived real listings | Free | Trivial | **[REC] after calibration (B4)** |
| B4 | **Calibration sample**: re-check about 200 to 300 stored URLs once with a URL-capable actor, bucket by age (0-2, 3-7, 8-14, 15-30 days) to get a real "sold or gone rate by age" curve | Tells us how bad the problem is and how good B1 to B3 are | One-time view, not live | About $1 or less (estimate; trial prices) | Small | **[REC] do first** |
| B5 | **Active verification** of listings we display, in the pipeline | Authoritative: live / pending / sold / gone, even for old listings | Per-check cost; Facebook blocking; actor reliability; "check failed" must not mean "sold" | Estimate below | Medium to large | **[REC] for the displayed set only** |
| B6 | Visitor "report sold" button | Free signal at scale later | Needs a write path and abuse handling | Free | Medium | Later |
| B7 | Verify **everything** every day | Complete | About 30,000 listings x checks = tens of dollars per day | Too high | | No |

**Verification cost (estimate, assumes $0.50 to $2.00 per 1,000 checks, to be replaced by the trial).**
- Scope the check to what visitors see: top deals (up to 25 per model), the five cheapest per window, and listings under each model's 25th-percentile cutoff. About 2,000 candidates per big market.
- Re-check each at most once per 3 days (the set changes slowly): about 400 to 700 checks per day per big market = **$0.20 to $1.40 per day, about $6 to $42 per month per big market**.
- Hard cap per run (config), ordered by "largest gap below the cutoff first", so the best deals are always verified first and cost can never run away.

### 3.3 Data model (shared with Issue A)

One new small table, so the raw CDC table stays clean and nothing creates extra row versions:

`facebook.fb_listing_status` (one row per `fb_listing_id`):

| Column | Meaning |
|---|---|
| `fb_listing_id` (PK), `first_seen_at`, `last_seen_at`, `last_seen_run_id`, `times_seen` | Updated by Stage 1 for **every** listing in a run (one batched `UPDATE ... WHERE id = ANY(...)`), including unchanged ones |
| `search_market_key` | The market whose search last saw it (audit, and the reference for "did that market's run succeed?") |
| `verified_at`, `verification_status` (`live`, `pending`, `sold`, `gone`, `unknown`), `verification_source` | Written by the verification step (B5) or the calibration (B4) |
| `text_sold_signal` | Optional: the B1 result computed at ingest, or leave B1 in dbt |

dbt model `listing_availability` (one row per listing) derives one `availability`:
1. `sold` / `gone` if verified so (and the check is newer than the last edit);
2. `pending` if verified pending;
3. `likely_sold` if the text flag matches, or (after calibration) older than N days and not seen in the last K successful runs of its market;
4. `available` if verified live within 48 hours, or seen in the latest successful run of its market;
5. `unverified` otherwise (this is what everything is today).

Rules: only mark a market's listings stale when its recent runs **succeeded with a normal record count** (use `pipeline_runs`); "unknown" never means "sold"; verification newer than the last sighting wins.

### 3.4 Pipeline change

```
scrape (per market) -> classify -> VERIFY (new) -> dbt -> build site -> notify
```
`VERIFY` is a new Step Functions state (Fargate task `run-facebook verify`): pick candidates with SQL (price under the model's cutoff, 30 days or younger, not verified in the last 72 hours, capped, best deals first), call the status actor, write `fb_listing_status`. A failure is caught so the site build still runs (like `BuildWebsite` today). Candidates come from SQL rules, not from the previous `mart_top_deals`, so there is no chicken-and-egg with dbt.

### 3.5 What the website shows

| Place | Behaviour |
|---|---|
| Top deals and "cheapest" lists | **Active-only**: hide `sold`, `gone`, `likely_sold`. These are the pages that must not lie |
| Listings table | A status chip per row: "Available (checked 5 h ago)", "May be sold", "Sold", "Not verified"; filter "Hide sold" **on by default**, so the owner's complaint disappears from the first view |
| Statistics (averages, charts, cutoffs) | **Keep sold listings** (they are real asking prices for the period); label "asking prices, including listings that may have sold" in Methodology. Add the "cheapest available now" next to "cheapest seen" as Sec. 5.1.1 already planned |
| Freshness | "Availability checked X ago" beside `data_as_of` |
| Between rebuilds | Optional later: a small `status.json` on S3 updated by the verify step so rows can update without a full rebuild |

**Bonus once `last_seen_at` exists:** "time to disappear" approximates time to sell, so the site can show "typically sells in N days" per model and city. Competitors do not show it, and it is real, unique content for SEO.

---

## 4. Order of work (both issues together)

| Step | What | Size | Depends on | Result you can see |
|---|---|---|---|---|
| **0. Unblock launch** | Geo columns (country, province, lat/lon) via Alembic and backfill; `country = 'CA'` filter in `benchmark_listings`; `full-refresh` `fct_products_daily`; rebuild serving; then `site_live = true` and Search Console | Small to medium | Decisions: none big | No US listings; the site becomes indexable |
| **1. Status foundation** | `fb_listing_status` table; Stage 1 writes sightings; B1 text flag; `listing_availability` model; chips and the "Hide sold" default; contract fields (`availability`, `last_seen_at`) | Medium | 0 (shares the migration) | Listings and deals show a status; obvious "SOLD" ones disappear |
| **2. Measure (no code, or tiny scripts)** | Apify cost per run and per month; dedup check; coverage of last-seen; the B4 calibration sample; Gemini accuracy on French samples; unit price of 2 or 3 status actors | Small | 1 for coverage | Real numbers to replace every estimate here; the sold-rate-by-age curve |
| **3a. Markets track** | `markets` seeds, scraper loop, fan-out per market, dbt market grain, API `market`, snapshots, `/cities/` pages, selector. **Pilot 3 markets** (Toronto, Montreal, Vancouver), then batches | Large (this is Phase 10 steps 10.2 to 10.9) | 0, 2 | City pages and selector |
| **3b. Verification track** | `verify` Fargate command and Step Functions state, cap and cadence config, status actor wired in, age rule from the calibration | Medium | 1, 2 | "Available (checked X ago)" with authority; dead deals gone from top lists |
| **4. Roll out markets** | Waves of 3 to 6 markets while watching Apify cost, data volume and Search Console | Ongoing | 3a, 3b | Canada-wide |

3a and 3b touch different files and can run one after the other or in parallel; they share only `fb_listing_status`, which is why Step 1 comes first. Verification costs grow with markets, so measure the Toronto cost in 3b before wave 2 of 3a.

---

## 5. Measurements to run first (read-only; owner-run on Aurora)

```sql
-- 1. How many current listings are outside Canada, and where (state codes in the raw table)
select location_state, count(*) from facebook.fb_listings_raw
where valid_to is null group by 1 order by 2 desc;

-- 2. Effect of non-Canadian listings on the cheapest end (is the cutoff polluted?)
select location_state, count(*), min(price), percentile_cont(0.25) within group (order by price)
from transformed.dim_classified_listings
where product_model = 'iPhone 16 Pro Max' and price > 0 group by 1 order by 2 desc;

-- 3. How many listings already say sold/pending in the text (size of B1)
select count(*) filter (where lower(title || ' ' || coalesce(description,'')) ~ '\y(sold|pending|no longer available|sold ppu)\y') as text_sold,
       count(*) as total
from transformed.dim_classified_listings;

-- 4. Search coverage: how many results does a periodic run return per search term vs the cap (100)?
select search_query, count(*) from facebook.fb_listings_raw
where pipeline_run_id = (select id from pipeline_runs where mode = 'periodic' order by started_at desc limit 1)
group by 1 order by 2 desc;   -- column names may differ; check pipeline_runs first

-- 5. How many current rows have coordinates (market assignment fallback)
select count(*) filter (where raw_payload #> '{extraListingData,location,latitude}' is not null) as with_coords, count(*) as total
from facebook.fb_listings_raw where valid_to is null;
```
Also from the Apify console (no SQL): spend per run and per month for this actor, and whether runs with `useDeduplication` really skip detailed fetches of known listings.

---

## 6. Decisions I need from you (one at a time, in this order)

1. **Launch sequence:** do Step 0 (country filter) and go live first, or finish the city work before going live? **[REC] Step 0 then live.**
2. **Market list and radii** for the 3-market pilot and the first six (2.2).
3. **City UX:** U2 (city in the URL, **[REC]**) or U3 as a stop-gap first.
4. **Sold handling:** accept the three-layer plan (B1+B2 now, B4 calibration, B5 for the displayed set), and the default "Hide sold" behaviour.
5. **Budget:** a monthly ceiling for Apify (scraping plus verification) so the tiers and caps in config are set to it.
6. **Quebec:** include Montreal and Quebec City in the first waves (needs the French accuracy check) or later.

---

## 7. Things to watch (not part of the plan, but found on the way)

- **Git index:** `git status` shows 217 tracked files as staged for deletion while the files exist on disk (and as untracked). Looks like the index was emptied (iCloud sync or an interrupted operation). Do not commit until it is repaired; `git reset` (mixed) rebuilds the index from `HEAD` without touching files. Owner-run.
- The 2026-11-24 rollout steps (13.5: rebuild serving, redeploy API, invalidate `/api/*`) and 13.2 (`/listings/all`) must be done before the first `live` build, as the earlier notes say.
- Terraform runs and Aurora queries stay owner-run (no `terraform` in the assistant's shell).

## 8. Sources

- Apify actor in use: https://apify.com/raidr-api/facebook-marketplace-scraper (one location per run; detailed fetch adds description and coordinates; pricing table; no URL input)
- URL-capable actors listed in 3.1 (Apify pages, untested): scrapingmonkey, kaitoeasyapi, deepmine
- Repo: `api_front_end.md` Sec. 5.1.1, 5.6 (Step 6.0), Phases 8 to 10, 11.1, 11.3, 13.1; `api_contract.md`; `src/.../facebook_legacy/{cli,stage1}.py`; `infra/lambda/fanout/handler.py`; `transform/models/...`

---

## 9. Addendum (2026-11-30, owner question): can Apify give only new or changed listings?

**Short answer.** Not as a change feed. Facebook publishes none, and Apify's webhooks only say "a run finished". The closest thing is what we already use: `useDeduplication: true`, where the actor remembers listing IDs across runs and "only returns new listings not seen before" (actor README). Our CDC in `stage1.py` runs afterwards, on our side.

**What this changes in the plan above (a correction to Sec. 3):**
- With dedup on, a listing we already have is **not returned again**. So (a) CDC "changed" rows (price drops, "SOLD" edits) cannot arrive for those listings, and (b) the `last_seen_at` signal (B2) will not update, because there are no re-sightings. B2 only works if dedup is off, which makes every run return and detail-fetch every listing again (several times the cost).
- Consequence: keep dedup on for **discovery** (cheap: new listings only) and get "changed or gone" from a separate, **targeted refresh** of only the listings we display, with a URL-capable actor (B5). One refresh returns price and status together, so it also catches price drops. That is the cheapest design that still gives you events: discovery = "new", refresh = "changed or sold".
- B1 (text flag) still works for text present when the listing was first scraped; B2 is demoted to "only if the measurement below shows re-sightings exist".

**Unknowns to measure (the README does not say):** whether dedup skips the detail request for seen listings (the biggest cost lever), whether its memory is per location or global (matters for overlapping market radii), and how long it remembers. Owner-run check of what the pipeline actually sees:
```sql
select mode, count(*) as runs, sum(total_records) as returned,
       sum(newly_added_count) as new, sum(change_added_count) as changed, sum(skipped_count) as skipped
from pipeline_runs where stage = 'stage1_facebook' group by 1;
```
If periodic runs show `skipped` and `changed` near zero, dedup is hiding re-sightings (expected). Also compare an Apify run's cost with and without dedup on one small search.

**Cost levers that follow:** discovery cost scales with **new listings** (not cities x all listings); what grows per market is the fixed search-page overhead per run and search term, so small markets should run less often. Short `days_listed` (1 to 3) on periodic runs.
