# ForeverAH Backend Server (Self-Hosting)

Optional FastAPI + SQLite aggregation server that combines Blizzard's official **WoW: Forever** Battle.net API (`dynamic-forever-{region}`) with validated player scan uploads.

## Local Setup

```powershell
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r backend\requirements.txt
uvicorn backend.server:app --host 0.0.0.0 --port 8000
```

## Optional Blizzard Battle.net API Sync
1. Create a free client at https://develop.battle.net/.
2. Copy `backend/.env.example` to `backend/.env` and set `BLIZZARD_CLIENT_ID` and `BLIZZARD_CLIENT_SECRET`.
3. Restart the server to poll `dynamic-forever-us` (or `eu`) automatically every 30 minutes.

## Endpoints
- `GET /health` — Server health, Blizzard sync state, and anti-poisoning settings
- `POST /api/upload` — Accepts player scan uploads with Option B guards (timestamp window, Blizzard-anchored outlier filter, 2-user consensus quorum, per-IP rate limiting)
- `GET /api/prices/{market}` — Returns `updatedAt`, `market`, `h24`/`d7`/`d30` stats, and downsampled graph series (`<= 60` points)
- `GET /api/blizzard/status` — Discovered WoW: Forever house IDs and sync status
- `POST /api/blizzard/sync` — Manually triggers a Blizzard API poll
- `GET /api/uploads/recent` — Recent community scan upload log and 24h contributor count

## Docker Deployment

```bash
cd backend
docker build -t foreverah-api .
docker run -d --name foreverah-api -p 8000:8000 -v foreverah_data:/data foreverah-api
```
