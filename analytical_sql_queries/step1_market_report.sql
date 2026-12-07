-- Step 1 report for plan_three_cities.md. READ-ONLY. Run AFTER `dbt run --select dim_listing_markets` (see plan Step 1).
-- It shows which listings belong to which city, which were left out and why, and what that does to one product.

\echo '=== 1. All current listings: by city and reason'
select coalesce(market_key, '(none)') as market, coalesce(assignment_method, '-') as method,
       coalesce(exclusion_reason, '-') as excluded_because, count(*) as listings
from transformed.dim_listing_markets
group by 1, 2, 3
order by 4 desc;

\echo '=== 2. Only listings the website could use (relevant, known model): by city and reason'
select coalesce(m.market_key, '(none)') as market, coalesce(m.exclusion_reason, '-') as excluded_because, count(*) as listings
from transformed.dim_listing_markets as m
inner join transformed.dim_classified_listings as l on l.fb_listing_id = m.fb_listing_id
where l.is_relevant_listing is true and l.product_model is not null
group by 1, 2
order by 3 desc;

\echo '=== 3. Excluded cities with the most listings (add real cities to seeds/city_market_map.csv or change the radius if you disagree)'
select coalesce(location_city, '(null)') as city, coalesce(location_state, '(null)') as state_code, exclusion_reason, count(*) as listings
from transformed.dim_listing_markets
where market_key is null
group by 1, 2, 3
order by 4 desc
limit 40;

\echo '=== 4. Distance from the city centre of the listings that were kept (should end at or below the city radius, 65)'
select market_key, count(*) as listings, round(avg(km_from_center), 1) as avg_km, max(km_from_center) as max_km
from transformed.dim_listing_markets
where assignment_method = 'coordinates'
group by 1;

\echo '=== 5. Impact on iPhone 16 Pro Max, last 30 days: all relevant listings vs the ones kept'
select case when m.market_key is null then 'left out' else 'kept (' || m.market_key || ')' end as scope,
       count(*) as listings, round(avg(l.price)) as avg_price,
       round((percentile_cont(0.25) within group (order by l.price))::numeric) as p25_cutoff, min(l.price) as cheapest
from transformed.dim_classified_listings as l
inner join transformed.dim_listing_markets as m on m.fb_listing_id = l.fb_listing_id
where l.product_model = 'iPhone 16 Pro Max' and l.is_relevant_listing is true and l.price > 0
  and l.listed_at >= now() - interval '30 days'
group by 1
order by 1;
