"""
ADK Tool: get_carbon_intensity
Fetches real-time and forecast carbon intensity for GCP regions.
Primary source: Electricity Maps API. Fallback: GCP Carbon Footprint API.
"""

from __future__ import annotations

import asyncio
import logging
from datetime import datetime, timezone
from typing import Any

import httpx
from google.cloud import bigquery

import config

logger = logging.getLogger(__name__)

# BigQuery client (module-level, reused across calls)
_bq_client: bigquery.Client | None = None


def _get_bq_client() -> bigquery.Client:
    global _bq_client
    if _bq_client is None:
        _bq_client = bigquery.Client(project=config.PROJECT_ID)
    return _bq_client


async def get_carbon_intensity(
    regions: list[str] | None = None,
    forecast_hours: int = 6,
) -> dict[str, Any]:
    """
    Fetch current carbon intensity (gCO2/kWh) and renewable percentage
    for the specified GCP regions. Optionally includes a forecast window.

    Args:
        regions: List of GCP region codes to query. Defaults to all configured green regions.
        forecast_hours: How many hours ahead to fetch forecast data (0–12).

    Returns:
        {
          "regions": {
            "europe-west1": {
              "current_gco2_kwh": 34.2,
              "renewable_pct": 88.1,
              "renewable_flag": true,
              "forecast": [...],
              "best_window": {"run_at": "2026-03-16T14:00:00Z", "gco2_kwh": 18.4},
              "source": "electricity_maps"
            },
            ...
          },
          "greenest_now": "europe-north1",
          "greenest_window": {"region": "europe-west1", "run_at": "...", "gco2_kwh": 18.4},
          "retrieved_at": "2026-03-16T10:35:00Z"
        }
    """
    if not regions:
        regions = config.GREEN_REGIONS

    results: dict[str, Any] = {}
    tasks = [_fetch_region(r, forecast_hours) for r in regions]
    region_data = await asyncio.gather(*tasks, return_exceptions=True)

    for region, data in zip(regions, region_data):
        if isinstance(data, Exception):
            logger.warning("Failed to fetch %s: %s", region, data)
            results[region] = {"error": str(data), "source": "error"}
        else:
            results[region] = data

    # Determine greenest region right now
    valid = {r: d for r, d in results.items() if "error" not in d}
    greenest_now = min(valid, key=lambda r: valid[r].get("current_gco2_kwh", 9999)) if valid else None

    # Determine greenest scheduled window across all forecasts
    greenest_window = _find_greenest_window(valid)

    # Write to BigQuery asynchronously (fire and forget)
    asyncio.create_task(_log_to_bigquery(results))

    return {
        "regions": results,
        "greenest_now": greenest_now,
        "greenest_window": greenest_window,
        "retrieved_at": datetime.now(timezone.utc).isoformat(),
    }


async def _fetch_region(region: str, forecast_hours: int) -> dict[str, Any]:
    """Fetch data for a single region from Electricity Maps."""
    zone = config.REGION_TO_ZONE.get(region)
    if not zone:
        return {
            "current_gco2_kwh": None,
            "renewable_pct": None,
            "renewable_flag": False,
            "source": "unknown_zone",
            "error": f"No Electricity Maps zone mapped for region {region}",
        }

    headers = {"auth-token": config.ELECTRICITY_MAPS_API_KEY}

    async with httpx.AsyncClient(timeout=10.0) as client:
        # Current intensity
        current_resp = await client.get(
            f"{config.ELECTRICITY_MAPS_BASE_URL}/carbon-intensity/latest",
            params={"zone": zone},
            headers=headers,
        )
        current_resp.raise_for_status()
        current_data = current_resp.json()

        intensity = current_data.get("carbonIntensity", 0)
        renewable_pct = _extract_renewable_pct(current_data)

        result: dict[str, Any] = {
            "current_gco2_kwh": round(intensity, 1),
            "renewable_pct": round(renewable_pct, 1) if renewable_pct is not None else None,
            "renewable_flag": renewable_pct is not None and renewable_pct >= config.RENEWABLE_THRESHOLD_PCT,
            "source": "electricity_maps",
            "zone": zone,
        }

        # Forecast
        if forecast_hours > 0:
            try:
                forecast_resp = await client.get(
                    f"{config.ELECTRICITY_MAPS_BASE_URL}/carbon-intensity/forecast",
                    params={"zone": zone},
                    headers=headers,
                )
                forecast_resp.raise_for_status()
                forecast_raw = forecast_resp.json().get("forecast", [])

                # Trim to requested window
                now = datetime.now(timezone.utc)
                forecast = []
                for entry in forecast_raw:
                    entry_dt = datetime.fromisoformat(entry["datetime"].replace("Z", "+00:00"))
                    hours_ahead = (entry_dt - now).total_seconds() / 3600
                    if 0 < hours_ahead <= forecast_hours:
                        forecast.append({
                            "datetime": entry["datetime"],
                            "gco2_kwh": round(entry.get("carbonIntensity", 0), 1),
                            "hours_ahead": round(hours_ahead, 1),
                        })

                result["forecast"] = forecast
                result["best_window"] = (
                    min(forecast, key=lambda x: x["gco2_kwh"])
                    if forecast else None
                )
            except Exception as e:
                logger.warning("Forecast fetch failed for %s: %s", region, e)
                result["forecast"] = []
                result["best_window"] = None

        return result


def _extract_renewable_pct(data: dict) -> float | None:
    """Extract renewable percentage from Electricity Maps power breakdown."""
    breakdown = data.get("powerConsumptionBreakdown", {})
    total = data.get("powerConsumptionTotal", 0)
    if not breakdown or not total:
        return None

    renewable_sources = {"wind", "solar", "hydro", "geothermal", "biomass", "nuclear"}
    renewable_mw = sum(
        breakdown.get(source, 0)
        for source in renewable_sources
        if breakdown.get(source, 0) > 0
    )
    return (renewable_mw / total) * 100 if total > 0 else 0.0


def _find_greenest_window(valid_regions: dict[str, Any]) -> dict | None:
    """Find the lowest-carbon scheduled window across all regions."""
    best: dict | None = None
    for region, data in valid_regions.items():
        window = data.get("best_window")
        if window and (best is None or window["gco2_kwh"] < best["gco2_kwh"]):
            best = {"region": region, **window}
    return best


async def _log_to_bigquery(results: dict[str, Any]) -> None:
    """Write carbon readings to BigQuery (fire-and-forget)."""
    try:
        rows = []
        now = datetime.now(timezone.utc).isoformat()
        for region, data in results.items():
            if "error" in data:
                continue
            rows.append({
                "recorded_at": now,
                "region": region,
                "grid_zone": data.get("zone", "unknown"),
                "carbon_intensity": data.get("current_gco2_kwh", 0),
                "renewable_pct": data.get("renewable_pct"),
                "renewable_flag": data.get("renewable_flag", False),
                "fossil_fuel_pct": None,
                "data_source": data.get("source", "electricity_maps"),
                "forecast_horizon_h": None,
            })

        if rows:
            table_id = f"{config.PROJECT_ID}.{config.BIGQUERY_DATASET}.{config.CARBON_TABLE}"
            client = _get_bq_client()
            errors = client.insert_rows_json(table_id, rows)
            if errors:
                logger.warning("BigQuery insert errors: %s", errors)
    except Exception as e:
        logger.warning("BigQuery logging failed (non-fatal): %s", e)
