"""Blizzard Battle.net Game Data API poller for World of Warcraft: Forever.

Polls Blizzard's official dynamic-forever-{region} ruleset auction house and
commodities endpoints using OAuth 2.0 client credentials, aggregates lowest
unit buyout and total quantity per item_id, and merges snapshots directly into
ForeverAH's SQLite database alongside live player scans.
"""

from __future__ import annotations

import json
import logging
import os
import threading
import time
from email.utils import parsedate_to_datetime
from typing import Any, Callable, Dict, List, Optional, Tuple

import requests

log = logging.getLogger("foreverah.blizzard")

DEFAULT_RULESET_IDS = [1]

# Official WoW: Forever Blizzard API Auction House ID -> (Ruleset, Faction)
# Blizzard returns all house IDs (110-125) under ruleset 1's index, so we poll each unique ah_id once.
FOREVER_HOUSE_SPECS: Dict[int, Tuple[str, str]] = {
    110: ("PvP", "Alliance"),
    111: ("Normal", "Alliance"),
    112: ("Hardcore", "Alliance"),
    113: ("PvP", "Horde"),
    114: ("Normal", "Horde"),
    115: ("Hardcore", "Horde"),
    116: ("PvP", "Neutral"),
    117: ("Normal", "Neutral"),
    118: ("Hardcore", "Neutral"),
    119: ("Roleplay", "Alliance"),
    120: ("Roleplay", "Horde"),
    121: ("Roleplay", "Neutral"),
    123: ("RoleplayPvP", "Alliance"),
    124: ("RoleplayPvP", "Horde"),
    125: ("RoleplayPvP", "Neutral"),
}


class BlizzardForeverPoller:
    """Background poller that syncs WoW: Forever AH data from Blizzard's official API."""

    def __init__(
        self,
        insert_snapshot_fn: Callable[[str, int, List[Tuple[int, int, int, Optional[str]]]], Tuple[int, int]],
        client_id: Optional[str] = None,
        client_secret: Optional[str] = None,
        region: str = "us",
        poll_minutes: int = 30,
        ruleset_ids: Optional[List[int]] = None,
        house_map: Optional[Dict[str, str]] = None,
        session: Optional[requests.Session] = None,
    ) -> None:
        self.insert_snapshot_fn = insert_snapshot_fn
        self.client_id = (client_id or "").strip()
        self.client_secret = (client_secret or "").strip()
        self.region = (region or "us").strip().lower()
        self.poll_seconds = max(300, int(poll_minutes) * 60)
        self.ruleset_ids = ruleset_ids or list(DEFAULT_RULESET_IDS)
        # Optional mapping of "<ah_id>" (or "<ruleset_id>:<ah_id>") -> ForeverAH market name (e.g. "Nightslayer-Horde")
        self.house_map: Dict[str, str] = dict(house_map or {})
        self.session = session or requests.Session()

        self._token: Optional[str] = None
        self._token_expires_at: float = 0.0
        self._last_modified: Dict[str, str] = {}

        self._stop_event = threading.Event()
        self._thread: Optional[threading.Thread] = None
        self._lock = threading.Lock()

        self.last_poll_ts: int = 0
        self.last_status: str = "disabled" if not self.enabled else "idle"
        self.last_error: Optional[str] = None
        self.last_markets_updated: Dict[str, int] = {}
        self.discovered_houses: List[Dict[str, Any]] = []

    @property
    def enabled(self) -> bool:
        return bool(self.client_id and self.client_secret)

    @property
    def namespace(self) -> str:
        return f"dynamic-forever-{self.region}"

    @property
    def api_host(self) -> str:
        return f"https://{self.region}.api.blizzard.com"

    @classmethod
    def from_env(
        cls,
        insert_snapshot_fn: Callable[[str, int, List[Tuple[int, int, int, Optional[str]]]], Tuple[int, int]],
    ) -> "BlizzardForeverPoller":
        raw_rulesets = os.environ.get("BLIZZARD_RULESET_IDS", "").strip()
        ruleset_ids = DEFAULT_RULESET_IDS
        if raw_rulesets:
            parsed = [int(x.strip()) for x in raw_rulesets.split(",") if x.strip().isdigit()]
            if parsed:
                ruleset_ids = parsed

        raw_map = os.environ.get("BLIZZARD_HOUSE_MAP", "").strip()
        house_map: Dict[str, str] = {}
        if raw_map:
            try:
                loaded = json.loads(raw_map)
                if isinstance(loaded, dict):
                    house_map = {str(k): str(v) for k, v in loaded.items()}
            except Exception as exc:
                log.warning("Invalid BLIZZARD_HOUSE_MAP JSON: %s", exc)

        poll_minutes = int(os.environ.get("BLIZZARD_POLL_MINUTES", "30"))
        return cls(
            insert_snapshot_fn=insert_snapshot_fn,
            client_id=os.environ.get("BLIZZARD_CLIENT_ID"),
            client_secret=os.environ.get("BLIZZARD_CLIENT_SECRET"),
            region=os.environ.get("BLIZZARD_REGION", "us"),
            poll_minutes=poll_minutes,
            ruleset_ids=ruleset_ids,
            house_map=house_map,
        )

    def get_status(self) -> Dict[str, Any]:
        with self._lock:
            return {
                "enabled": self.enabled,
                "region": self.region,
                "namespace": self.namespace,
                "poll_minutes": self.poll_seconds // 60,
                "last_poll_ts": self.last_poll_ts,
                "last_status": self.last_status,
                "last_error": self.last_error,
                "markets_updated": dict(self.last_markets_updated),
                "discovered_houses": list(self.discovered_houses),
            }

    def get_access_token(self) -> str:
        now = time.time()
        if self._token and now < (self._token_expires_at - 60):
            return self._token

        resp = self.session.post(
            "https://oauth.battle.net/token",
            data={"grant_type": "client_credentials"},
            auth=(self.client_id, self.client_secret),
            timeout=20,
        )
        resp.raise_for_status()
        payload = resp.json()
        token = payload.get("access_token")
        if not token:
            raise RuntimeError("Battle.net OAuth response missing access_token")
        expires_in = int(payload.get("expires_in", 3600))
        self._token = str(token)
        self._token_expires_at = now + expires_in
        return self._token

    def _auth_headers(self, cache_key: Optional[str] = None) -> Dict[str, str]:
        headers = {
            "Authorization": f"Bearer {self.get_access_token()}",
            "Accept-Encoding": "gzip",
        }
        if cache_key and cache_key in self._last_modified:
            headers["If-Modified-Since"] = self._last_modified[cache_key]
        return headers

    def discover_houses(self) -> List[Dict[str, Any]]:
        """Queries Blizzard's WoW: Forever ruleset auction index and deduplicates by ah_id."""
        found: List[Dict[str, Any]] = []
        seen_ah_ids: set[int] = set()

        for ruleset_id in self.ruleset_ids:
            url = f"{self.api_host}/data/wow/ruleset/{ruleset_id}/auctions/"
            try:
                resp = self.session.get(
                    url,
                    params={"namespace": self.namespace, "locale": "en_US"},
                    headers=self._auth_headers(),
                    timeout=20,
                )
                if resp.status_code == 404:
                    continue
                resp.raise_for_status()
                data = resp.json()
            except Exception as exc:
                log.debug("Ruleset %d lookup skipped (%s)", ruleset_id, exc)
                continue

            houses = data.get("auctions") or data.get("auction_houses") or data.get("houses") or []
            for h in houses:
                if not isinstance(h, dict):
                    continue
                ah_id = h.get("id")
                if ah_id is None:
                    href = (h.get("key") or {}).get("href") or h.get("href") or ""
                    parts = [p for p in href.split("?")[0].rstrip("/").split("/") if p]
                    if parts and parts[-1].isdigit():
                        ah_id = int(parts[-1])
                if ah_id is None:
                    continue
                ah_id = int(ah_id)
                if ah_id in seen_ah_ids:
                    continue
                seen_ah_ids.add(ah_id)

                name = h.get("name")
                if isinstance(name, dict):
                    name = name.get("en_US") or next(iter(name.values()), None)
                found.append(
                    {
                        "ruleset_id": ruleset_id,
                        "ah_id": ah_id,
                        "name": str(name) if name else f"House-{ah_id}",
                        "market": self.resolve_market_name(ruleset_id, ah_id, name),
                    }
                )

        # Include any explicit house_map entries not returned by the index
        for key, market_name in self.house_map.items():
            if ":" in key:
                r_str, a_str = key.split(":", 1)
                if r_str.isdigit() and a_str.isdigit():
                    ah_id = int(a_str)
                    if ah_id not in seen_ah_ids:
                        seen_ah_ids.add(ah_id)
                        found.append(
                            {
                                "ruleset_id": int(r_str),
                                "ah_id": ah_id,
                                "name": market_name,
                                "market": market_name,
                            }
                        )

        return found

    def resolve_market_name(self, ruleset_id: int, ah_id: int, raw_name: Optional[str] = None) -> str:
        specific = f"{ruleset_id}:{ah_id}"
        if specific in self.house_map:
            return self.house_map[specific]
        if str(ah_id) in self.house_map:
            return self.house_map[str(ah_id)]
        if ah_id in FOREVER_HOUSE_SPECS:
            ruleset_name, faction = FOREVER_HOUSE_SPECS[ah_id]
            return f"{self.region.upper()}-{ruleset_name}-{faction}"
        if raw_name:
            cleaned = "".join(ch for ch in str(raw_name) if ch.isalnum() or ch in ("-", "_"))
            if cleaned:
                return f"{self.region.upper()}-{cleaned}-AH{ah_id}"
        return f"{self.region.upper()}-Ruleset{ruleset_id}-AH{ah_id}"

    @staticmethod
    def aggregate_blizzard_listings(
        auctions: List[Dict[str, Any]],
        commodities: Optional[List[Dict[str, Any]]] = None,
    ) -> List[Tuple[int, int, int, Optional[str]]]:
        """Computes lowest unit buyout price and total quantity per item_id across listings."""
        agg: Dict[int, List[int]] = {}  # item_id -> [min_unit_price, total_qty]

        def _ingest(entries: Optional[List[Dict[str, Any]]]) -> None:
            if not entries:
                return
            for entry in entries:
                if not isinstance(entry, dict):
                    continue
                item_obj = entry.get("item")
                item_id = item_obj.get("id") if isinstance(item_obj, dict) else entry.get("item_id")
                if not item_id:
                    continue
                try:
                    item_id = int(item_id)
                except (TypeError, ValueError):
                    continue

                qty = int(entry.get("quantity") or 1)
                if qty <= 0:
                    qty = 1

                unit_price = entry.get("unit_price")
                if unit_price is not None and int(unit_price) > 0:
                    price = int(unit_price)
                else:
                    buyout = int(entry.get("buyout") or 0)
                    if buyout <= 0:
                        continue
                    price = buyout // qty

                if price <= 0:
                    continue

                rec = agg.get(item_id)
                if rec is None:
                    agg[item_id] = [price, qty]
                else:
                    if price < rec[0]:
                        rec[0] = price
                    rec[1] += qty

        _ingest(auctions)
        _ingest(commodities)

        return [(item_id, rec[0], rec[1], None) for item_id, rec in sorted(agg.items())]

    @staticmethod
    def _parse_last_modified_ts(header_val: Optional[str]) -> int:
        if not header_val:
            return int(time.time())
        try:
            dt = parsedate_to_datetime(header_val)
            return int(dt.timestamp())
        except Exception:
            return int(time.time())

    def _fetch_endpoint_list(self, url: str, cache_key: str) -> Tuple[Optional[List[Dict[str, Any]]], Optional[int], bool]:
        """Fetches an auctions/commodities endpoint respecting If-Modified-Since.

        Returns (entries_or_None, snapshot_ts_or_None, was_not_modified).
        """
        resp = self.session.get(
            url,
            params={"namespace": self.namespace, "locale": "en_US"},
            headers=self._auth_headers(cache_key=cache_key),
            timeout=60,
        )
        if resp.status_code == 304:
            return None, None, True
        if resp.status_code == 404:
            return [], None, False
        resp.raise_for_status()

        lm = resp.headers.get("Last-Modified")
        if lm:
            self._last_modified[cache_key] = lm
        ts = self._parse_last_modified_ts(lm)
        payload = resp.json()
        return payload.get("auctions") or [], ts, False

    def poll_once(self) -> Dict[str, Any]:
        if not self.enabled:
            return {"status": "disabled", "markets_updated": {}}

        markets_updated: Dict[str, int] = {}
        try:
            houses = self.discover_houses()
            with self._lock:
                self.discovered_houses = houses

            for house in houses:
                ruleset_id = int(house["ruleset_id"])
                ah_id = int(house["ah_id"])
                market = str(house["market"])

                ah_url = f"{self.api_host}/data/wow/ruleset/{ruleset_id}/auctions/{ah_id}"
                comm_url = f"{ah_url}/commodities"

                auctions, ts_ah, not_mod_ah = self._fetch_endpoint_list(ah_url, f"ah:{ruleset_id}:{ah_id}")
                commodities, ts_comm, not_mod_comm = self._fetch_endpoint_list(comm_url, f"comm:{ruleset_id}:{ah_id}")

                if not_mod_ah and not_mod_comm:
                    continue

                snapshot_ts = max(ts_ah or 0, ts_comm or 0) or int(time.time())
                rows = self.aggregate_blizzard_listings(auctions or [], commodities or [])
                if not rows:
                    continue

                inserted, _pruned = self.insert_snapshot_fn(market, snapshot_ts, rows)
                markets_updated[market] = inserted
                log.info(
                    "Synced Blizzard API snapshot for %s (ruleset=%d, ah=%d): %d items",
                    market,
                    ruleset_id,
                    ah_id,
                    inserted,
                )

            with self._lock:
                self.last_poll_ts = int(time.time())
                self.last_status = "ok"
                self.last_error = None
                self.last_markets_updated = markets_updated
            return {"status": "ok", "markets_updated": markets_updated}
        except Exception as exc:
            log.error("Blizzard API poll failed: %s", exc)
            with self._lock:
                self.last_poll_ts = int(time.time())
                self.last_status = "error"
                self.last_error = str(exc)
            return {"status": "error", "error": str(exc), "markets_updated": markets_updated}

    def start(self) -> None:
        if not self.enabled:
            log.info("Blizzard API poller disabled (set BLIZZARD_CLIENT_ID & BLIZZARD_CLIENT_SECRET to enable).")
            return
        if self._thread and self._thread.is_alive():
            return

        self._stop_event.clear()

        def _loop() -> None:
            log.info(
                "Starting Blizzard API poller (region=%s, namespace=%s, interval=%dm)",
                self.region,
                self.namespace,
                self.poll_seconds // 60,
            )
            while not self._stop_event.is_set():
                self.poll_once()
                self._stop_event.wait(timeout=self.poll_seconds)

        self._thread = threading.Thread(target=_loop, name="blizzard-poller", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stop_event.set()
        if self._thread and self._thread.is_alive():
            self._thread.join(timeout=3.0)
