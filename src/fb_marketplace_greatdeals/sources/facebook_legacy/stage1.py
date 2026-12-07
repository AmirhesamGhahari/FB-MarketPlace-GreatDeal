"""Facebook Marketplace — Stage 1 extract pipeline.

Reads Apify raider-api records and loads them into facebook.fb_listings_raw
using CDC (Change Data Capture) keyed on (category_id, fb_listing_id).

CDC rules per listing:
  - Not in DB            → insert new record (valid_from=now, valid_to=NULL)
  - Exists, no change    → skip
  - Exists, data changed → close old record (valid_to=now), insert new record
"""

from __future__ import annotations

import json
import re
import uuid
from dataclasses import dataclass
from datetime import datetime
from zoneinfo import ZoneInfo
from decimal import Decimal, InvalidOperation
from pathlib import Path
from typing import Optional

from loguru import logger
from sqlalchemy import text
from sqlalchemy.orm import Session

from fb_marketplace_greatdeals.db.engine import SessionLocal
from fb_marketplace_greatdeals.db.models.pipeline_tables import PipelineRun


# ── Result ────────────────────────────────────────────────────────────────────


@dataclass
class PipelineResult:
    run_id: uuid.UUID
    status: str
    total: int = 0
    errors: int = 0
    newly_added: int = 0
    change_added: int = 0
    skipped: int = 0


# ── Field parsing ─────────────────────────────────────────────────────────────


def _parse_price(price_str: Optional[str]) -> Optional[Decimal]:
    if not price_str:
        return None
    try:
        digits = re.sub(r"[^\d.]", "", str(price_str))
        return Decimal(digits) if digits else None
    except InvalidOperation:
        return None


def _parse_listed_at(ms: Optional[int]) -> Optional[datetime]:
    if ms is None:
        return None
    try:
        return datetime.fromtimestamp(ms / 1000, tz=ZoneInfo("America/Toronto"),
  )
    except (OSError, ValueError, OverflowError):
        return None


def _parse_fetched_at(iso_str: Optional[str]) -> Optional[datetime]:
    if not iso_str:
        return None
    try:
        return datetime.fromisoformat(iso_str.replace("Z", "+00:00")).astimezone(ZoneInfo("America/Toronto"))
    except ValueError:
        return None


# ── CDC helpers ───────────────────────────────────────────────────────────────


_CDC_FIELDS = ("price", "is_sold", "title", "description", "location_city", "location_state")


def _load_current_state(session: Session, category_id: uuid.UUID) -> dict[str, dict]:
    rows = session.execute(
        text("""
            SELECT fb_listing_id, price, is_sold, title, description, location_city, location_state
            FROM facebook.fb_listings_raw
            WHERE category_id = :category_id AND valid_to IS NULL
        """),
        {"category_id": str(category_id)},
    ).mappings().all()
    return {row["fb_listing_id"]: dict(row) for row in rows}


def _has_changed(existing: dict, params: dict) -> bool:
    for field in _CDC_FIELDS:
        if existing.get(field) != params.get(field):
            return True
    return False


# ── SQL statements ────────────────────────────────────────────────────────────


_INSERT_SQL = text("""
    INSERT INTO facebook.fb_listings_raw (
        category_id, category_key, pipeline_run_id, fb_listing_id, listing_url, seller_profile_id,
        title, description, price, currency,
        location_city, location_state,
        image_urls, is_sold, listed_at, scraped_at,
        search_query, fb_condition, delivery_types, is_highly_rated_seller, original_price,
        raw_payload, search_market_key, valid_from, valid_to
    ) VALUES (
        :category_id, :category_key, :pipeline_run_id, :fb_listing_id, :listing_url, :seller_profile_id,
        :title, :description, :price, :currency,
        :location_city, :location_state,
        CAST(:image_urls AS JSONB), :is_sold, :listed_at, :scraped_at,
        :search_query, :fb_condition, CAST(:delivery_types AS JSONB), :is_highly_rated_seller, :original_price,
        CAST(:raw_payload AS JSONB), :search_market_key, now(), NULL
    )
""")

_CLOSE_CURRENT_SQL = text("""
    UPDATE facebook.fb_listings_raw
    SET valid_to = now()
    WHERE category_id = :category_id AND fb_listing_id = :fb_listing_id AND valid_to IS NULL
""")


def _build_params(
    record: dict, run_id: uuid.UUID, category_id: uuid.UUID, category_key: str, market_key: Optional[str] = None
) -> dict:
    price = record.get("price") or {}
    location = record.get("location") or {}
    extra = record.get("extraListingData") or {}

    # Collect all image URLs; primary first, then extras
    extra_images: list = extra.get("images") or []
    primary = record.get("primaryImage")
    if primary and primary not in extra_images:
        all_images = [primary] + extra_images
    else:
        all_images = extra_images or ([primary] if primary else [])

    # Structured condition from FB attribute_data (e.g. "used_like_new", "new")
    fb_condition = None
    for attr in (extra.get("attribute_data") or []):
        if attr.get("attribute_name") == "Condition":
            fb_condition = attr.get("value")
            break

    # Seller trust badge ("Highly rated on Marketplace")
    badges = extra.get("commerce_badges_info") or {}
    is_highly_rated = badges.get("source_summary") is not None

    # Strikethrough (was) price — present when seller has marked down from a higher price
    strikethrough = record.get("strikethroughPrice") or {}
    original_price = _parse_price(strikethrough.get("amount"))

    return {
        "category_id": str(category_id),
        "category_key": category_key,
        "pipeline_run_id": str(run_id),
        "fb_listing_id": record.get("listingId") or record.get("id"),
        "listing_url": record["url"],
        "seller_profile_id": None,
        "title": record.get("title"),
        "description": extra.get("description"),
        "price": _parse_price(price.get("formatted")),
        "currency": price.get("currency"),
        "location_city": location.get("city"),
        "location_state": location.get("state"),
        "image_urls": json.dumps(all_images),
        "is_sold": bool(record.get("isSold", False)),
        "listed_at": _parse_listed_at(record.get("listing_date_ms")),
        "scraped_at": _parse_fetched_at(record.get("_fetchedAt")),
        "search_query": record.get("searchQuery"),
        "fb_condition": fb_condition,
        "delivery_types": json.dumps(record.get("deliveryTypes") or []),
        "is_highly_rated_seller": is_highly_rated,
        "original_price": original_price,
        "raw_payload": json.dumps(record),
        # Which city's search found the listing (audit only; the listing's own location decides its city in dbt)
        "search_market_key": market_key,
    }


# ── Pipeline run helpers ──────────────────────────────────────────────────────


def _create_run(
    session: Session,
    source: str,
    category_key: str,
    category_id: uuid.UUID,
    mode: str,
    market_key: Optional[str] = None,
) -> PipelineRun:
    run = PipelineRun(
        stage="stage1_facebook",
        source=source,
        source_type="facebook_legacy",
        category_key=category_key,
        category_id=category_id,
        mode=mode,
        market_key=market_key,
        status="running",
    )
    session.add(run)
    session.commit()
    session.refresh(run)
    return run


def _finish_run(session: Session, run: PipelineRun, result: PipelineResult) -> None:
    run.status = result.status
    run.finished_at = datetime.now(ZoneInfo("America/Toronto"))
    run.total_records = result.total
    run.error_count = result.errors
    run.newly_added_count = result.newly_added
    run.change_added_count = result.change_added
    run.skipped_count = result.skipped
    session.commit()


# ── Core CDC logic ────────────────────────────────────────────────────────────


def _process_records(
    session: Session,
    db_run: PipelineRun,
    records: list[dict],
    result: PipelineResult,
    category_id: uuid.UUID,
    category_key: str,
    market_key: Optional[str] = None,
) -> None:
    current_state = _load_current_state(session, category_id)
    logger.info(f"[FB Stage 1] {len(current_state)} existing current records in DB for this category")

    for record in records:
        result.total += 1

        listing_id = record.get("listingId") or record.get("id")
        if not listing_id:
            result.errors += 1
            logger.debug(f"Skipping record with no listing ID: {record.get('url')!r}")
            continue

        params = _build_params(record, db_run.id, category_id, category_key, market_key)
        existing = current_state.get(listing_id)

        if existing is None:
            session.execute(_INSERT_SQL, params)
            current_state[listing_id] = params
            result.newly_added += 1

        elif _has_changed(existing, params):
            session.execute(_CLOSE_CURRENT_SQL, {"category_id": str(category_id), "fb_listing_id": listing_id})
            session.execute(_INSERT_SQL, params)
            current_state[listing_id] = params
            result.change_added += 1

        else:
            result.skipped += 1

    session.commit()


# ── Entry points ──────────────────────────────────────────────────────────────


def run(file_path: Path, category_id: uuid.UUID, category_key: str) -> PipelineResult:
    """Run Stage 1 from a saved Apify JSON file (dev / backfill use)."""
    logger.info(f"[FB Stage 1] Starting — source: {file_path.name}")

    with SessionLocal() as session:
        db_run = _create_run(session, file_path.name, category_key, category_id, mode="initial")
        result = PipelineResult(run_id=db_run.id, status="completed")

        try:
            with open(file_path, encoding="utf-8") as fh:
                data = json.load(fh)
            if not isinstance(data, list):
                raise ValueError(f"Expected a JSON array, got {type(data).__name__}")
            records = [r for r in data if isinstance(r, dict)]
            if not records:
                raise ValueError("File contains no readable records")
        except Exception as exc:
            result.status = "failed"
            _finish_run(session, db_run, result)
            logger.error(f"[FB Stage 1] Failed to read file: {exc}")
            return result

        logger.info(f"[FB Stage 1] Loaded {len(records)} records from file")
        _process_records(session, db_run, records, result, category_id, category_key)
        _finish_run(session, db_run, result)

    logger.info(
        f"[FB Stage 1] Done — total={result.total} "
        f"newly_added={result.newly_added} change_added={result.change_added} "
        f"skipped={result.skipped} errors={result.errors}"
    )
    return result


def run_from_records(
    records: list[dict],
    source: str,
    category_id: uuid.UUID,
    category_key: str,
    mode: str = "periodic",
    market_key: Optional[str] = None,
) -> PipelineResult:
    """Run Stage 1 from records returned by ApifyRunner (live run)."""
    logger.info(f"[FB Stage 1] Starting — source: {source} mode: {mode} ({len(records)} records)")

    with SessionLocal() as session:
        db_run = _create_run(session, source, category_key, category_id, mode, market_key)
        result = PipelineResult(run_id=db_run.id, status="completed")
        _process_records(session, db_run, records, result, category_id, category_key, market_key)
        _finish_run(session, db_run, result)

    logger.info(
        f"[FB Stage 1] Done — total={result.total} "
        f"newly_added={result.newly_added} change_added={result.change_added} "
        f"skipped={result.skipped} errors={result.errors}"
    )
    return result
