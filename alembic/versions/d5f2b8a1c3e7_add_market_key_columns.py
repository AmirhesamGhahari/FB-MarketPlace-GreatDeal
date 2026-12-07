"""add market columns for multi-city scraping

Revision ID: d5f2b8a1c3e7
Revises: c4e1a7d92f30
Create Date: 2026-12-07 12:00:00.000000

Both columns are nullable audit fields: which city's Apify search produced a run / a raw listing version.
A listing's own city is decided later in dbt (dim_listing_markets), never from these columns.
Old rows stay NULL, meaning "scraped before multi-city (the Toronto search)".
"""
from typing import Sequence, Union

from alembic import op

revision: str = 'd5f2b8a1c3e7'
down_revision: Union[str, None] = 'c4e1a7d92f30'
branch_labels: Union[str, Sequence[str], None] = None
depends_on: Union[str, Sequence[str], None] = None


def upgrade() -> None:
    op.execute("ALTER TABLE public.pipeline_runs ADD COLUMN IF NOT EXISTS market_key varchar(32)")
    op.execute("ALTER TABLE facebook.fb_listings_raw ADD COLUMN IF NOT EXISTS search_market_key varchar(32)")


def downgrade() -> None:
    op.execute("ALTER TABLE facebook.fb_listings_raw DROP COLUMN IF EXISTS search_market_key")
    op.execute("ALTER TABLE public.pipeline_runs DROP COLUMN IF EXISTS market_key")
