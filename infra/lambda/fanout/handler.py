"""Pipeline dispatcher Lambda — TaskProducer for Step Functions.

Called by the SFN TaskProducer state. Reads DynamoDB to determine the
run mode (initial vs periodic) for each category config, then returns
a task list that SFN uses to drive the RunFBLegacy Map state.

Manual override: pass {"tasks": {"facebook_legacy": [{"config": "iphone", "items": [task, ...]}]}} as SFN input
to bypass DynamoDB lookup and run specific tasks directly (one group per category; each task is
{"command": [...], "state_key": "...", "mode": "..."}).
"""
from __future__ import annotations

import json
import os
import uuid
from datetime import datetime
from zoneinfo import ZoneInfo

import boto3

dynamodb = boto3.client("dynamodb")


def lambda_handler(event, context):
    # Manual override: caller passes {"tasks": {...}} directly in SFN input
    if "tasks" in event:
        return event

    configs: list[str] = json.loads(os.environ["CATEGORY_CONFIGS"])
    # {"iphone": ["toronto", "vancouver", "calgary"], "macbook": ["toronto"], ...} built by Terraform from the
    # `markets:` list in each configs/*.yaml
    rollout: dict[str, list[str]] = json.loads(os.environ["MARKET_ROLLOUT"])
    state_table = os.environ["STATE_TABLE_NAME"]

    # One task per (category, city). State key: "{config}#facebook_legacy#{market}".
    # Before multi-city the key had no city and meant Toronto: it is still read for Toronto so Toronto does not re-backfill.
    pairs = [(c, m) for c in configs for m in rollout.get(c, ["toronto"])]
    lookup_keys = {f"{c}#facebook_legacy#{m}" for c, m in pairs}
    lookup_keys |= {f"{c}#facebook_legacy" for c, m in pairs if m == "toronto"}

    # Batch-read current mode for each key (batch_get_item allows at most 100 keys per call)
    modes: dict[str, str] = {}
    key_list = sorted(lookup_keys)
    for i in range(0, len(key_list), 100):
        chunk = [{"pk": {"S": k}} for k in key_list[i:i + 100]]
        response = dynamodb.batch_get_item(RequestItems={state_table: {"Keys": chunk}})
        for item in response.get("Responses", {}).get(state_table, []):
            modes[item["pk"]["S"]] = item.get("mode", {}).get("S", "initial")

    run_id = str(uuid.uuid4())
    now = datetime.now(ZoneInfo("America/Toronto")).isoformat()

    # One group per category: Step Functions runs groups in parallel but the cities inside a group one after another
    groups: dict[str, list[dict]] = {}
    for config, market in pairs:
        state_key = f"{config}#facebook_legacy#{market}"
        mode = modes.get(state_key)
        if mode is None and market == "toronto":
            mode = modes.get(f"{config}#facebook_legacy")  # pre-multi-city key
        mode = mode or "initial"
        command = [
            "run-facebook", "from-apify", "--config", config, "--market", market,
            "--mode", mode, "--stage", "all",
        ]
        groups.setdefault(config, []).append({
            "command": command,
            "state_key": state_key,
            "mode": mode,
        })
    facebook_legacy_tasks = [{"config": c, "items": items} for c, items in groups.items()]

    return {
        "run": {"id": run_id, "started_at": now},
        "tasks": {"facebook_legacy": facebook_legacy_tasks},
    }
