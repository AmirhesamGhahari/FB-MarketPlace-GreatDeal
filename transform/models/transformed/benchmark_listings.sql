-- Listings that count toward price benchmarks. Shared by fct_products_daily and the website serving models,
-- so every number is computed from the same set of listings.
with base_listings as (
    select
        l.fb_listing_id,
        l.listing_url,
        l.title,
        l.product_model,
        l.storage_gb,
        l.color,
        l.location_city,
        m.market_key,
        l.listed_at,
        l.listed_at::date as listed_date,
        l.price,
        l.deal_score,
        l.condition,
        l.estimated_market_value
    from {{ ref('dim_classified_listings') }} as l
    -- only listings that belong to one of our cities (within its radius AND in Canada; see dim_listing_markets)
    inner join {{ ref('dim_listing_markets') }} as m on m.fb_listing_id = l.fb_listing_id and m.market_key is not null
    where l.listing_type in ('gaming_console', 'laptop', 'smartphone', 'smartwatch', 'smart_ring', 'tablet', 'earbuds')
        and l.is_relevant_listing is true
        and l.product_model is not null
        and l.listed_at is not null
        and l.listed_at::date >= '{{ var('benchmark_start_date') }}'::date
        and l.price > 0
        {% if var('benchmark_market_filter', none) %}
        -- TEMPORARY (removed in Step 3 of plan_three_cities.md): until the statistics have a city grain, only one city may feed them
        and m.market_key = '{{ var('benchmark_market_filter') }}'
        {% endif %}
        -- listings that can't be compared fairly are kept out of every benchmark
        and l.condition is distinct from 'Poor'
        and not l.has_defect_keyword
),
model_median as (
    select product_model, percentile_cont(0.5) within group (order by price) as median_price
    from base_listings
    group by product_model
)
select b.*
from base_listings as b
inner join model_median as m on m.product_model = b.product_model
where b.price between (0.3 * m.median_price) and (3.0 * m.median_price)

{{
    config(
        materialized='table',
        indexes=[
            {'columns': ['fb_listing_id'], 'unique': True},
            {'columns': ['product_model', 'listed_date']},
        ],
        post_hook='analyze {{ this }}',
    )
}}
