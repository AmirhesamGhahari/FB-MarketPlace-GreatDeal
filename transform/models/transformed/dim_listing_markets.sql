-- One row per listing: which city ("market", see seeds/markets.csv) it belongs to. The rule has two parts:
--   1. The listing HAS coordinates (from the detailed Apify data in raw_payload): it belongs to a city when it is within that
--      city's radius_km of the city centre AND its province code equals the city's province (so a US town inside the circle,
--      e.g. Blaine WA near Vancouver, never counts). If several cities qualify, the nearest wins.
--   2. The listing has NO coordinates: it belongs to a city when its city name and province code are in seeds/city_market_map.csv,
--      the list of towns we know are within the radius. A town missing from that list is excluded until someone adds it
--      (the report in analytical_sql_queries/step1_market_report.sql shows which towns to add).
-- The city is decided from the listing's OWN location, never from the search that found it. Everything else has
-- market_key = null and an exclusion_reason, and is left out of every website number.
-- Incremental: only listings that are new, or whose current version / classification changed since they were stored, are
-- evaluated again (unchanged ones keep their row, and their big raw_payload is not even read). It does NOT notice a change of
-- the RULES: if you edit seeds/markets.csv (radius, province, centre), add towns to seeds/city_market_map.csv, change the
-- province-code list in dbt_project.yml or change this SQL, drop transformed.dim_listing_markets by hand; the next scheduled
-- dbt run rebuilds it in full.
with changed as (
    select c.*
    from {{ ref('dim_classified_listings') }} as c
    {% if is_incremental() %}
    where not exists (
        select 1
        from {{ this }} as t
        where t.fb_listing_id = c.fb_listing_id
            and t.raw_listing_id = c.raw_listing_id
            and t.classified_at is not distinct from c.classified_at
    )
    {% endif %}
),
listings as (
    select
        l.fb_listing_id,
        l.raw_listing_id,
        l.classified_at,
        l.location_city,
        l.location_state,
        lower(trim(l.location_city)) as city_key,
        nullif(r.raw_payload #>> '{extraListingData,location,latitude}', '') as lat_text,
        nullif(r.raw_payload #>> '{extraListingData,location,longitude}', '') as lon_text
    from changed as l
    inner join {{ source('facebook', 'fb_listings_raw') }} as r on r.id = l.raw_listing_id
),
located as (
    select
        fb_listing_id,
        raw_listing_id,
        classified_at,
        location_city,
        location_state,
        city_key,
        case when lat_text ~ '^-?[0-9]+(\.[0-9]+)?$' and lon_text ~ '^-?[0-9]+(\.[0-9]+)?$'
                  and lat_text::float8 between -90 and 90 and lon_text::float8 between -180 and 180
             then lat_text::float8 end as latitude,
        case when lat_text ~ '^-?[0-9]+(\.[0-9]+)?$' and lon_text ~ '^-?[0-9]+(\.[0-9]+)?$'
                  and lat_text::float8 between -90 and 90 and lon_text::float8 between -180 and 180
             then lon_text::float8 end as longitude
    from listings
),
candidates as (
    select
        l.fb_listing_id,
        m.market_key,
        m.radius_km,
        {{ haversine_km('m.center_lat::float8', 'm.center_lon::float8', 'l.latitude', 'l.longitude') }} as km_from_center
    from located as l
    cross join {{ ref('markets') }} as m
    where l.latitude is not null
        and l.longitude is not null
        and l.location_state = m.province
),
nearest as (
    select distinct on (fb_listing_id)
        fb_listing_id,
        market_key,
        round(km_from_center::numeric, 1) as km_from_center
    from candidates
    where km_from_center <= radius_km
    order by fb_listing_id, km_from_center
)
select
    l.fb_listing_id,
    l.raw_listing_id,
    l.classified_at,
    l.location_city,
    l.location_state,
    l.latitude,
    l.longitude,
    coalesce(n.market_key, cm.market_key) as market_key,
    case
        when n.market_key is not null then 'coordinates'
        when cm.market_key is not null then 'city_name'
    end as assignment_method,
    n.km_from_center,
    case
        when n.market_key is not null or cm.market_key is not null then null
        when l.location_state is null or l.location_state not in ({{ "'" ~ var('canadian_province_codes') | join("', '") ~ "'" }})
            then 'not_canadian_province'
        when l.latitude is null then 'no_coordinates_unmapped_city'
        else 'outside_radius'
    end as exclusion_reason
from located as l
left join nearest as n on n.fb_listing_id = l.fb_listing_id
-- the city-name list is used only for listings without coordinates (coordinates always win)
left join {{ ref('city_market_map') }} as cm
    on l.latitude is null
    and cm.city_key = l.city_key
    and cm.state_code = l.location_state

{{
    config(
        materialized='incremental',
        unique_key='fb_listing_id',
        incremental_strategy='delete+insert',
        on_schema_change='append_new_columns',
        indexes=[
            {'columns': ['fb_listing_id'], 'unique': True},
            {'columns': ['market_key']},
        ],
        post_hook='analyze {{ this }}',
    )
}}
