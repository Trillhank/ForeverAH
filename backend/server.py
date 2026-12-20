"""ForeverAH Central API Server (FastAPI + SQLite + Blizzard API + Option B Anti-Poisoning).

Stores community Auction House scans per market (Realm-Faction), prunes data older
than 31 days, optionally polls Blizzard's official WoW: Forever Game Data API
in the background, protects shared community prices against forged uploads via
Option B hybrid guards (timestamp window, Blizzard-anchored outlier filter,
multi-user consensus quorum, and per-IP rate limiting), and serves aggregated
24h/7d/30d stats + downsampled graph series.
"""

from __future__ import annotations

import collections
import hashlib
import os
import sqlite3
import statistics
import threading
import time
from collections import defaultdict
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, Deque, Dict, List, Optional, Tuple, Union

from dotenv import load_dotenv
from fastapi import FastAPI, HTTPException, Request
from pydantic import BaseModel, Field

try:
    from backend.blizzard_sync import BlizzardForeverPoller
except ImportError:  # pragma: no cover - when run directly from backend/ directory
    from blizzard_sync import BlizzardForeverPoller

# Load optional backend/.env for BLIZZARD_CLIENT_ID, BLIZZARD_CLIENT_SECRET, etc.
load_dotenv(dotenv_path=Path(__file__).resolve().parent / ".env", override=False)

SECONDS_24H = 86_400
SECONDS_7D = 7 * 86_400
SECONDS_30D = 30 * 86_400
PRUNE_DAYS = 31
SECONDS_31D = PRUNE_DAYS * 86_400
MAX_SERIES_POINTS = 60

blizzard_poller: Optional[BlizzardForeverPoller] = None


# -----------------------------------------------------------------------------
# Option B Anti-Poisoning Configuration Helpers (env-overridable)
# -----------------------------------------------------------------------------

def get_max_ts_drift_sec() -> int:
    """Maximum allowed age (seconds) for uploaded scan timestamps (0 disables check).
    Defaults to 1800s (30m) in the past so players who scan and log out later still upload,
    while future timestamps are capped at +120s.
    """
    return max(0, int(os.environ.get("UPLOAD_MAX_TS_DRIFT_SEC", "1800")))


def get_outlier_bounds() -> Tuple[float, float]:
    """Allowed player price ratio [min_ratio, max_ratio] relative to Blizzard/latest anchor."""
    min_r = float(os.environ.get("UPLOAD_OUTLIER_MIN_RATIO", "0.30"))
    max_r = float(os.environ.get("UPLOAD_OUTLIER_MAX_RATIO", "3.0"))
    return min_r, max_r


def get_consensus_quorum() -> int:
    """Distinct agreeing uploaders required to accept an outlier price jump."""
    return max(1, int(os.environ.get("UPLOAD_CONSENSUS_QUORUM", "2")))


def get_consensus_window_sec() -> int:
    """Time window (seconds) during which distinct uploaders can corroborate an outlier."""
    return max(60, int(os.environ.get("UPLOAD_CONSENSUS_WINDOW_SEC", "900")))


def get_rate_limit_config() -> Tuple[int, int]:
    """(max_uploads, window_seconds) per client IP. max_uploads=0 disables rate limiting."""
    max_req = max(0, int(os.environ.get("UPLOAD_RATE_LIMIT_MAX", "12")))
    win_sec = max(10, int(os.environ.get("UPLOAD_RATE_LIMIT_WINDOW_SEC", "600")))
    return max_req, win_sec


class SlidingWindowRateLimiter:
    """Thread-safe per-IP sliding window rate limiter for /api/upload."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._hits: Dict[str, Deque[float]] = defaultdict(collections.deque)

    def check_and_record(self, key: str) -> Tuple[bool, int]:
        max_req, win_sec = get_rate_limit_config()
        if max_req <= 0:
            return True, 0
        now = time.time()
        cutoff = now - win_sec
        with self._lock:
            dq = self._hits[key]
            while dq and dq[0] < cutoff:
                dq.popleft()
            if len(dq) >= max_req:
                retry_after = max(1, int(win_sec - (now - dq[0])))
                return False, retry_after
            dq.append(now)
            return True, 0


rate_limiter = SlidingWindowRateLimiter()


def get_db_path() -> str:
    return os.environ.get("FOREVERAH_DB_PATH", os.path.join(os.path.dirname(__file__), "foreverah.db"))


def get_connection() -> sqlite3.Connection:
    db_path = get_db_path()
    parent = os.path.dirname(os.path.abspath(db_path))
    if parent:
        os.makedirs(parent, exist_ok=True)
    conn = sqlite3.connect(db_path, timeout=30.0, check_same_thread=False)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA synchronous=NORMAL;")
    return conn


def init_db() -> None:
    conn = get_connection()
    try:
        conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS prices (
                market    TEXT NOT NULL,
                item_id   INTEGER NOT NULL,
                ts        INTEGER NOT NULL,
                min_price INTEGER NOT NULL,
                qty       INTEGER NOT NULL,
                source    TEXT NOT NULL DEFAULT 'player',
                PRIMARY KEY (market, item_id, ts)
            );

            CREATE INDEX IF NOT EXISTS idx_prices_market_item_ts
                ON prices (market, item_id, ts);

            CREATE TABLE IF NOT EXISTS item_meta (
                item_id    INTEGER PRIMARY KEY,
                name       TEXT NOT NULL,
                updated_at INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS pending_outliers (
                market      TEXT NOT NULL,
                item_id     INTEGER NOT NULL,
                ts          INTEGER NOT NULL,
                min_price   INTEGER NOT NULL,
                qty         INTEGER NOT NULL,
                uploader_id TEXT NOT NULL,
                created_at  INTEGER NOT NULL,
                PRIMARY KEY (market, item_id, uploader_id)
            );

            CREATE INDEX IF NOT EXISTS idx_pending_outliers_lookup
                ON pending_outliers (market, item_id, created_at);

            CREATE TABLE IF NOT EXISTS upload_log (
                id                 INTEGER PRIMARY KEY AUTOINCREMENT,
                received_at        INTEGER NOT NULL,
                scan_ts            INTEGER NOT NULL,
                market             TEXT NOT NULL,
                uploader_id        TEXT NOT NULL,
                client_ip          TEXT NOT NULL,
                items_submitted    INTEGER NOT NULL,
                inserted           INTEGER NOT NULL,
                quarantined        INTEGER NOT NULL,
                consensus_promoted INTEGER NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_upload_log_received
                ON upload_log (received_at DESC);
            """
        )

        # Seamless migration for existing foreverah.db files created before `source` existed
        cols = {row["name"] for row in conn.execute("PRAGMA table_info('prices')").fetchall()}
        if "source" not in cols:
            conn.execute("ALTER TABLE prices ADD COLUMN source TEXT NOT NULL DEFAULT 'player'")

        conn.commit()
    finally:
        conn.close()


def _upsert_item_meta(cur: sqlite3.Cursor, ts: int, normalized_items: List[Tuple[int, int, int, Optional[str]]]) -> None:
    meta_rows = [
        (item_id, name, ts)
        for (item_id, _p, _q, name) in normalized_items
        if name and not name.startswith("Item #")
    ]
    if meta_rows:
        cur.executemany(
            """
            INSERT INTO item_meta (item_id, name, updated_at)
            VALUES (?, ?, ?)
            ON CONFLICT(item_id) DO UPDATE SET
                name = excluded.name,
                updated_at = excluded.updated_at
            WHERE excluded.updated_at >= item_meta.updated_at
            """,
            meta_rows,
        )


def insert_market_snapshot(
    market: str,
    ts: int,
    normalized_items: List[Tuple[int, int, int, Optional[str]]],
    source: str = "blizzard",
) -> Tuple[int, int]:
    """Inserts an authoritative (e.g. Blizzard API) snapshot and prunes data > 31 days old."""
    if not normalized_items:
        return 0, 0

    now_ts = int(time.time())
    prune_cutoff = max(now_ts, ts) - SECONDS_31D

    price_rows = [(market, item_id, ts, min_price, qty, source) for (item_id, min_price, qty, _name) in normalized_items]

    conn = get_connection()
    try:
        cur = conn.cursor()
        cur.executemany(
            """
            INSERT OR REPLACE INTO prices (market, item_id, ts, min_price, qty, source)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            price_rows,
        )
        _upsert_item_meta(cur, ts, normalized_items)
        cur.execute("DELETE FROM prices WHERE ts < ?", (prune_cutoff,))
        pruned = cur.rowcount
        # Clear stale outlier staging rows superseded by a fresh Blizzard baseline
        if source == "blizzard":
            cur.execute("DELETE FROM pending_outliers WHERE market = ? AND created_at < ?", (market, ts))
        conn.commit()
    finally:
        conn.close()

    return len(price_rows), pruned


def _load_anchor_prices(cur: sqlite3.Cursor, market: str, item_ids: List[int]) -> Dict[int, int]:
    """Loads reference anchor prices for items, preferring the latest Blizzard API snapshot."""
    anchors: Dict[int, int] = {}
    if not item_ids:
        return anchors

    # Query in chunks to stay well under SQLite's bind parameter limit
    chunk_size = 500
    for start in range(0, len(item_ids), chunk_size):
        chunk = item_ids[start : start + chunk_size]
        placeholders = ",".join("?" for _ in chunk)

        # First: latest official Blizzard snapshot per item
        cur.execute(
            f"""
            SELECT p.item_id, p.min_price
            FROM prices p
            INNER JOIN (
                SELECT item_id, MAX(ts) AS max_ts
                FROM prices
                WHERE market = ? AND source = 'blizzard' AND item_id IN ({placeholders})
                GROUP BY item_id
            ) latest ON p.item_id = latest.item_id AND p.ts = latest.max_ts
            WHERE p.market = ? AND p.source = 'blizzard'
            """,
            [market, *chunk, market],
        )
        for row in cur.fetchall():
            anchors[int(row["item_id"])] = int(row["min_price"])

        # Fallback: latest price of any source for items not yet seen in Blizzard snapshots
        missing = [iid for iid in chunk if iid not in anchors]
        if missing:
            m_placeholders = ",".join("?" for _ in missing)
            cur.execute(
                f"""
                SELECT p.item_id, p.min_price
                FROM prices p
                INNER JOIN (
                    SELECT item_id, MAX(ts) AS max_ts
                    FROM prices
                    WHERE market = ? AND item_id IN ({m_placeholders})
                    GROUP BY item_id
                ) latest ON p.item_id = latest.item_id AND p.ts = latest.max_ts
                WHERE p.market = ?
                """,
                [market, *missing, market],
            )
            for row in cur.fetchall():
                anchors[int(row["item_id"])] = int(row["min_price"])

    return anchors


def ingest_player_upload(
    market: str,
    ts: int,
    normalized_items: List[Tuple[int, int, int, Optional[str]]],
    uploader_id: str,
) -> Dict[str, int]:
    """Validates and inserts player-submitted prices using Option B hybrid protections:

    - Never overwrites authoritative 'blizzard' rows.
    - Accepts prices within [min_ratio, max_ratio] of the Blizzard/latest anchor immediately.
    - Quarantines outlier price jumps in pending_outliers until >= quorum distinct uploaders
      report agreeing prices (within 25%) inside the consensus window.
    """
    now_ts = int(time.time())
    prune_cutoff = max(now_ts, ts) - SECONDS_31D
    min_ratio, max_ratio = get_outlier_bounds()
    quorum = get_consensus_quorum()
    consensus_cutoff = now_ts - get_consensus_window_sec()

    accepted_rows: List[Tuple[str, int, int, int, int, str]] = []
    quarantined_count = 0
    promoted_count = 0

    conn = get_connection()
    try:
        cur = conn.cursor()
        item_ids = [item_id for (item_id, _p, _q, _n) in normalized_items]
        anchors = _load_anchor_prices(cur, market, item_ids)

        # Prune expired staged outliers
        cur.execute("DELETE FROM pending_outliers WHERE created_at < ?", (consensus_cutoff,))

        for item_id, min_price, qty, _name in normalized_items:
            anchor = anchors.get(item_id)
            is_outlier = False
            if anchor and anchor > 0 and min_ratio > 0 and max_ratio > 0:
                ratio = min_price / anchor
                if ratio < min_ratio or ratio > max_ratio:
                    is_outlier = True

            if not is_outlier:
                accepted_rows.append((market, item_id, ts, min_price, qty, "player"))
                continue

            # Outlier detected -> stage and check multi-user consensus quorum
            cur.execute(
                """
                INSERT OR REPLACE INTO pending_outliers
                    (market, item_id, ts, min_price, qty, uploader_id, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (market, item_id, ts, min_price, qty, uploader_id, now_ts),
            )

            cur.execute(
                """
                SELECT uploader_id, min_price, qty, ts
                FROM pending_outliers
                WHERE market = ? AND item_id = ? AND created_at >= ?
                """,
                (market, item_id, consensus_cutoff),
            )
            staged = cur.fetchall()

            # Find distinct uploaders whose reported outlier prices agree within 25% of this price
            agreeing = [
                r for r in staged
                if max(int(r["min_price"]), min_price) > 0
                and abs(int(r["min_price"]) - min_price) / max(int(r["min_price"]), min_price) <= 0.25
            ]

            if len(agreeing) >= quorum:
                median_price = int(round(statistics.median(int(r["min_price"]) for r in agreeing)))
                median_qty = int(round(statistics.median(int(r["qty"]) for r in agreeing)))
                latest_agreed_ts = max(int(r["ts"]) for r in agreeing)
                accepted_rows.append((market, item_id, latest_agreed_ts, median_price, median_qty, "consensus"))
                cur.execute(
                    "DELETE FROM pending_outliers WHERE market = ? AND item_id = ?",
                    (market, item_id),
                )
                promoted_count += 1
            else:
                quarantined_count += 1

        if accepted_rows:
            # Never let a player/consensus upload overwrite an official 'blizzard' row
            cur.executemany(
                """
                INSERT INTO prices (market, item_id, ts, min_price, qty, source)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(market, item_id, ts) DO UPDATE SET
                    min_price = excluded.min_price,
                    qty = excluded.qty,
                    source = excluded.source
                WHERE prices.source != 'blizzard'
                """,
                accepted_rows,
            )

        _upsert_item_meta(cur, ts, normalized_items)
        cur.execute("DELETE FROM prices WHERE ts < ?", (prune_cutoff,))
        pruned = cur.rowcount
        conn.commit()
    finally:
        conn.close()

    return {
        "inserted": len(accepted_rows),
        "quarantined": quarantined_count,
        "consensus_promoted": promoted_count,
        "pruned": pruned,
    }


def record_upload_log(
    market: str,
    scan_ts: int,
    uploader_id: str,
    client_ip: str,
    items_submitted: int,
    stats: Dict[str, int],
) -> None:
    now_ts = int(time.time())
    conn = get_connection()
    try:
        cur = conn.cursor()
        cur.execute(
            """
            INSERT INTO upload_log
                (received_at, scan_ts, market, uploader_id, client_ip,
                 items_submitted, inserted, quarantined, consensus_promoted)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                now_ts,
                scan_ts,
                market,
                uploader_id,
                client_ip,
                items_submitted,
                int(stats.get("inserted", 0)),
                int(stats.get("quarantined", 0)),
                int(stats.get("consensus_promoted", 0)),
            ),
        )
        # Keep the latest 500 upload log records
        cur.execute(
            """
            DELETE FROM upload_log
            WHERE id NOT IN (
                SELECT id FROM upload_log ORDER BY id DESC LIMIT 500
            )
            """
        )
        conn.commit()
    finally:
        conn.close()


@asynccontextmanager
async def lifespan(_app: FastAPI):
    global blizzard_poller
    init_db()
    blizzard_poller = BlizzardForeverPoller.from_env(
        lambda mkt, ts, rows: insert_market_snapshot(mkt, ts, rows, source="blizzard")
    )
    blizzard_poller.start()
    try:
        yield
    finally:
        if blizzard_poller is not None:
            blizzard_poller.stop()


app = FastAPI(
    title="ForeverAH Community Price API",
    version="1.1.0",
    lifespan=lifespan,
)


class ScanItemPayload(BaseModel):
    item_id: int = Field(..., gt=0)
    min_price: int = Field(..., gt=0)
    qty: int = Field(1, ge=0)
    name: Optional[str] = None


class UploadPayload(BaseModel):
    market: str = Field(..., min_length=2, max_length=128)
    ts: int = Field(..., gt=0)
    items: Union[List[ScanItemPayload], Dict[str, Dict[str, Any]]]


def _normalize_items(
    raw_items: Union[List[ScanItemPayload], Dict[str, Dict[str, Any]]]
) -> List[Tuple[int, int, int, Optional[str]]]:
    normalized: List[Tuple[int, int, int, Optional[str]]] = []
    if isinstance(raw_items, list):
        for item in raw_items:
            normalized.append((item.item_id, item.min_price, item.qty, item.name))
    elif isinstance(raw_items, dict):
        for k, v in raw_items.items():
            try:
                item_id = int(k)
            except (TypeError, ValueError):
                continue
            min_price = int(v.get("min_price") or v.get("p") or 0)
            qty = int(v.get("qty") or v.get("q") or 0)
            name = v.get("name") or v.get("n")
            if item_id > 0 and min_price > 0:
                normalized.append((item_id, min_price, max(0, qty), str(name) if name else None))
    return normalized


def _extract_client_identity(request: Request) -> Tuple[str, str]:
    """Returns (client_ip, hashed_uploader_id) for rate limiting and consensus quorum."""
    xff = request.headers.get("x-forwarded-for")
    if xff:
        client_ip = xff.split(",")[0].strip()
    elif request.client and request.client.host:
        client_ip = request.client.host
    else:
        client_ip = "unknown"

    client_tag = request.headers.get("x-foreverah-client", "").strip()
    raw_id = f"{client_ip}|{client_tag}" if client_tag else client_ip
    uploader_id = hashlib.sha256(raw_id.encode("utf-8")).hexdigest()[:16]
    return client_ip, uploader_id


def _compute_window_stats(
    rows: List[Tuple[int, int, int]], cutoff_ts: int
) -> Optional[Dict[str, int]]:
    prices = [p for (ts, p, _q) in rows if ts >= cutoff_ts and p > 0]
    if not prices:
        return None
    return {
        "min": min(prices),
        "avg": int(round(sum(prices) / len(prices))),
        "high": max(prices),
    }


def _uniform_downsample(points: List[Tuple[int, int]], limit: int) -> List[Tuple[int, int]]:
    n = len(points)
    if n <= limit or limit <= 0:
        return list(points)
    if limit == 1:
        return [points[-1]]
    if limit == 2:
        return [points[0], points[-1]]

    result: List[Tuple[int, int]] = [points[0]]
    interior = points[1:-1]
    buckets = limit - 2
    step = len(interior) / buckets
    for b in range(buckets):
        start = int(b * step)
        end = int((b + 1) * step)
        if end <= start:
            end = start + 1
        chunk = interior[start:end]
        if not chunk:
            continue
        mid_pt = chunk[len(chunk) // 2]
        result.append(mid_pt)
    result.append(points[-1])
    return result


def downsample_series(
    rows: List[Tuple[int, int, int]], ref_ts: int, max_points: int = MAX_SERIES_POINTS
) -> List[Dict[str, int]]:
    """Downsample chronological (ts, price, qty) rows to <= max_points {t, p} points."""
    pts = [(ts, p) for (ts, p, _q) in rows if p > 0]
    if not pts:
        return []
    if len(pts) <= max_points:
        return [{"t": t, "p": p} for (t, p) in pts]

    c24 = ref_ts - SECONDS_24H
    c7 = ref_ts - SECONDS_7D

    older = [pt for pt in pts if pt[0] < c7]
    mid = [pt for pt in pts if c7 <= pt[0] < c24]
    recent = [pt for pt in pts if pt[0] >= c24]

    b_recent = min(len(recent), max(1, int(max_points * 0.40)))
    b_mid = min(len(mid), max(1, int(max_points * 0.33)))
    b_older = min(len(older), max(1, max_points - b_recent - b_mid))

    remaining = max_points - (b_recent + b_mid + b_older)
    if remaining > 0 and len(recent) > b_recent:
        add = min(remaining, len(recent) - b_recent)
        b_recent += add
        remaining -= add
    if remaining > 0 and len(mid) > b_mid:
        add = min(remaining, len(mid) - b_mid)
        b_mid += add
        remaining -= add
    if remaining > 0 and len(older) > b_older:
        add = min(remaining, len(older) - b_older)
        b_older += add

    merged = (
        _uniform_downsample(older, b_older)
        + _uniform_downsample(mid, b_mid)
        + _uniform_downsample(recent, b_recent)
    )
    dedup: Dict[int, int] = {}
    for t, p in merged:
        dedup[t] = p
    ordered = sorted(dedup.items(), key=lambda x: x[0])[:max_points]
    return [{"t": t, "p": p} for (t, p) in ordered]


@app.get("/health")
def health() -> Dict[str, Any]:
    blizz = blizzard_poller.get_status() if blizzard_poller is not None else {"enabled": False}
    min_r, max_r = get_outlier_bounds()
    max_req, win_sec = get_rate_limit_config()
    return {
        "status": "ok",
        "ts": int(time.time()),
        "blizzard_sync": {
            "enabled": blizz.get("enabled", False),
            "last_status": blizz.get("last_status", "disabled"),
            "last_poll_ts": blizz.get("last_poll_ts", 0),
        },
        "anti_poisoning": {
            "mode": "hybrid_option_b",
            "max_ts_drift_sec": get_max_ts_drift_sec(),
            "outlier_bounds": [min_r, max_r],
            "consensus_quorum": get_consensus_quorum(),
            "consensus_window_sec": get_consensus_window_sec(),
            "rate_limit": {"max_uploads": max_req, "window_sec": win_sec},
        },
    }


@app.get("/api/blizzard/status")
def blizzard_status() -> Dict[str, Any]:
    if blizzard_poller is None:
        return {"enabled": False, "last_status": "not_initialized"}
    return blizzard_poller.get_status()


@app.post("/api/blizzard/sync")
def blizzard_trigger_sync() -> Dict[str, Any]:
    if blizzard_poller is None or not blizzard_poller.enabled:
        raise HTTPException(
            status_code=400,
            detail="Blizzard API sync is disabled. Set BLIZZARD_CLIENT_ID and BLIZZARD_CLIENT_SECRET in backend/.env.",
        )
    return blizzard_poller.poll_once()


@app.get("/api/uploads/recent")
def get_recent_uploads(limit: int = 50) -> Dict[str, Any]:
    """Returns recent community scan uploads and unique contributor counts."""
    limit = max(1, min(200, int(limit)))
    cutoff_24h = int(time.time()) - SECONDS_24H
    conn = get_connection()
    try:
        cur = conn.cursor()
        summary = cur.execute(
            """
            SELECT COUNT(*) AS total_24h, COUNT(DISTINCT uploader_id) AS unique_24h
            FROM upload_log
            WHERE received_at >= ?
            """,
            (cutoff_24h,),
        ).fetchone()
        rows = cur.execute(
            """
            SELECT received_at, scan_ts, market, uploader_id, client_ip,
                   items_submitted, inserted, quarantined, consensus_promoted
            FROM upload_log
            ORDER BY id DESC
            LIMIT ?
            """,
            (limit,),
        ).fetchall()
    finally:
        conn.close()

    return {
        "unique_uploaders_24h": int(summary["unique_24h"] or 0) if summary else 0,
        "total_uploads_24h": int(summary["total_24h"] or 0) if summary else 0,
        "recent": [dict(r) for r in rows],
    }


@app.post("/api/upload")
def upload_scan(payload: UploadPayload, request: Request) -> Dict[str, Any]:
    client_ip, uploader_id = _extract_client_identity(request)

    # 1. Per-IP Rate Limit Guard
    allowed, retry_after = rate_limiter.check_and_record(client_ip)
    if not allowed:
        raise HTTPException(
            status_code=429,
            detail=f"Upload rate limit exceeded. Retry in {retry_after}s.",
            headers={"Retry-After": str(retry_after)},
        )

    market = payload.market.strip()
    if not market:
        raise HTTPException(status_code=400, detail="Market name must not be empty.")

    # 2. Timestamp Window Guard (prevents backdating fake 24h/7d/30d history or future-dating)
    max_past = get_max_ts_drift_sec()
    now_ts = int(time.time())
    if max_past > 0:
        max_future = min(120, max_past)
        if payload.ts > now_ts + max_future or payload.ts < now_ts - max_past:
            raise HTTPException(
                status_code=400,
                detail=f"Scan timestamp outside allowed window (-{max_past}s / +{max_future}s).",
            )

    normalized = _normalize_items(payload.items)
    if not normalized:
        raise HTTPException(status_code=400, detail="Scan payload contains no valid items.")

    # 3 & 4. Blizzard-Anchored Outlier Filter + Multi-User Consensus Quorum
    stats = ingest_player_upload(market, payload.ts, normalized, uploader_id=uploader_id)
    record_upload_log(
        market=market,
        scan_ts=payload.ts,
        uploader_id=uploader_id,
        client_ip=client_ip,
        items_submitted=len(normalized),
        stats=stats,
    )

    return {
        "status": "ok",
        "market": market,
        "ts": payload.ts,
        "uploader_id": uploader_id,
        **stats,
    }


@app.get("/api/prices/{market}")
def get_market_prices(market: str) -> Dict[str, Any]:
    market = market.strip()
    if not market:
        raise HTTPException(status_code=400, detail="Invalid market.")

    conn = get_connection()
    try:
        cur = conn.cursor()
        cur.execute(
            """
            SELECT p.item_id, p.ts, p.min_price, p.qty, m.name
            FROM prices p
            LEFT JOIN item_meta m ON m.item_id = p.item_id
            WHERE p.market = ?
            ORDER BY p.item_id ASC, p.ts ASC
            """,
            (market,),
        )
        rows = cur.fetchall()
    finally:
        conn.close()

    if not rows:
        return {
            "updatedAt": 0,
            "market": market,
            "items": {},
        }

    grouped: Dict[int, List[Tuple[int, int, int]]] = defaultdict(list)
    names: Dict[int, str] = {}
    market_updated_at = 0

    for row in rows:
        item_id = int(row["item_id"])
        ts = int(row["ts"])
        min_price = int(row["min_price"])
        qty = int(row["qty"])
        if ts > market_updated_at:
            market_updated_at = ts
        grouped[item_id].append((ts, min_price, qty))
        if row["name"]:
            names[item_id] = str(row["name"])

    ref_ts = max(int(time.time()), market_updated_at)
    cutoff_24h = ref_ts - SECONDS_24H
    cutoff_7d = ref_ts - SECONDS_7D
    cutoff_30d = ref_ts - SECONDS_30D

    items_out: Dict[str, Dict[str, Any]] = {}
    for item_id, item_rows in grouped.items():
        window_30d = [r for r in item_rows if r[0] >= cutoff_30d]
        if not window_30d:
            window_30d = [item_rows[-1]]

        latest_ts, latest_price, latest_qty = item_rows[-1]
        entry: Dict[str, Any] = {
            "current": latest_price,
            "qty": latest_qty,
            "ts": latest_ts,
            "h24": _compute_window_stats(item_rows, cutoff_24h),
            "d7": _compute_window_stats(item_rows, cutoff_7d),
            "d30": _compute_window_stats(item_rows, cutoff_30d),
            "series": downsample_series(window_30d, ref_ts, MAX_SERIES_POINTS),
        }
        if item_id in names:
            entry["name"] = names[item_id]
        items_out[str(item_id)] = entry

    return {
        "updatedAt": market_updated_at,
        "market": market,
        "items": items_out,
    }


if __name__ == "__main__":
    import uvicorn

    init_db()
    uvicorn.run(app, host="0.0.0.0", port=int(os.environ.get("PORT", "8000")))
