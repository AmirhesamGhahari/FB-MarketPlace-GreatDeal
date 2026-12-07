-- One row per listing: which city ("market", see seeds/markets.csv) it belongs to.
-- The city is decided from the listing's OWN location, never from the search that found it (Facebook also returns shipping
-- items and nearby foreign listings). Every listing gets a position to test, in this order:
--   1. its own latitude/longitude (from the detailed Apify data in raw_payload), else
--   2. the typical position of its city, learned from other listings of the same city and province that DO have coordinates
--      (median latitude/longitude; needs min_city_centroid_samples listings), else
--   3. a manual city-name lookup (seeds/city_market_map.csv), for cities we have no coordinates for yet.
-- A listing belongs to a city when its position is within the city's radius_km of the city centre AND its province code equals
-- the city's province (so a US town inside the circle, e.g. Blaine WA near Vancouver or Youngstown NY near Toronto, never
-- counts). If several cities qualify, the nearest wins. Everything else has market_key = null and an exclusion_reason, and is
-- left out of every website number. Changing the radius or the city list is a seed edit plus a re-run: no data is rewritten.
with listings as (
    select
        l.fb_listing_id,
        l.location_city,
        l.location_state,
        lower(trim(l.location_city)) as city_key,
        nullif(r.raw_payload #>> '{extraListingData,location,latitude}', '') as lat_text,
        nullif(r.raw_payload #>> '{extraListingData,location,longitude}', '') as lon_text
    from {{ ref('dim_classified_listings') }} as l
    inner join {{ source('facebook', 'fb_listings_raw') }} as r on r.id = l.raw_listing_id
),
located as (
    select
        fb_listing_id,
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
-- where a city typically is, learned from the listings that have coordinates (the median is robust against a few odd points)
city_centroids as (
    select
        city_key,
        location_state,
        percentile_cont(0.5) within group (order by latitude) as latitude,
        percentile_cont(0.5) within group (order by longitude) as longitude
    from located
    where latitude is not null and longitude is not null and city_key is not null and location_state is not null
    group by city_key, location_state
    having count(*) >= {{ var('min_city_centroid_samples') }}
),
points as (
    select
        l.fb_listing_id,
        coalesce(l.latitude, c.latitude) as latitude,
        coalesce(l.longitude, c.longitude) as longitude,
        case
            when l.latitude is not null then 'coordinates'
            when c.latitude is not null then 'city_centroid'
        end as point_source
    from located as l
    left join city_centroids as c on c.city_key = l.city_key and c.location_state = l.location_state
),
candidates as (
    select
        l.fb_listing_id,
        p.point_source,
        m.market_key,
        m.radius_km,
        {{ haversine_km('m.center_lat::float8', 'm.center_lon::float8', 'p.latitude', 'p.longitude') }} as km_from_center
    from located as l
    inner join points as p on p.fb_listing_id = l.fb_listing_id and p.latitude is not null
    cross join {{ ref('markets') }} as m
    where l.location_state = m.province
),
nearest as (
    select distinct on (fb_listing_id)
        fb_listing_id,
        point_source,
        market_key,
        round(km_from_center::numeric, 1) as km_from_center
    from candidates
    where km_from_center <= radius_km
    order by fb_listing_id, km_from_center
)
select
    l.fb_listing_id,
    l.location_city,
    l.location_state,
    l.latitude,
    l.longitude,
    coalesce(n.market_key, cm.market_key) as market_key,
    case
        when n.market_key is not null then n.point_source
        when cm.market_key is not null then 'city_name'
    end as assignment_method,
    n.km_from_center,
    case
        when n.market_key is not null or cm.market_key is not null then null
        when l.location_state is null or l.location_state not in ({{ "'" ~ var('canadian_province_codes') | join("', '") ~ "'" }})
            then 'not_canadian_province'
        when p.latitude is null then 'no_coordinates_unmapped_city'
        else 'outside_radius'
    end as exclusion_reason
from located as l
inner join points as p on p.fb_listing_id = l.fb_listing_id
left join nearest as n on n.fb_listing_id = l.fb_listing_id
-- the manual name map is the last resort: only for listings that have neither coordinates nor a learned city position
left join {{ ref('city_market_map') }} as cm
    on p.latitude is null
    and cm.city_key = l.city_key
    and cm.state_code = l.location_state

{{
    config(
        materialized='table',
        indexes=[
            {'columns': ['fb_listing_id'], 'unique': True},
            {'columns': ['market_key']},
        ],
        post_hook='analyze {{ this }}',
    )
}}
