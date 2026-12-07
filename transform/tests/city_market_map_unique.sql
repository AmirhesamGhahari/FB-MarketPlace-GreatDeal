-- a city name plus province must map to exactly one market (returns the offending rows; dbt tests here only warn)
select city_key, state_code, count(*) as n
from {{ ref('city_market_map') }}
group by 1, 2
having count(*) > 1
