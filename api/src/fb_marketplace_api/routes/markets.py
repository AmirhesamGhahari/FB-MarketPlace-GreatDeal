from __future__ import annotations

from typing import Annotated

from fastapi import APIRouter, Depends

from fb_marketplace_api.errors import ApiError
from fb_marketplace_api.repository import Repository, get_repository
from fb_marketplace_api.schemas import Envelope, MarketInfo

router = APIRouter(prefix="/v1")


@router.get("/markets", response_model=Envelope[list[MarketInfo]])
def get_markets(
    repo: Annotated[Repository, Depends(get_repository)],
) -> Envelope[list[MarketInfo]]:
    """The cities the website shows (site_enabled), each with the product slugs that have enough data there."""
    result = repo.get_markets()
    if result is None:
        raise ApiError(503, "database_unavailable", "No markets are available.")
    return Envelope(
        data_as_of=result["data_as_of"],
        data=[MarketInfo.model_validate(row) for row in result["rows"]],
    )
