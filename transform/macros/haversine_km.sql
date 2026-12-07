{#
    Distance in kilometres between two points on the earth (the "haversine" formula: distance along the surface of a sphere
    of radius 6371 km). Arguments are SQL expressions holding latitude and longitude in degrees. `least(1.0, ...)` guards
    against a rounding error that could push the square root slightly above 1 and make asin() fail.
#}
{% macro haversine_km(lat1, lon1, lat2, lon2) -%}
    (6371.0 * 2 * asin(least(1.0, sqrt(
        power(sin(radians(({{ lat2 }}) - ({{ lat1 }})) / 2), 2)
        + cos(radians({{ lat1 }})) * cos(radians({{ lat2 }})) * power(sin(radians(({{ lon2 }}) - ({{ lon1 }})) / 2), 2)
    ))))
{%- endmacro %}
