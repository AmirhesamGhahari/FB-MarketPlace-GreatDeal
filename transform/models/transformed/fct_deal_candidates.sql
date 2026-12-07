with new_listings as (
    select
        l.raw_listing_id,
        l.fb_listing_id,
        l.listing_url,
        l.title,
        l.category_key,
        l.product_model,
        l.price,
        l.deal_score,
        l.estimated_market_value,
        l.price_vs_market_pct,
        l.condition,
        l.has_defect_keyword,
        l.location_city,
        l.listed_at,
        l.scraped_at,
        l.classified_at
    from {{ ref('dim_classified_listings') }} as l
    where l.listing_type in ('gaming_console', 'laptop', 'smartphone', 'smartwatch', 'smart_ring', 'tablet', 'earbuds')
        and l.is_relevant_listing is true
        and l.product_model is not null
        and l.listed_at is not null
        and l.price is not null
    {% if is_incremental() %}
        and not exists (
            select 1 from {{ this }} as t
            where t.fb_listing_id = l.fb_listing_id
                and t.raw_listing_id = l.raw_listing_id
                and t.classified_at >= l.classified_at
        )
    {% endif %}
),
latest_benchmark as (
    select max(stat_date) as max_stat_date
    from {{ ref('fct_products_daily') }}
)
select
    l.raw_listing_id,
    l.fb_listing_id,
    l.listing_url,
    l.title,
    l.category_key,
    l.product_model,
    l.price,
    l.deal_score,
    l.estimated_market_value,
    l.price_vs_market_pct,
    l.condition,
    l.location_city,
    l.listed_at,
    l.scraped_at,
    l.classified_at,
    current_timestamp as evaluated_at,
    m.market_key,
    f.stat_date as benchmark_date,
    f.listings_30d,
    f.cutoff_price_cheapest_25pct_30d,
    coalesce(
        f.listings_30d >= 10 and l.price <= f.cutoff_price_cheapest_25pct_30d,
        false
    ) as hit_cheapest_25pct_30d,
    -- name kept because the notify stage and the stored rows use it; it now means "belongs to the Toronto market"
    -- (within 65 km of Toronto and in Canada, see dim_listing_markets), not the old hard-coded 90 km city list
    coalesce(m.market_key = 'toronto', false) as within_90km_toronto,
    case
        -- first build: skip the existing backlog by listing age. Incremental runs: age of this version
        -- of the listing (when we scraped it), so a price drop on an older listing is still evaluated
        {% if is_incremental() -%}
        when l.scraped_at < current_timestamp - interval '{{ var('candidate_max_age_days', 2) }} days' then 'old_record'
        {%- else -%}
        when l.listed_at < current_timestamp - interval '{{ var('candidate_max_age_days', 2) }} days' then 'old_record'
        {%- endif %}
        when l.condition = 'Poor' then 'poor_condition'
        when l.has_defect_keyword then 'defect_keyword'
        when bl.fb_listing_id is null then 'excluded_from_benchmark'
        when f.stat_date is null then 'no_benchmark'
        when f.listings_30d < 10 then 'insufficient_history'
        when l.price < 0.3 * f.cutoff_price_cheapest_25pct_30d then 'too_cheap'
        when lb.max_stat_date < current_date - 2 then 'stale_benchmark'
    end as skip_reason
from new_listings as l
cross join latest_benchmark as lb
left join {{ ref('benchmark_listings') }} as bl
    on bl.fb_listing_id = l.fb_listing_id
left join {{ ref('dim_listing_markets') }} as m
    on m.fb_listing_id = l.fb_listing_id
-- the benchmark is the one of the listing's own city
left join {{ ref('fct_products_daily') }} as f
    on f.product_model = l.product_model
    and f.market_key = m.market_key
    and f.stat_date = l.listed_at::date - 1

{{
    config(
        materialized='incremental',
        unique_key='fb_listing_id',
        incremental_strategy='delete+insert',
        full_refresh=false,
        on_schema_change='append_new_columns',
        indexes=[
            {'columns': ['fb_listing_id'], 'unique': True},
            {'columns': ['raw_listing_id'], 'unique': True},
            {'columns': ['skip_reason']},
            {'columns': ['product_model', 'listed_at']},
            {'columns': ['category_key', 'listed_at']},
            {'columns': ['evaluated_at']},
        ]
    )
}}
