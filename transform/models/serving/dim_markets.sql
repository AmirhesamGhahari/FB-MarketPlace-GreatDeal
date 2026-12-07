-- The cities of the site (one row per city). The website and API read this to know which cities exist; which products
-- have enough data in a city comes from mart_product_summary.has_enough_data.
select
    m.market_key,
    m.display_name,
    m.province,
    m.center_lat,
    m.center_lon,
    m.radius_km,
    m.site_enabled,
    current_timestamp as updated_at
from {{ ref('markets') }} as m

{{
    config(
        indexes=[
            {'columns': ['market_key'], 'unique': True},
        ]
    )
}}
