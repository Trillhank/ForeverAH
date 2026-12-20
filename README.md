# ForeverAH

A complete three-part Auction House price tracker, community sync platform, and price-high alert suite for **World of Warcraft: Forever** (`Interface: 16001` / `camelot`).

## Architecture Overview

ForeverAH splits responsibilities cleanly across three components so World of Warcraft never loses synced community data on logout:

```text
├── addon/ForeverAH/          # WoW: Forever Lua addon (Interface 11508, Lua 5.1)
│   ├── ForeverAH.toc         # Addon manifest & SavedVariables declaration
│   ├── SharedData.lua        # Community price table (overwritten by companion app)
│   ├── ForeverAH.lua         # AH scanner, 30d history, tooltips, watchlist & alerts
│   └── ForeverAH_UI.lua      # Dark-themed browser, native line graph & Price Monitor UI
├── backend/                  # Central FastAPI + SQLite aggregation server
│   ├── server.py             # /api/upload & /api/prices/{market} endpoints
│   ├── requirements.txt
│   └── Dockerfile            # Ready for public container deployment
└── companion/                # Desktop background sync agent
    ├── sync_agent.py         # Parses SavedVariables, syncs API, sends desktop toasts
    ├── requirements.txt
    └── build_exe.bat         # Packages sync_agent.py as a standalone Windows .exe
```

### How Data Flows
1. **Scan in WoW (`/fah scan`)**: Uses `C_AuctionHouse.ReplicateItems()` (respecting Blizzard's 15-minute cooldown) to capture lowest unit buyout and total quantity per `itemID`, saves rolling 30-day history to `ForeverAHDB`, and queues pending scans for upload.
2. **Background Sync (`sync_agent.py`)**: Polls `SavedVariables\ForeverAH.lua` every 30 seconds, uploads new scans to `POST /api/upload`, and fetches merged community prices from `GET /api/prices/{market}`.
3. **Safe Community Injection (`SharedData.lua`)**: The companion writes merged 24h/7d/30d stats and downsampled graph series directly into `Interface\AddOns\ForeverAH\SharedData.lua` (never touching `SavedVariables\ForeverAH.lua`).
4. **Instant Cross-User Alerts**:
   - **While playing (no `/reload` needed)**: The companion compares incoming community prices against your in-game watchlist and immediately fires a native desktop toast notification if another player's scan hits a 24h, 7d, or 30d price high.
   - **In-game**: Finishing a local scan or loading a newer `SharedData.lua` on login/`/reload` fires a chat message, a `RaidWarningFrame` banner, and plays the Raid Warning sound (`8959`).

---

## 1. Installing the WoW: Forever Addon

1. Copy the entire `addon/ForeverAH` folder into your WoW: Forever AddOns directory:
   ```text
   World of Warcraft\_forever_\Interface\AddOns\ForeverAH\
   ```
2. Verify the folder contains:
   - `ForeverAH.toc`
   - `SharedData.lua`
   - `ForeverAH.lua`
   - `ForeverAH_UI.lua`
3. Launch WoW: Forever and make sure **ForeverAH** is enabled in the character select AddOns menu.

### In-Game Slash Commands
- `/fah` — Open/close the dark-themed Market Browser (automatically scoped to your logged-in character's Realm and Faction)
- `/fah scan` — Run a full Auction House replicate scan (must have the AH window open; 15-minute cooldown)
- `/fah watch` (or `/fah monitor`) — Open/close the movable **Price Monitor / Watchlist** pop-out window
- `/fah status` — Display detected Realm-Faction market, last community sync age, item count, and scan cooldown

### Using the Price Monitor / Watchlist
- Open **Price Monitor** from the top bar of `/fah` or via `/fah watch`.
- Add items either by:
  - **Dragging and dropping** any item from your bags onto the drop zone, or
  - **Typing an item name or itemID** (e.g., `Black Lotus` or `13468`) and clicking **Add Item**.
- Toggle the **24h HI**, **7d HI**, and **30d HI** checkboxes per item to choose which price highs trigger alerts.

---

## 2. Running the Backend Server

### Local Setup (Python Virtual Environment)

```powershell
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r backend\requirements.txt
uvicorn backend.server:app --host 0.0.0.0 --port 8000
```

By default, SQLite data is stored in `backend/foreverah.db` (override with the `FOREVERAH_DB_PATH` environment variable). Scans older than 31 days are pruned automatically on upload.

### API Endpoints
- `GET /health` — Health check + Blizzard API poller summary
- `POST /api/upload` — Accepts `{ "market": "Realm-Faction", "ts": 1700000000, "items": [...] }` and prunes rows older than 31 days
- `GET /api/prices/{market}` — Returns `updatedAt`, `market`, and per-item `current`, `qty`, `ts`, `h24`, `d7`, `d30` (`min`/`avg`/`high`), and downsampled `series` (`<= 60` `{t, p}` points)
- `GET /api/blizzard/status` — Shows Blizzard Battle.net poller state and discovered WoW: Forever auction house IDs
- `POST /api/blizzard/sync` — Manually triggers an immediate Blizzard Battle.net API poll

### Optional 24/7 Blizzard Battle.net API Sync & Anti-Poisoning (Option B)
To keep 24h/7d/30d prices populated automatically even when no players are online scanning:
1. Create a free API client at https://develop.battle.net/ (use Client Name `ForeverAH Sync` and Redirect URL `http://localhost:8000/callback`).
2. Copy `backend/.env.example` to `backend/.env` and paste your `BLIZZARD_CLIENT_ID` and `BLIZZARD_CLIENT_SECRET`.
3. Restart the backend server — it polls Blizzard's `dynamic-forever-us` (or `eu`) endpoints automatically and merges snapshots alongside faster in-game `/fah scan` uploads.
4. Visit `http://127.0.0.1:8000/api/blizzard/status` to inspect discovered house IDs and synced markets.

**Built-in Option B Anti-Poisoning Protections on `POST /api/upload`:**
- **Timestamp Window Guard:** Rejects backdated scans (> 30m old) and future-dated scans (> +2m) so forged history cannot alter 24h/7d/30d stats.
- **Blizzard-Anchored Outlier Filter:** Compares player uploads against the latest official Blizzard snapshot (`source = 'blizzard'`), never allowing players to overwrite Blizzard rows and quarantining prices outside `0.3×`–`3.0×` of the anchor.
- **Multi-User Consensus Quorum:** Outlier jumps stay quarantined in `pending_outliers` until `2+` distinct uploaders report matching prices (within 25%) within 15 minutes.
- **Per-IP Rate Limiting:** Caps uploads to `12` per 10 minutes per client IP (`429 Too Many Requests`).

### Public Deployment via Docker

```bash
cd backend
docker build -t foreverah-api .
docker run -d --name foreverah-api -p 8000:8000 -v foreverah_data:/data foreverah-api
```

---

## 3. Running the Background Companion App

### System Tray App & First-Run Setup Wizard (No PowerShell Window)
`ForeverAH_Sync.exe` runs silently in your **Windows System Tray** with no open console or PowerShell window.

On first launch, it automatically runs a setup wizard:
1. **Auto-detects** your `World of Warcraft\_forever_` install via the Windows Registry and common drive paths (`C:`–`H:`).
2. Opens a **Windows Folder Picker** if not found automatically (or if you prefer to choose another install) — just select your `World of Warcraft` or `_forever_` folder.
3. **Auto-discovers your WoW account** inside `WTF\Account\` (selecting it automatically if there is one account, or showing an account picker if you have multiple).
4. Saves the resolved paths to `foreverah_config.json` next to the script/`.exe` so you never need to edit code.

#### System Tray Features & API Server Health Monitoring
- **Live Tray Status Badge:** Green dot when the API server is online, amber while waiting for your first WoW scan, sky-blue while syncing, and **red dot** if the API server is offline.
- **API Offline / Reconnect Notifications:** Immediately sends a Windows toast notification if the backend API server stops or cannot be reached (deduplicated so it won't spam), and notifies again when it reconnects.
- **Right-Click Tray Menu:**
  - Live `API: Online / OFFLINE` and last sync timestamp
  - **Sync Now** — trigger an immediate upload/download cycle
  - **View Status & Logs** (default double-click action) — opens a dark-themed status & log viewer reading `foreverah_sync.log`
  - **Change WoW Folder / Account...** — re-run the folder/account picker anytime
  - **Open Config & Log Folder** — opens the directory containing `foreverah_config.json` and `foreverah_sync.log`
  - **Start with Windows** — toggle automatic startup on login
  - **Quit** — stop background syncing cleanly

To re-run setup or run in console mode from a terminal:
```powershell
ForeverAH_Sync.exe --setup
python companion\sync_agent.py --no-tray
```

### Manual / Advanced Configuration
You can also set defaults at the top of `companion/sync_agent.py` (for example, baking in your public `API_BASE` URL before building the `.exe`):

```python
SAVED_VARS_PATH = r"C:\Program Files (x86)\World of Warcraft\_forever_\WTF\Account\YOUR_ACCOUNT\SavedVariables\ForeverAH.lua"
SHARED_DATA_LUA = r"C:\Program Files (x86)\World of Warcraft\_forever_\Interface\AddOns\ForeverAH\SharedData.lua"
API_BASE = "http://127.0.0.1:8000"  # Change to your public server URL before building the .exe
POLL_SECONDS = 30
```

> **Tip:** Paths and settings can also be overridden via CLI flags (`--setup`, `--config`, `--saved-vars`, `--shared-data`, `--api-base`, `--poll-seconds`, `--once`) or environment variables (`FOREVERAH_SAVED_VARS`, `FOREVERAH_SHARED_DATA`, `FOREVERAH_API_BASE`, `FOREVERAH_POLL_SECONDS`).

### Run from Python

```powershell
.\.venv\Scripts\Activate.ps1
pip install -r companion\requirements.txt
python companion\sync_agent.py
```

### Build a Standalone Windows `.exe` (PyInstaller)

1. Set `API_BASE` at the top of `companion/sync_agent.py` to your hosted backend server URL.
2. Activate your virtual environment with `companion/requirements.txt` installed.
3. Run:
   ```powershell
   .\companion\build_exe.bat
   ```
   Or invoke PyInstaller directly:
   ```powershell
   python -m PyInstaller --noconfirm --onefile --name ForeverAH_Sync --hidden-import plyer.platforms.win.notification --hidden-import tkinter --hidden-import tkinter.filedialog --hidden-import tkinter.messagebox --hidden-import tkinter.simpledialog companion\sync_agent.py
   ```
4. Distribute `companion\dist\ForeverAH_Sync.exe` — players simply double-click it, pick their WoW: Forever folder once, and it syncs automatically!

---

## 4. Local End-to-End Testing

Run the included verification test script (or start `backend/server.py` locally and run `sync_agent.py --once` against a sample `ForeverAH.lua`):

```powershell
.\.venv\Scripts\Activate.ps1
python test_e2e.py
```

This verifies:
1. `backend/server.py` starts cleanly and initializes the SQLite schema & `(market, item_id, ts)` index.
2. `POST /api/upload` accepts multi-timestamp historical scans and prunes records older than 31 days.
3. `GET /api/prices/{market}` computes accurate `24h`, `7d`, and `30d` `min`/`avg`/`high` stats and downsamples `series` to `<= 60` points.
4. `companion/sync_agent.py` parses `ForeverAHDB` with `slpp`, uploads pending scans, fires deduplicated cross-user price-high alerts, and generates syntactically valid Lua 5.1 in `SharedData.lua`.
