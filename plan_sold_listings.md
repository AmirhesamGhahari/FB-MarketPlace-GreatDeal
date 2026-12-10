# Plan: sold and removed listings (Issue B of `plan_city_and_availability.md`, redesigned)

Status: **PLAN ONLY, written 2026-12-09, nothing built.** Money figures are estimates from the actor's public price (about $0.24 to $0.30 per 1,000 checks) and our row counts (about 20,500 listings in the last 30 days across the 3 cities); Phase 0 replaces them with measured numbers.
This file REPLACES Sec. 3 of `plan_city_and_availability.md` (and its Sec. 9 addendum). The cities part of that file is superseded by `plan_three_cities.md`.

## 1. The problem and why the scraper alone cannot fix it

- Facebook's search results only contain live listings. When a listing sells it disappears from search, so **our scraper never sees the "sold" moment**. `is_sold` in `fb_listings_raw` is `false` in every sample row.
- `useDeduplication: true` (kept on, it is what keeps scraping cheap) means a listing we already have is **not returned again**. So there are no re-sightings, and "not seen in the latest run" tells us nothing. (This is why the old B2 "last seen" idea is dropped.)
- A vanished listing keeps `valid_to IS NULL` forever, so dbt treats it as current and it can sit in the top deals for weeks.
- The two signs a person sees on Facebook are only visible by **opening the listing's own URL**: (1) the page says it is not available (listing removed/expired/sold), (2) the listing shows "Sold" (or the seller put SOLD in the title). So the fix has to be a **re-check by URL**, not a better search.

## 2. The design in one picture

```
scrape (new listings only) -> classify -> VERIFY (new) -> dbt transform -> build site -> notify
                                              |
        re-check chosen listings by id/URL with a status actor -> append rows to facebook.fb_listing_checks
```
Everything else (dbt, API, website) only READS the latest check per listing.

### 2.1 How a check is done
Actor: `memo23/facebook-marketplace-status-check` (Apify, plain HTTP, no login; input `listingIds` or `startUrls`, `maxConcurrency`; about $0.24 to $0.30 per 1,000 checks; reported 98.5% successful runs, but only about 40 users, so keep it replaceable). Output per listing: `status` = ACTIVE, SOLD, PENDING, INACTIVE (delisted, not sold), REMOVED (page no longer resolves), UNDETERMINED (the check failed), plus current `price` and `title`.
Mapping to what the owner described: "URL not available" = REMOVED / INACTIVE; "Sold" = SOLD (and the returned title is also scanned for "sold" as a backup).
Alternatives if it breaks or misbehaves (same idea, untested): `scrapingmonkey/facebook-marketplace-scraper` (status mode), `coregent/facebook-marketplace-scraper` (LISTING/MONITOR mode). Keep the call behind ONE function `fetch_statuses(ids)` so swapping is a one-file change.
**Hard rule: UNDETERMINED never means sold.** It is stored and retried next run.

### 2.2 What we check (the cost control)
Checking all 20,500 listings every run would be about $18 a day. Instead a run checks a **capped, prioritised list** chosen by SQL from last run's serving tables:
1. P1: listings visitors see first: the top deals per product and city (`serving.mart_top_deals`, top 40 as a buffer), the 5 cheapest per window, anything below the city/product cutoff that was just listed. Re-check when the last check is older than 24 h.
2. P2: other listings below the product's 25th-percentile cutoff, listed within 30 days. Re-check when older than 3 days.
3. P3: never checked and not in P1/P2 stays "unverified" (shown with an age hint after calibration).
Order inside a priority: biggest gap below the cutoff first. **Cap per run** (config, start at 400; at 3 runs a day that is at most about 1,200 checks a day, about $0.36 a day, about $11 a month).
Why a lag is acceptable: candidates come from the PREVIOUS run's tables (no chicken-and-egg with dbt), and a brand-new listing (under about 8 hours old) is almost certainly still for sale.

## 3. Data model

New append-only table `facebook.fb_listing_checks` (Alembic migration), NOT columns on `fb_listings_raw` (a check would create CDC versions and break `_has_changed`):
`id`, `fb_listing_id`, `checked_at`, `status` (active / pending / sold / inactive / removed / undetermined), `price`, `currency`, `title`, `source` (actor name), `pipeline_run_id`. Index `(fb_listing_id, checked_at desc)`. About 1,200 rows a day, so tiny. Keeping every check also gives price-drop history and time-to-sell for free.

New dbt model `transformed.listing_availability` (table, one row per listing), reading the latest NON-undetermined check:
| Value | Rule |
|---|---|
| `sold` | latest check SOLD, or its title matches the sold pattern |
| `gone` | latest check REMOVED or INACTIVE |
| `pending` | latest check PENDING |
| `available` | latest check ACTIVE |
| `likely_sold` | no check, but title/description matches the sold pattern (B1, same style as `has_defect_keyword`, careful with "not sold separately"), or (after calibration) older than N days |
| `unverified` | everything else (all listings today) |
A check older than the current raw version of the listing (a seller edited it after the check) is ignored. Plus `last_checked_at`, `price_at_check`.

## 4. What changes in dbt, API and the website

| Place | Change | Why |
|---|---|---|
| `benchmark_listings`, `fct_products_daily`, averages, cutoffs, charts, `has_enough_data` | **No change** | These are asking-price statistics. Excluding sold items would bias them: sold listings are the fairly priced ones, and only the checked subset could be removed, unevenly. Say so in Methodology ("asking prices, including listings that may have sold"). |
| `mart_top_deals` | rank only `available`, `unverified` listed under 2 days ago; exclude sold, gone, likely_sold, pending | The page that must not lie |
| `mart_product_listings` | add `availability`, `last_checked_at` | Table chips |
| `mart_product_summary` | add "cheapest available" list (`lowest_5_available_30d/7d`) next to the existing "cheapest seen" ones | Existing history columns stay |
| `fct_deal_candidates` / alerts | later: verify the few new alert candidates right before emailing, skip if not ACTIVE | Worst failure = emailing a sold deal |
| API | `availability` and `last_checked_at` on listing rows and deals; contract and schemas | Website needs them |
| Website | status chip per row (Available, checked 5 h ago / May be sold / Sold / Not verified); **"Hide sold" on by default**; "availability checked X ago" beside `data_as_of`; Methodology text | Owner's complaint disappears from the first view |

## 5. Pipeline and Terraform
- New CLI command `run-facebook verify` (Fargate, same image and task definition, plus the Apify token already in SSM).
- New Step Functions state `VerifyListings` between `RunFBLegacy` and `RunTransform`, with a Catch that goes on to `RunTransform` (a failed verify must never stop the site build), like `BuildWebsite`. Timeout about 900 s.
- Monitoring: log checked / undetermined counts; warn when more than 30% are undetermined (actor broken or blocked).
- Apify budget: raise the monthly usage limit to cover about $11 more.

## 6. Order of work (one phase at a time, each shows something)
| Phase | What | Size | You see |
|---|---|---|---|
| 0. Measure (no code) | SQL below; a ~300-listing calibration run in the Apify console (about $0.10) | S | How big the problem is, sold rate by listing age, the actor's real price |
| 1. Foundation | Alembic table, `run-facebook verify`, `listing_availability`, B1 pattern, Step Functions state | M | Statuses in the database; owner can query them |
| 1b. Baseline sweep (optional) | one-off check of all about 20,500 current listings (about $6) | S | Existing junk labelled at once |
| 2. Serving + API | top deals, listing columns, cheapest-available, contract | M | API returns availability |
| 3. Website | chips, Hide sold, text | M | The visible fix |
| 4. Extras | pre-alert verify, age rule from calibration, "typically sells in N days" per model and city (time to sell from checks) | S each | Alerts clean; unique SEO content |

## 7. Phase 0 queries (read-only, Query Editor)
```sql
-- A. size of the free text signal
select count(*) filter (where lower(title || ' ' || coalesce(description,'')) ~ '\y(sold|pending|no longer available|sold ppu)\y') as text_sold, count(*) as total
from transformed.dim_classified_listings;

-- B. calibration sample: 75 listings per age bucket (paste the ids into the actor's listingIds)
with b as (
  select fb_listing_id, listing_url, listed_at,
         case when current_date - listed_at::date <= 2 then '0-2' when current_date - listed_at::date <= 7 then '3-7'
              when current_date - listed_at::date <= 14 then '8-14' else '15-30' end as age_bucket
  from transformed.benchmark_listings where listed_at >= now() - interval '30 days'),
r as (select *, row_number() over (partition by age_bucket order by random()) as rn from b)
select age_bucket, fb_listing_id, listing_url from r where rn <= 75 order by 1;
```
Then read the actor's results by bucket: share of SOLD, REMOVED/INACTIVE, UNDETERMINED. That curve sets the "may be sold after N days" rule and the check cadence.

## 8. Risks
- Facebook changes break the actor: keep `fetch_statuses` swappable; alarm on high UNDETERMINED share.
- Cost drift: hard cap per run, owner-set monthly ceiling.
- Partial coverage: unchecked listings stay "unverified"; the UI never claims more than it knows.
- Terms of service of scraping Facebook: the project already depends on it; this adds a second actor, same exposure.
