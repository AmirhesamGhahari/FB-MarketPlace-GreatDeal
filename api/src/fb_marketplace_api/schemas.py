from __future__ import annotations

from datetime import date, datetime
from typing import Annotated, Generic, TypeVar
from zoneinfo import ZoneInfo

from pydantic import AfterValidator, BaseModel

T = TypeVar("T")

TORONTO = ZoneInfo("America/Toronto")
TorontoDatetime = Annotated[datetime, AfterValidator(lambda value: value.astimezone(TORONTO))]


class Envelope(BaseModel, Generic[T]):
    data_as_of: TorontoDatetime
    data: T


class MarketInfo(BaseModel):
    """GET /v1/markets: one city of the site."""

    market_key: str
    display_name: str
    province: str
    center_lat: float
    center_lon: float
    radius_km: int
    products_with_enough_data: list[str]  # slugs whose page the website builds for this city


class LowestDeal(BaseModel):
    listing_id: str
    url: str
    price: float


class ProductSummary(BaseModel):
    """GET /v1/products/{slug}: flat, all mart_product_summary columns except updated_at."""

    slug: str
    market_key: str
    display_name: str
    category_key: str
    as_of_date: date
    has_enough_data: bool  # at least 10 listings in the last 30 days in this city
    listings_30d: int | None
    avg_price_30d: float | None
    listings_7d: int | None
    avg_price_7d: float | None
    deal8_listings_30d: int | None
    deal8_avg_price_30d: float | None
    deal8_listings_7d: int | None
    deal8_avg_price_7d: float | None
    cutoff_price_cheapest_25pct_30d: float | None
    cutoff_price_cheapest_25pct_7d: float | None
    lowest_5_deals_30d: list[LowestDeal] | None
    lowest_5_deals_7d: list[LowestDeal] | None
    deal8_lowest_5_deals_30d: list[LowestDeal] | None
    deal8_lowest_5_deals_7d: list[LowestDeal] | None


class SeriesPoint(BaseModel):
    """One day of chart data (a row of mart_product_daily)."""

    stat_date: date
    listings_1d: int | None
    avg_price_1d: float | None
    avg_price_3d: float | None
    avg_price_7d: float | None
    avg_price_30d: float | None
    deal8_listings_1d: int | None
    deal8_avg_price_7d: float | None
    deal8_avg_price_30d: float | None
    lowest_3_deals_7d: list[LowestDeal] | None
    cutoff_price_cheapest_25pct_30d: float | None
    cutoff_price_cheapest_25pct_7d: float | None
    lowest_5_avg_1d: float | None  # average price of the up to 5 cheapest listings posted that day
    lowest_5_deals_1d: list[LowestDeal] | None  # the up to 5 cheapest listings posted that day
    cutoff_price_cheapest_25pct_1d: float | None  # cheapest-25% price of that day's own listings (null below 10 listings)


class ProductSeries(BaseModel):
    """GET /v1/products/{slug}/series: up to 60 days, oldest first."""

    slug: str
    market_key: str
    series: list[SeriesPoint]


class ListingRow(BaseModel):
    """One listing of a product page (a row of mart_product_listings, without slug and updated_at)."""

    market_key: str  # the city the listing belongs to (same for every row of one response)
    fb_listing_id: str
    listing_url: str | None
    title: str | None
    price: float
    condition: str | None
    storage_gb: int | None
    color: str | None
    location_city: str | None
    listed_at: TorontoDatetime
    days_ago: int
    avg_price_30d: float | None
    avg_price_7d: float | None
    price_diff_30d: float | None
    price_diff_7d: float | None


class Pagination(BaseModel):
    page: int
    page_size: int
    total_items: int
    total_pages: int


class PagedEnvelope(Envelope[T], Generic[T]):
    """Envelope for paginated lists: the usual data_as_of and data, plus a pagination block."""

    pagination: Pagination


class CategorySummary(BaseModel):
    """GET /v1/categories: one category of the product catalog."""

    category_key: str
    category_name: str
    brand: str | None
    product_count: int


class CategoryProductCard(BaseModel):
    """One product card on a category page (headline stats from mart_product_summary; null if no data yet)."""

    slug: str
    display_name: str
    has_enough_data: bool
    listings_30d: int | None
    avg_price_30d: float | None
    avg_price_7d: float | None
    cutoff_price_cheapest_25pct_30d: float | None


class CategoryProducts(BaseModel):
    """GET /v1/categories/{category_key}/products."""

    category_key: str
    category_name: str
    market_key: str
    products: list[CategoryProductCard]


class DealRow(BaseModel):
    """One top deal (a row of mart_top_deals)."""

    deal_rank: int
    fb_listing_id: str
    title: str | None
    price: float
    listing_url: str | None
    location_city: str | None
    listed_at: TorontoDatetime
    condition: str | None
    avg_price_30d: float | None
    price_diff_30d: float | None
    cutoff_price_cheapest_25pct_30d: float | None


class ProductDeals(BaseModel):
    """The top deals of one product."""

    slug: str
    market_key: str
    display_name: str
    category_key: str
    deals: list[DealRow]
