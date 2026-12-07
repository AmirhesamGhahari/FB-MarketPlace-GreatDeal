-- Step 0 baseline for plan_three_cities.md. READ-ONLY (it only creates a temporary view that disappears when you disconnect).
-- Purpose: measure the "far away and foreign listings" problem BEFORE the fix, so Step 1 can prove the change.
-- Run it once, save the output, and keep the file with the results (see the command at the bottom of plan_three_cities.md, Step 0).
-- Aurora may be paused: the first query can take 10 to 15 seconds while it wakes up.

\echo '=== 0. Freshness: when did data last arrive?'
select max(scraped_at) as last_scraped_at, max(listed_at) as newest_listing, count(*) as current_raw_rows
from facebook.fb_listings_raw
where valid_to is null;

\echo '=== 1. Current raw rows by state / province code (is there more than ON?)'
select coalesce(location_state, '(null)') as state_code, count(*) as rows
from facebook.fb_listings_raw
where valid_to is null
group by 1
order by 2 desc;

-- One row per listing that counts in the website numbers (benchmark_listings), with its own coordinates and distance
-- from downtown Toronto (43.6532, -79.3832), using the haversine formula (distance over a sphere, radius 6371 km).
create temp view step0_located as
with cur as (
    select distinct on (fb_listing_id)
        fb_listing_id, location_state, location_city,
        (raw_payload #>> '{extraListingData,location,latitude}')::float8  as lat,
        (raw_payload #>> '{extraListingData,location,longitude}')::float8 as lon
    from facebook.fb_listings_raw
    where valid_to is null
    order by fb_listing_id, id desc
)
select
    b.fb_listing_id, b.product_model, b.price, b.listed_date,
    c.location_state, c.location_city, c.lat, c.lon,
    (c.location_state in ('ON','QC','BC','AB','MB','SK','NS','NB','NL','PE','YT','NT','NU')) as is_canadian_province,
    case when c.lat is not null and c.lon is not null then
        6371 * 2 * asin(sqrt(
            power(sin(radians(c.lat - 43.6532) / 2), 2)
            + cos(radians(43.6532)) * cos(radians(c.lat)) * power(sin(radians(c.lon + 79.3832) / 2), 2)
        ))
    end as km_from_toronto
from transformed.benchmark_listings as b
inner join cur as c on c.fb_listing_id = b.fb_listing_id;

\echo '=== 2. Listings that count in the website numbers, by state / province code'
select coalesce(location_state, '(null)') as state_code, count(*) as listings, round(avg(price)) as avg_price
from step0_located
group by 1
order by 2 desc;

\echo '=== 3. Top 30 cities in the website numbers'
select coalesce(location_city, '(null)') as city, coalesce(location_state, '(null)') as state_code, count(*) as listings
from step0_located
group by 1, 2
order by 3 desc
limit 30;

\echo '=== 4. How many have their own coordinates? (the city rule in Step 1 relies on them)'
select count(*) as listings, count(*) filter (where lat is not null) as with_coordinates,
       round(100.0 * count(*) filter (where lat is not null) / nullif(count(*), 0), 1) as pct_with_coordinates
from step0_located;

\echo '=== 5. Distance from downtown Toronto (this is the "listings far from Toronto" problem, measured)'
select
    case
        when km_from_toronto is null then '9. no coordinates'
        when km_from_toronto <= 30  then '1. 0-30 km'
        when km_from_toronto <= 50  then '2. 30-50 km'
        when km_from_toronto <= 70  then '3. 50-70 km  (inside the planned 70 km radius up to here)'
        when km_from_toronto <= 100 then '4. 70-100 km (inside today''s 100 km search, outside the plan)'
        when km_from_toronto <= 300 then '5. 100-300 km'
        else '6. over 300 km'
    end as distance_band,
    count(*) as listings,
    count(*) filter (where is_canadian_province) as in_canadian_province,
    round(avg(price)) as avg_price
from step0_located
group by 1
order by 1;

\echo '=== 6. Effect on the numbers: all listings vs only Canadian listings within 70 km of Toronto'
select product_model, 'all listings' as scope, count(*) as listings, round(avg(price)) as avg_price,
       round((percentile_cont(0.25) within group (order by price))::numeric) as p25_cutoff, min(price) as cheapest
from step0_located
where product_model in ('iPhone 16 Pro Max', 'iPhone 17 Pro Max', 'MacBook Air M3')
  and listed_date >= current_date - 30
group by 1
union all
select product_model, 'Canada, within 70 km', count(*), round(avg(price)),
       round((percentile_cont(0.25) within group (order by price))::numeric), min(price)
from step0_located
where product_model in ('iPhone 16 Pro Max', 'iPhone 17 Pro Max', 'MacBook Air M3')
  and listed_date >= current_date - 30
  and is_canadian_province and km_from_toronto <= 70
group by 1
order by 1, 2;

\echo '=== 7. How does the scraper behave per mode? (answers the duplicate-memory question)'
select mode, count(*) as runs, sum(total_records) as returned, sum(newly_added_count) as new_rows,
       sum(change_added_count) as changed, sum(skipped_count) as skipped
from public.pipeline_runs
where stage = 'stage1_facebook'
group by 1;

\echo '=== 8. Runs per day, last 7 days (how often does it really run, and with how many records?)'
select started_at::date as day, count(*) as runs, sum(total_records) as returned, sum(newly_added_count) as new_rows,
       count(*) filter (where status <> 'completed') as not_completed
from public.pipeline_runs
where stage = 'stage1_facebook' and started_at > now() - interval '7 days'
group by 1
order by 1 desc;

\echo '=== 9. Rollout checks from api_front_end.md 13.2 / 13.5 (expect: 69 products, max deal_rank 25)'
select (select count(*) from serving.dim_products) as products_in_catalog,
       (select max(deal_rank) from serving.mart_top_deals) as max_deal_rank,
       (select count(*) from information_schema.columns
         where table_schema = 'serving' and table_name = 'mart_product_daily' and column_name = 'lowest_5_avg_1d') as has_lowest_5_avg_1d_column;
