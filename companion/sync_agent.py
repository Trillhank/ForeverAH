"""ForeverAH Background Companion Sync App (Windows System Tray + Headless CLI).

Runs silently in the Windows System Tray (no open PowerShell/console window when
packaged as ForeverAH_Sync.exe), polls WoW: Forever's SavedVariables\\ForeverAH.lua,
uploads new AH scans to the ForeverAH API, writes merged 24h/7d/30d community
prices into AddOns\\ForeverAH\\SharedData.lua, alerts on watched price highs, and
notifies you if the backend API server goes offline.
"""

from __future__ import annotations

import argparse
import collections
import json
import logging
from logging.handlers import RotatingFileHandler
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Any, Callable, Deque, Dict, Iterable, List, Optional, Set, Tuple
from urllib.parse import quote

import requests
from slpp import slpp as lua

try:
    from plyer import notification as plyer_notification
except Exception:  # pragma: no cover - optional headless fallback
    plyer_notification = None

try:
    import pystray
    from PIL import Image, ImageDraw
except Exception:  # pragma: no cover - optional headless fallback
    pystray = None
    Image = None
    ImageDraw = None

# =============================================================================
# DEFAULT CONFIGURATION (Overridden by foreverah_config.json, env, or CLI flags)
# =============================================================================
SAVED_VARS_PATH = r"C:\Program Files (x86)\World of Warcraft\_forever_\WTF\Account\YOUR_ACCOUNT\SavedVariables\ForeverAH.lua"
SHARED_DATA_LUA = r"C:\Program Files (x86)\World of Warcraft\_forever_\Interface\AddOns\ForeverAH\SharedData.lua"
API_BASE = "https://thompson-gloves-lots-clearance.trycloudflare.com"
POLL_SECONDS = 30
MAX_SERIES_POINTS = 20
# =============================================================================

STARTUP_REG_PATH = r"Software\Microsoft\Windows\CurrentVersion\Run"
STARTUP_REG_NAME = "ForeverAH_Sync"


def app_base_dir() -> Path:
    if getattr(sys, "frozen", False):
        return Path(sys.executable).resolve().parent
    return Path(__file__).resolve().parent


def default_state_path() -> Path:
    return app_base_dir() / "foreverah_agent_state.json"


def default_config_path() -> Path:
    return app_base_dir() / "foreverah_config.json"


def default_log_path() -> Path:
    return app_base_dir() / "foreverah_sync.log"


class RingBufferLogHandler(logging.Handler):
    """Keeps the most recent formatted log entries in memory for the tray Log Viewer."""

    def __init__(self, capacity: int = 250) -> None:
        super().__init__()
        self._lock = threading.Lock()
        self._records: Deque[str] = collections.deque(maxlen=capacity)

    def emit(self, record: logging.LogRecord) -> None:
        msg = self.format(record)
        with self._lock:
            self._records.append(msg)

    def get_lines(self) -> List[str]:
        with self._lock:
            return list(self._records)


log_buffer = RingBufferLogHandler(capacity=250)


def setup_logging() -> logging.Logger:
    logger = logging.getLogger("foreverah.sync")
    if logger.handlers:
        return logger
    logger.setLevel(logging.INFO)
    fmt = logging.Formatter("%(asctime)s [ForeverAH-Sync] %(levelname)s: %(message)s", datefmt="%H:%M:%S")

    log_buffer.setFormatter(fmt)
    logger.addHandler(log_buffer)

    try:
        log_path = default_log_path()
        log_path.parent.mkdir(parents=True, exist_ok=True)
        file_handler = RotatingFileHandler(
            str(log_path), maxBytes=512 * 1024, backupCount=2, encoding="utf-8"
        )
        file_handler.setFormatter(fmt)
        logger.addHandler(file_handler)
    except Exception:
        pass

    # Only attach console handler if stderr actually exists (windowed .exe has stderr=None)
    if sys.stderr is not None:
        stream_handler = logging.StreamHandler(sys.stderr)
        stream_handler.setFormatter(fmt)
        logger.addHandler(stream_handler)

    return logger


log = setup_logging()


def format_gold(copper: int) -> str:
    if not copper or copper <= 0:
        return "0c"
    copper = int(round(copper))
    g = copper // 10000
    s = (copper % 10000) // 100
    c = copper % 100
    if g > 0:
        return f"{g}g {s:02d}s {c:02d}c"
    if s > 0:
        return f"{s}s {c:02d}c"
    return f"{c}c"


# -----------------------------------------------------------------------------
# Tray Icon Rendering (Online / Offline / Syncing Badges)
# -----------------------------------------------------------------------------

def create_tray_icon_image(status: str = "online", size: int = 64):
    """Creates a crisp ForeverAH tray icon with a live connection status dot."""
    if Image is None or ImageDraw is None:
        return None

    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)

    # Dark slate circular badge with sky-blue rim
    pad = 2
    draw.ellipse(
        [pad, pad, size - pad - 1, size - pad - 1],
        fill=(15, 23, 42, 255),
        outline=(56, 189, 248, 255),
        width=max(2, size // 16),
    )

    # Bold golden "F" monogram built from geometric bars (no font dependency)
    gold = (250, 204, 21, 255)
    x0 = int(size * 0.30)
    y0 = int(size * 0.22)
    bar_w = max(4, int(size * 0.12))
    # Vertical stem
    draw.rectangle([x0, y0, x0 + bar_w, int(size * 0.78)], fill=gold)
    # Top bar
    draw.rectangle([x0, y0, int(size * 0.72), y0 + bar_w], fill=gold)
    # Middle bar
    ym = int(size * 0.46)
    draw.rectangle([x0, ym, int(size * 0.64), ym + bar_w], fill=gold)

    # Status indicator dot in bottom-right corner
    dot_colors = {
        "online": (74, 222, 128, 255),    # Green
        "offline": (239, 68, 68, 255),    # Red
        "syncing": (56, 189, 248, 255),   # Sky blue
        "waiting": (251, 191, 36, 255),   # Amber
    }
    dot_color = dot_colors.get(status, dot_colors["waiting"])
    dot_r = int(size * 0.16)
    cx = size - dot_r - 3
    cy = size - dot_r - 3
    draw.ellipse(
        [cx - dot_r, cy - dot_r, cx + dot_r, cy + dot_r],
        fill=dot_color,
        outline=(15, 23, 42, 255),
        width=2,
    )
    return img


# -----------------------------------------------------------------------------
# Windows Start-With-Windows Registry Helper
# -----------------------------------------------------------------------------

def get_startup_command() -> str:
    if getattr(sys, "frozen", False):
        return f'"{Path(sys.executable).resolve()}"'
    pythonw = Path(sys.executable).resolve().with_name("pythonw.exe")
    exe = pythonw if pythonw.exists() else Path(sys.executable).resolve()
    return f'"{exe}" "{Path(__file__).resolve()}"'


def is_start_with_windows_enabled() -> bool:
    if os.name != "nt":
        return False
    try:
        import winreg  # type: ignore

        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, STARTUP_REG_PATH, 0, winreg.KEY_READ) as key:
            val, _ = winreg.QueryValueEx(key, STARTUP_REG_NAME)
            return bool(val)
    except OSError:
        return False


def set_start_with_windows(enabled: bool) -> bool:
    if os.name != "nt":
        return False
    try:
        import winreg  # type: ignore

        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, STARTUP_REG_PATH, 0, winreg.KEY_SET_VALUE) as key:
            if enabled:
                winreg.SetValueEx(key, STARTUP_REG_NAME, 0, winreg.REG_SZ, get_startup_command())
                log.info("Enabled Start with Windows.")
            else:
                try:
                    winreg.DeleteValue(key, STARTUP_REG_NAME)
                    log.info("Disabled Start with Windows.")
                except FileNotFoundError:
                    pass
        return True
    except OSError as exc:
        log.warning("Failed updating Windows startup entry: %s", exc)
        return False


# -----------------------------------------------------------------------------
# WoW: Forever Auto-Detection, Folder Picker & Persistent Config
# -----------------------------------------------------------------------------

def resolve_forever_dir(selected_path: Path) -> Optional[Path]:
    """Normalizes a user-selected WoW directory into the `_forever_` game directory."""
    p = selected_path.expanduser().resolve()
    if not p.exists() or not p.is_dir():
        return None

    child_forever = p / "_forever_"
    if child_forever.is_dir():
        return child_forever

    for candidate in (p, *p.parents):
        if candidate.name.lower() == "_forever_":
            return candidate
        if (candidate / "WTF").is_dir() and (candidate / "Interface").is_dir():
            return candidate

    if (p / "WTF").is_dir() or (p / "Interface").is_dir():
        return p
    return None


def detect_wow_forever_dirs() -> List[Path]:
    """Auto-detects installed WoW: Forever (`_forever_`) folders via Registry & common paths."""
    candidates: List[Path] = []
    seen: Set[str] = set()

    def _add_if_valid(raw_path: Path) -> None:
        resolved = resolve_forever_dir(raw_path)
        if resolved is not None:
            key = str(resolved).lower()
            if key not in seen:
                seen.add(key)
                candidates.append(resolved)

    if os.name == "nt":
        try:
            import winreg  # type: ignore

            reg_paths = [
                (winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\WOW6432Node\Blizzard Entertainment\World of Warcraft"),
                (winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\Blizzard Entertainment\World of Warcraft"),
                (winreg.HKEY_CURRENT_USER, r"SOFTWARE\Blizzard Entertainment\World of Warcraft"),
            ]
            for hive, subkey in reg_paths:
                try:
                    with winreg.OpenKey(hive, subkey) as key:
                        install_path, _ = winreg.QueryValueEx(key, "InstallPath")
                        if install_path:
                            _add_if_valid(Path(install_path))
                            _add_if_valid(Path(install_path).parent)
                except OSError:
                    continue
        except Exception:
            pass

    relative_roots = [
        r"Program Files (x86)\World of Warcraft\_forever_",
        r"Program Files\World of Warcraft\_forever_",
        r"World of Warcraft\_forever_",
        r"Games\World of Warcraft\_forever_",
        r"Blizzard\World of Warcraft\_forever_",
    ]
    for drive in ("C", "D", "E", "F", "G", "H"):
        drive_root = Path(f"{drive}:\\")
        if not drive_root.exists():
            continue
        for rel in relative_roots:
            _add_if_valid(drive_root / rel)

    return candidates


def find_wow_accounts(forever_dir: Path) -> List[str]:
    """Lists WoW account folders in WTF\\Account, prioritizing accounts with ForeverAH.lua."""
    account_root = forever_dir / "WTF" / "Account"
    if not account_root.is_dir():
        return []

    accounts: List[Tuple[int, str]] = []
    for entry in account_root.iterdir():
        if not entry.is_dir():
            continue
        if entry.name.lower() == "savedvariables":
            continue
        has_fah = 0 if (entry / "SavedVariables" / "ForeverAH.lua").exists() else 1
        accounts.append((has_fah, entry.name))

    accounts.sort(key=lambda item: (item[0], item[1].lower()))
    return [name for _, name in accounts]


def build_paths_from_forever_dir(forever_dir: Path, account: str) -> Tuple[Path, Path]:
    saved_vars = forever_dir / "WTF" / "Account" / account / "SavedVariables" / "ForeverAH.lua"
    shared_data = forever_dir / "Interface" / "AddOns" / "ForeverAH" / "SharedData.lua"
    return saved_vars, shared_data


def load_config(config_path: Path) -> Dict[str, Any]:
    if not config_path.exists():
        return {}
    try:
        data = json.loads(config_path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception as exc:
        log.warning("Could not read config %s: %s", config_path, exc)
        return {}


def save_config(config_path: Path, config: Dict[str, Any]) -> None:
    config_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = config_path.with_suffix(".tmp")
    tmp_path.write_text(json.dumps(config, indent=2), encoding="utf-8")
    os.replace(tmp_path, config_path)


def _init_tk_root():
    try:
        import tkinter as tk

        root = tk.Tk()
        root.withdraw()
        try:
            root.attributes("-topmost", True)
        except Exception:
            pass
        return root
    except Exception:
        return None


def _prompt_select_account_gui(root, accounts: List[str]) -> Optional[str]:
    import tkinter as tk

    selected: Dict[str, Optional[str]] = {"value": None}
    win = tk.Toplevel(root)
    win.title("ForeverAH Setup - Select WoW Account")
    win.resizable(False, False)
    win.attributes("-topmost", True)

    frame = tk.Frame(win, padx=16, pady=14)
    frame.pack(fill="both", expand=True)

    tk.Label(
        frame,
        text="Multiple WoW accounts were found in WTF\\Account.\nSelect the account you want ForeverAH to sync:",
        justify="left",
    ).pack(anchor="w", pady=(0, 8))

    choice_var = tk.StringVar(value=accounts[0])
    for acc in accounts:
        tk.Radiobutton(frame, text=acc, variable=choice_var, value=acc).pack(anchor="w")

    def on_ok() -> None:
        selected["value"] = choice_var.get()
        win.destroy()

    def on_cancel() -> None:
        selected["value"] = None
        win.destroy()

    btn_row = tk.Frame(frame, pady=10)
    btn_row.pack(fill="x")
    tk.Button(btn_row, text="Continue", width=12, command=on_ok).pack(side="right", padx=(6, 0))
    tk.Button(btn_row, text="Cancel", width=10, command=on_cancel).pack(side="right")

    win.protocol("WM_DELETE_WINDOW", on_cancel)
    win.update_idletasks()
    win.grab_set()
    root.wait_window(win)
    return selected["value"]


def run_interactive_setup(
    config_path: Path,
    api_base: str = API_BASE,
    poll_seconds: int = POLL_SECONDS,
    exit_on_cancel: bool = True,
) -> Optional[Dict[str, Any]]:
    """Guides the user through selecting their WoW: Forever folder & account and saves config."""
    log.info("Running ForeverAH folder & account setup...")
    tk_root = _init_tk_root()
    forever_dir: Optional[Path] = None

    def _cancel(msg: str) -> None:
        if exit_on_cancel:
            raise SystemExit(msg)

    try:
        detected = detect_wow_forever_dirs()

        if tk_root is not None:
            from tkinter import filedialog, messagebox

            if detected:
                use_detected = messagebox.askyesno(
                    "ForeverAH Setup",
                    f"Detected World of Warcraft: Forever at:\n\n{detected[0]}\n\nUse this folder?",
                    parent=tk_root,
                )
                if use_detected:
                    forever_dir = detected[0]

            while forever_dir is None:
                picked = filedialog.askdirectory(
                    parent=tk_root,
                    title="Select your World of Warcraft or _forever_ installation folder",
                    mustexist=True,
                )
                if not picked:
                    _cancel("Setup cancelled by user.")
                    return None
                resolved = resolve_forever_dir(Path(picked))
                if resolved is not None:
                    forever_dir = resolved
                else:
                    retry = messagebox.askretrycancel(
                        "Invalid WoW Folder",
                        "Could not find a WoW: Forever installation (_forever_, WTF, or Interface) in:\n\n"
                        f"{picked}\n\nPlease select your 'World of Warcraft' or '_forever_' folder.",
                        parent=tk_root,
                    )
                    if not retry:
                        _cancel("Setup cancelled by user.")
                        return None
        elif sys.stdin is not None:
            if detected:
                print(f"\nDetected WoW: Forever at: {detected[0]}")
                ans = input("Use this folder? [Y/n]: ").strip().lower()
                if ans in ("", "y", "yes"):
                    forever_dir = detected[0]

            while forever_dir is None:
                raw = input("Enter path to your 'World of Warcraft' or '_forever_' folder: ").strip().strip('"')
                if not raw:
                    _cancel("Setup cancelled by user.")
                    return None
                resolved = resolve_forever_dir(Path(raw))
                if resolved is not None:
                    forever_dir = resolved
                else:
                    print(f"Invalid folder (missing _forever_, WTF, or Interface): {raw}")
        else:
            return None

        accounts = find_wow_accounts(forever_dir)
        account: Optional[str] = None
        if len(accounts) == 1:
            account = accounts[0]
            log.info("Auto-selected WoW account folder: %s", account)
        elif len(accounts) > 1:
            if tk_root is not None:
                account = _prompt_select_account_gui(tk_root, accounts)
            elif sys.stdin is not None:
                print("\nMultiple WoW accounts found:")
                for idx, acc in enumerate(accounts, start=1):
                    print(f"  {idx}. {acc}")
                sel = input(f"Select account [1-{len(accounts)}] (default 1): ").strip()
                choice_idx = int(sel) - 1 if sel.isdigit() and 1 <= int(sel) <= len(accounts) else 0
                account = accounts[choice_idx]
        else:
            if tk_root is not None:
                from tkinter import simpledialog

                account = simpledialog.askstring(
                    "ForeverAH Setup - Account Folder",
                    f"No account folders were found yet in:\n{forever_dir / 'WTF' / 'Account'}\n\n"
                    "Enter your WoW Account folder name (log into WoW once if unsure):",
                    parent=tk_root,
                )
            elif sys.stdin is not None:
                account = input("No accounts found in WTF\\Account. Enter your WoW Account folder name: ").strip()

        if not account or not account.strip():
            _cancel("Setup cancelled: no WoW account selected.")
            return None
        account = account.strip()

        saved_vars, shared_data = build_paths_from_forever_dir(forever_dir, account)
        config = {
            "wow_forever_dir": str(forever_dir),
            "account": account,
            "saved_vars_path": str(saved_vars),
            "shared_data_lua": str(shared_data),
            "api_base": api_base,
            "poll_seconds": poll_seconds,
        }
        save_config(config_path, config)

        addon_dir = shared_data.parent
        addon_note = ""
        if not addon_dir.exists():
            addon_note = (
                f"\n\nNote: {addon_dir} does not exist yet.\n"
                "Make sure to copy addon\\ForeverAH into Interface\\AddOns\\ForeverAH."
            )

        log.info("Saved configuration to %s", config_path)
        if tk_root is not None:
            from tkinter import messagebox

            messagebox.showinfo(
                "ForeverAH Setup Complete",
                f"Configured ForeverAH Sync!\n\n"
                f"WoW Folder: {forever_dir}\n"
                f"Account: {account}\n"
                f"Config saved to: {config_path}{addon_note}\n\n"
                f"ForeverAH Sync will now run quietly in your Windows System Tray.",
                parent=tk_root,
            )
        return config
    finally:
        if tk_root is not None:
            try:
                tk_root.destroy()
            except Exception:
                pass


def needs_first_run_setup(
    saved_vars_arg: Optional[str],
    shared_data_arg: Optional[str],
    config: Dict[str, Any],
) -> bool:
    """Determines whether we should launch the interactive setup wizard."""
    if saved_vars_arg or shared_data_arg:
        return False
    if os.environ.get("FOREVERAH_SAVED_VARS") or os.environ.get("FOREVERAH_SHARED_DATA"):
        return False

    if config.get("saved_vars_path") and config.get("shared_data_lua"):
        return False

    if "YOUR_ACCOUNT" not in SAVED_VARS_PATH and Path(SHARED_DATA_LUA).parent.exists():
        return False

    return True


# -----------------------------------------------------------------------------
# Persistent Agent State (Uploaded Scan IDs & Alert Deduplication)
# -----------------------------------------------------------------------------

class AgentState:
    """Persists uploaded scan IDs and sent alert keys without touching WoW SavedVariables."""

    def __init__(self, path: Path) -> None:
        self.path = path
        self.uploaded_scans: Set[str] = set()
        self.sent_alerts: Set[str] = set()
        self.load()

    def load(self) -> None:
        if not self.path.exists():
            return
        try:
            data = json.loads(self.path.read_text(encoding="utf-8"))
            self.uploaded_scans = set(data.get("uploaded_scans", []))
            self.sent_alerts = set(data.get("sent_alerts", []))
        except Exception as exc:
            log.warning("Could not load state file %s: %s", self.path, exc)

    def save(self) -> None:
        payload = {
            "uploaded_scans": sorted(self.uploaded_scans)[-500:],
            "sent_alerts": sorted(self.sent_alerts)[-2000:],
        }
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            tmp_path = self.path.with_suffix(".tmp")
            tmp_path.write_text(json.dumps(payload, indent=2), encoding="utf-8")
            os.replace(tmp_path, self.path)
        except Exception as exc:
            log.warning("Could not save state file %s: %s", self.path, exc)


# -----------------------------------------------------------------------------
# SavedVariables Lua Parsing (via slpp)
# -----------------------------------------------------------------------------

def parse_saved_variables(path: Path) -> Optional[Dict[str, Any]]:
    if not path.exists():
        log.debug("SavedVariables file not found yet: %s", path)
        return None
    try:
        raw = path.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        log.warning("Failed reading %s: %s", path, exc)
        return None

    match = re.search(r"ForeverAHDB\s*=\s*(\{.*)", raw, flags=re.DOTALL)
    if not match:
        log.warning("ForeverAHDB table not found in %s", path)
        return None

    table_src = match.group(1).strip()
    try:
        decoded = lua.decode(table_src)
    except Exception as exc:
        log.error("SLPP failed to parse ForeverAHDB: %s", exc)
        return None

    if not isinstance(decoded, dict):
        return None
    return decoded


def _iter_lua_sequence(obj: Any) -> Iterable[Any]:
    """Iterates a Lua array decoded by SLPP whether it became a list or an int-keyed dict."""
    if isinstance(obj, list):
        return obj
    if isinstance(obj, dict):
        def _sort_key(item: Tuple[Any, Any]) -> Tuple[int, str]:
            k = item[0]
            try:
                return (0, f"{int(k):012d}")
            except (TypeError, ValueError):
                return (1, str(k))

        return [v for _, v in sorted(obj.items(), key=_sort_key)]
    return []


def discover_markets(db: Dict[str, Any]) -> List[str]:
    markets: Set[str] = set()
    last_market = db.get("lastMarket")
    if isinstance(last_market, str) and last_market.strip():
        markets.add(last_market.strip())

    known = db.get("knownMarkets")
    if isinstance(known, dict):
        for k, v in known.items():
            if v and isinstance(k, str) and k.strip():
                markets.add(k.strip())

    for section_key in ("markets", "watchlist"):
        section = db.get(section_key)
        if isinstance(section, dict):
            for k in section.keys():
                if isinstance(k, str) and "-" in k:
                    markets.add(k.strip())

    for scan in _iter_lua_sequence(db.get("pendingScans")):
        if isinstance(scan, dict):
            m = scan.get("market")
            if isinstance(m, str) and m.strip():
                markets.add(m.strip())

    return sorted(markets)


# -----------------------------------------------------------------------------
# Lua 5.1 Serializer for SharedData.lua
# -----------------------------------------------------------------------------

def lua_quote(text: str) -> str:
    escaped = (
        str(text)
        .replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\r", "")
        .replace("\n", "\\n")
    )
    return f'"{escaped}"'


def _format_stat_lua(stat: Optional[Dict[str, Any]]) -> Optional[str]:
    if not isinstance(stat, dict):
        return None
    mn = stat.get("min")
    av = stat.get("avg")
    hi = stat.get("high")
    if mn is None or av is None or hi is None:
        return None
    return f"{{min={int(mn)},avg={int(av)},high={int(hi)}}}"


def _downsample_series_points(series: List[Dict[str, Any]], max_points: int = MAX_SERIES_POINTS) -> List[Dict[str, Any]]:
    valid = [pt for pt in series if isinstance(pt, dict) and "t" in pt and "p" in pt]
    n = len(valid)
    if n <= max_points or max_points <= 1:
        return valid[-max_points:] if max_points > 0 else []
    idxs = [round(i * (n - 1) / (max_points - 1)) for i in range(max_points)]
    return [valid[i] for i in idxs]


def render_shared_data_lua(markets_data: Dict[str, Dict[str, Any]]) -> str:
    """Renders valid Lua 5.1 source for AddOns/ForeverAH/SharedData.lua."""
    overall_updated = 0
    for payload in markets_data.values():
        ts = int(payload.get("updatedAt") or 0)
        if ts > overall_updated:
            overall_updated = ts
    if overall_updated == 0:
        overall_updated = int(time.time())

    lines: List[str] = [
        "-- Auto-generated by ForeverAH Companion App.",
        "-- Do not edit manually; overwritten automatically with community AH prices.",
        "ForeverAH_SharedData = {",
        f"    updatedAt = {overall_updated},",
        "    markets = {",
    ]

    for market in sorted(markets_data.keys()):
        payload = markets_data[market]
        mkt_updated = int(payload.get("updatedAt") or 0)
        items = payload.get("items") or {}
        lines.append(f"        [{lua_quote(market)}] = {{")
        lines.append(f"            updatedAt = {mkt_updated},")
        lines.append("            items = {")

        sorted_items: List[Tuple[int, Dict[str, Any]]] = []
        for raw_id, item_data in items.items():
            try:
                item_id = int(raw_id)
            except (TypeError, ValueError):
                continue
            if isinstance(item_data, dict):
                sorted_items.append((item_id, item_data))
        sorted_items.sort(key=lambda pair: pair[0])

        for item_id, item_data in sorted_items:
            fields: List[str] = []
            name = item_data.get("name")
            if name:
                fields.append(f"n={lua_quote(str(name))}")
            fields.append(f"c={int(item_data.get('current') or 0)}")
            fields.append(f"q={int(item_data.get('qty') or 0)}")
            fields.append(f"ts={int(item_data.get('ts') or mkt_updated)}")

            for key in ("h24", "d7", "d30"):
                stat_lua = _format_stat_lua(item_data.get(key))
                if stat_lua:
                    fields.append(f"{key}={stat_lua}")

            series = item_data.get("series") or []
            if isinstance(series, list) and series:
                pts = [
                    f"{{t={int(pt['t'])},p={int(pt['p'])}}}"
                    for pt in _downsample_series_points(series, MAX_SERIES_POINTS)
                ]
                if pts:
                    fields.append("series={" + ",".join(pts) + "}")

            lines.append(f"[{item_id}]={{" + ",".join(fields) + "},")

        lines.append("            },")
        lines.append("        },")

    lines.append("    },")
    lines.append("}")
    lines.append("")
    return "\n".join(lines)


def write_shared_data_atomic(target_path: Path, lua_source: str) -> None:
    target_path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix="SharedData_", suffix=".tmp", dir=str(target_path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(lua_source)
        os.replace(tmp_name, target_path)
    except Exception:
        if os.path.exists(tmp_name):
            os.remove(tmp_name)
        raise


# -----------------------------------------------------------------------------
# API Health Check & Notifications
# -----------------------------------------------------------------------------

def check_api_health(api_base: str, session: Optional[requests.Session] = None, timeout: float = 5.0) -> Tuple[bool, str]:
    """Checks GET /health on the ForeverAH API server."""
    http = session or requests.Session()
    url = f"{api_base.rstrip('/')}/health"
    try:
        resp = http.get(url, timeout=timeout)
        if resp.status_code == 200:
            return True, "ok"
        return False, f"HTTP {resp.status_code}"
    except Exception as exc:
        return False, str(exc)


def send_desktop_toast(title: str, message: str) -> bool:
    log.info("ALERT TOAST -> %s | %s", title, message)
    if plyer_notification is None:
        return False
    try:
        plyer_notification.notify(
            title=title[:64],
            message=message[:256],
            app_name="ForeverAH",
            timeout=10,
        )
        return True
    except Exception as exc:
        log.warning("Desktop notification failed (headless/OS restriction): %s", exc)
        return False


def extract_market_watchlist(db: Dict[str, Any], market: str) -> Dict[int, Dict[str, Any]]:
    raw_wl = db.get("watchlist")
    if not isinstance(raw_wl, dict):
        return {}

    market_wl = raw_wl.get(market)
    if not isinstance(market_wl, dict):
        return {}

    parsed: Dict[int, Dict[str, Any]] = {}
    for k, cfg in market_wl.items():
        try:
            item_id = int(k)
        except (TypeError, ValueError):
            continue
        if isinstance(cfg, dict):
            parsed[item_id] = cfg
    return parsed


def check_cross_user_alerts(
    db: Dict[str, Any],
    market: str,
    market_payload: Dict[str, Any],
    state: AgentState,
    notify_fn: Callable[[str, str], Any] = send_desktop_toast,
) -> List[Dict[str, Any]]:
    """Checks incoming community prices against the user's watchlist and triggers deduplicated alerts."""
    watchlist = extract_market_watchlist(db, market)
    if not watchlist:
        return []

    items = market_payload.get("items") or {}
    market_ts = int(market_payload.get("updatedAt") or 0)
    fired: List[Dict[str, Any]] = []

    for item_id, cfg in watchlist.items():
        item_data = items.get(str(item_id)) or items.get(item_id)
        if not isinstance(item_data, dict):
            continue

        current_price = int(item_data.get("current") or 0)
        if current_price <= 0:
            continue
        item_ts = int(item_data.get("ts") or market_ts)

        triggered_tiers: List[str] = []
        for field, label in (("h24", "24h HIGH"), ("d7", "7d HIGH"), ("d30", "30d HIGH")):
            if cfg.get(field):
                stat = item_data.get(field)
                if isinstance(stat, dict) and stat.get("high") and current_price >= int(stat["high"]):
                    triggered_tiers.append(label)

        if not triggered_tiers:
            continue

        alert_key = f"{market}:{item_id}:{item_ts}:{','.join(triggered_tiers)}"
        if alert_key in state.sent_alerts:
            continue

        item_name = str(item_data.get("name") or cfg.get("name") or f"Item #{item_id}")
        tiers_str = ", ".join(triggered_tiers)
        title = f"ForeverAH Price High ({market})"
        msg = f"{item_name} hit {tiers_str}! Current: {format_gold(current_price)}"
        notify_fn(title, msg)

        state.sent_alerts.add(alert_key)
        fired.append(
            {
                "market": market,
                "item_id": item_id,
                "item_name": item_name,
                "current": current_price,
                "tiers": triggered_tiers,
                "ts": item_ts,
            }
        )

    return fired


# -----------------------------------------------------------------------------
# Upload & Sync Cycle
# -----------------------------------------------------------------------------

def upload_pending_scans(
    db: Dict[str, Any],
    api_base: str,
    state: AgentState,
    session: requests.Session,
    username: str = "",
) -> Tuple[int, bool]:
    pending = _iter_lua_sequence(db.get("pendingScans"))
    uploaded_count = 0
    had_error = False

    for scan in pending:
        if not isinstance(scan, dict):
            continue
        market = scan.get("market")
        ts = scan.get("ts")
        raw_items = scan.get("items")
        if not market or not ts or not isinstance(raw_items, dict):
            continue

        scan_id = str(scan.get("id") or f"{market}-{int(ts)}")
        if scan_id in state.uploaded_scans:
            continue

        items_list: List[Dict[str, Any]] = []
        for k, v in raw_items.items():
            try:
                item_id = int(k)
            except (TypeError, ValueError):
                continue
            if not isinstance(v, dict):
                continue
            min_price = int(v.get("p") or v.get("min_price") or 0)
            qty = int(v.get("q") or v.get("qty") or 0)
            name = v.get("n") or v.get("name")
            if item_id > 0 and min_price > 0:
                entry: Dict[str, Any] = {
                    "item_id": item_id,
                    "min_price": min_price,
                    "qty": max(0, qty),
                }
                if name:
                    entry["name"] = str(name)
                items_list.append(entry)

        if not items_list:
            state.uploaded_scans.add(scan_id)
            continue

        url = f"{api_base.rstrip('/')}/api/upload"
        payload: Dict[str, Any] = {"market": str(market), "ts": int(ts), "items": items_list}
        req_headers: Dict[str, str] = {}
        clean_user = username.strip()[:64] if username else ""
        if clean_user:
            payload["username"] = clean_user
            req_headers["X-ForeverAH-User"] = clean_user
        try:
            resp = session.post(url, json=payload, headers=req_headers, timeout=20)
            if resp.status_code == 400:
                # Permanent rejection (e.g., scan timestamp older than server's 30m window):
                # mark skipped so we don't retry forever and trip rate limits.
                state.uploaded_scans.add(scan_id)
                log.warning("Skipped rejected/expired scan %s (HTTP 400): %s", scan_id, resp.text)
                continue
            if resp.status_code == 429:
                log.warning("Upload rate-limited for scan %s (HTTP 429); will retry later.", scan_id)
                continue
            resp.raise_for_status()
            state.uploaded_scans.add(scan_id)
            uploaded_count += 1
            log.info(
                "Uploaded scan %s (%d items) -> %s",
                scan_id,
                len(items_list),
                resp.json(),
            )
        except Exception as exc:
            had_error = True
            log.error("Failed uploading scan %s to %s: %s", scan_id, url, exc)

    return uploaded_count, had_error


def sync_once(
    saved_vars_path: Path,
    shared_data_path: Path,
    api_base: str,
    state: AgentState,
    session: Optional[requests.Session] = None,
    notify_fn: Callable[[str, str], Any] = send_desktop_toast,
    market_cache: Optional[Dict[str, Dict[str, Any]]] = None,
    force_refresh: bool = False,
    username: str = "",
) -> Dict[str, Any]:
    http = session or requests.Session()
    cache = market_cache if market_cache is not None else {}

    api_ok, health_detail = check_api_health(api_base, session=http, timeout=10.0)
    if not api_ok:
        log.warning("ForeverAH API server is offline at %s (%s)", api_base, health_detail)
        return {
            "status": "api_offline",
            "api_online": False,
            "error": health_detail,
            "uploaded": 0,
            "markets_synced": 0,
            "written": False,
            "alerts": [],
        }

    db = parse_saved_variables(saved_vars_path)
    if db is None:
        return {
            "status": "no_saved_vars",
            "api_online": True,
            "uploaded": 0,
            "markets_synced": 0,
            "written": False,
            "alerts": [],
        }

    uploaded, upload_err = upload_pending_scans(db, api_base, state, http, username=username)
    markets = discover_markets(db)

    fetched: Dict[str, Dict[str, Any]] = {}
    all_alerts: List[Dict[str, Any]] = []
    fetch_err = False
    any_changed = False
    file_missing = not shared_data_path.exists()

    for market in markets:
        url = f"{api_base.rstrip('/')}/api/prices/{quote(market, safe='')}"
        entry = cache.get(market) or {}
        req_headers: Dict[str, str] = {}
        params: Dict[str, Any] = {}
        if not force_refresh and not file_missing:
            prev_ts = int(entry.get("updatedAt") or 0)
            if prev_ts > 0:
                params["since"] = prev_ts
            prev_etag = entry.get("etag")
            if prev_etag:
                req_headers["If-None-Match"] = str(prev_etag)
        try:
            resp = http.get(url, headers=req_headers, params=params, timeout=25)
            if resp.status_code == 304:
                cached_data = entry.get("data")
                if isinstance(cached_data, dict):
                    fetched[market] = cached_data
                continue
            resp.raise_for_status()
            data = resp.json()
            new_ts = int(data.get("updatedAt") or 0)
            old_ts = int(entry.get("updatedAt") or 0)
            if new_ts != old_ts or "data" not in entry or force_refresh or file_missing:
                any_changed = True
            cache[market] = {
                "updatedAt": new_ts,
                "etag": resp.headers.get("ETag"),
                "data": data,
            }
            fetched[market] = data
            alerts = check_cross_user_alerts(db, market, data, state, notify_fn=notify_fn)
            all_alerts.extend(alerts)
        except Exception as exc:
            fetch_err = True
            log.error("Failed fetching community prices for %s from %s: %s", market, url, exc)

    wrote_file = False
    if fetched and (any_changed or force_refresh or file_missing):
        lua_source = render_shared_data_lua(fetched)
        write_shared_data_atomic(shared_data_path, lua_source)
        wrote_file = True
        log.info(
            "Wrote SharedData.lua (%d market(s), %d bytes) -> %s",
            len(fetched),
            len(lua_source.encode("utf-8")),
            shared_data_path,
        )

    state.save()
    return {
        "status": "api_error" if (upload_err or fetch_err) else "ok",
        "api_online": True,
        "uploaded": uploaded,
        "markets_synced": len(fetched),
        "written": wrote_file,
        "alerts": all_alerts,
    }


# -----------------------------------------------------------------------------
# System Tray Application & Dark Status/Log Viewer Window
# -----------------------------------------------------------------------------

class ForeverAHTrayApp:
    """Runs ForeverAH sync quietly in the Windows System Tray with live API health status."""

    def __init__(
        self,
        sv_path: Path,
        sd_path: Path,
        api_base: str,
        poll_seconds: int,
        config_path: Path,
        state: AgentState,
        username: str = "",
    ) -> None:
        self.lock = threading.Lock()
        self.sv_path = sv_path
        self.sd_path = sd_path
        self.api_base = api_base
        self.poll_seconds = max(5, poll_seconds)
        self.config_path = config_path
        self.state = state
        self.username = username.strip()[:64]

        self.stop_event = threading.Event()
        self.wake_event = threading.Event()
        self.session = requests.Session()
        self._market_cache: Dict[str, Dict[str, Any]] = {}
        self._manual_sync_requested = False

        self.api_online: Optional[bool] = None
        self.status_line = "Starting..."
        self.last_sync_str = "Never"
        self.icon = None
        self._log_window_open = False

    def _notify(self, title: str, message: str) -> None:
        log.info("NOTIFICATION -> %s | %s", title, message)
        if self.icon is not None:
            try:
                self.icon.notify(message[:240], title[:64])
                return
            except Exception as exc:
                log.debug("Tray icon notify fallback to plyer: %s", exc)
        send_desktop_toast(title, message)

    def _update_tray_visuals(self, badge: str) -> None:
        if self.icon is None:
            return
        try:
            img = create_tray_icon_image(badge)
            if img is not None:
                self.icon.icon = img
            api_txt = "Online" if self.api_online else ("OFFLINE" if self.api_online is False else "Checking")
            self.icon.title = f"ForeverAH Sync — API: {api_txt} | {self.status_line}"[:127]
            self.icon.update_menu()
        except Exception as exc:
            log.debug("Could not refresh tray icon visuals: %s", exc)

    def _run_cycle(self) -> None:
        with self.lock:
            sv = self.sv_path
            sd = self.sd_path
            api = self.api_base
            user = self.username

        manual = self._manual_sync_requested
        self._manual_sync_requested = False

        self._update_tray_visuals("syncing")
        result = sync_once(
            saved_vars_path=sv,
            shared_data_path=sd,
            api_base=api,
            state=self.state,
            session=self.session,
            notify_fn=self._notify,
            market_cache=self._market_cache,
            force_refresh=manual,
            username=user,
        )

        prev_online = self.api_online
        now_online = bool(result.get("api_online"))
        self.api_online = now_online
        now_clock = time.strftime("%H:%M:%S")

        if not now_online:
            self.status_line = f"API Offline ({now_clock})"
            self._update_tray_visuals("offline")
            # Notify once on initial offline detection or transition from online -> offline
            if prev_online is not False:
                self._notify(
                    "ForeverAH API Offline",
                    f"Cannot reach {api}. Start server.py or check your internet connection.",
                )
            return

        if prev_online is False:
            self._notify(
                "ForeverAH API Connected",
                f"Reconnected to {api}. Community price sync resumed.",
            )

        self.last_sync_str = now_clock
        if result["status"] == "no_saved_vars":
            self.status_line = "Waiting for first WoW scan (/reload)"
            self._update_tray_visuals("waiting")
        else:
            mkts = result.get("markets_synced", 0)
            if result.get("written"):
                self.status_line = f"Synced {mkts} market(s) at {now_clock}"
            elif mkts > 0:
                self.status_line = f"Up to date ({mkts} market(s)) at {now_clock}"
            else:
                self.status_line = f"No market data yet at {now_clock}"
            self._update_tray_visuals("online")

    def _poll_loop(self) -> None:
        log.info("ForeverAH System Tray background loop started.")
        while not self.stop_event.is_set():
            try:
                self._run_cycle()
            except Exception as exc:
                log.error("Unexpected sync error: %s", exc)
            # Wait for poll_seconds or wake_event ("Sync Now") or stop_event
            triggered = self.wake_event.wait(timeout=self.poll_seconds)
            if triggered:
                self.wake_event.clear()

    def _on_sync_now(self, _icon=None, _item=None) -> None:
        log.info("Manual sync requested from system tray.")
        self._manual_sync_requested = True
        self.wake_event.set()

    def _on_set_username(self, _icon=None, _item=None) -> None:
        def _worker() -> None:
            tk_root = _init_tk_root()
            try:
                if tk_root is None:
                    return
                from tkinter import simpledialog

                with self.lock:
                    cur = self.username
                val = simpledialog.askstring(
                    "ForeverAH Username",
                    "Enter your username (shown in backend upload logs):",
                    initialvalue=cur,
                    parent=tk_root,
                )
                if val and val.strip():
                    clean = val.strip()[:64]
                    with self.lock:
                        self.username = clean
                    cfg = load_config(self.config_path)
                    cfg["username"] = clean
                    save_config(self.config_path, cfg)
                    log.info("Username updated to: %s", clean)
            finally:
                if tk_root is not None:
                    try:
                        tk_root.destroy()
                    except Exception:
                        pass

        threading.Thread(target=_worker, daemon=True).start()

    def _on_reconfigure(self, _icon=None, _item=None) -> None:
        def _worker() -> None:
            with self.lock:
                api = self.api_base
                poll = self.poll_seconds
            new_cfg = run_interactive_setup(
                config_path=self.config_path,
                api_base=api,
                poll_seconds=poll,
                exit_on_cancel=False,
            )
            if new_cfg:
                with self.lock:
                    self.sv_path = Path(new_cfg["saved_vars_path"])
                    self.sd_path = Path(new_cfg["shared_data_lua"])
                    self.api_base = str(new_cfg.get("api_base") or self.api_base)
                self.wake_event.set()

        threading.Thread(target=_worker, daemon=True).start()

    def _on_open_folder(self, _icon=None, _item=None) -> None:
        folder = str(app_base_dir())
        try:
            if os.name == "nt":
                os.startfile(folder)  # type: ignore[attr-defined]
            else:
                subprocess.Popen(["xdg-open", folder])
        except Exception as exc:
            log.warning("Could not open config folder %s: %s", folder, exc)

    def _on_toggle_startup(self, _icon=None, _item=None) -> None:
        target = not is_start_with_windows_enabled()
        set_start_with_windows(target)
        if self.icon is not None:
            self.icon.update_menu()

    def _on_view_logs(self, _icon=None, _item=None) -> None:
        if self._log_window_open:
            return

        def _show_window() -> None:
            self._log_window_open = True
            try:
                import tkinter as tk
                from tkinter.scrolledtext import ScrolledText

                win = tk.Tk()
                win.title("ForeverAH Sync — Status & Logs")
                win.geometry("720x420")
                win.configure(bg="#0b1120")

                with self.lock:
                    api_str = self.api_base
                    sv_str = str(self.sv_path)
                    sd_str = str(self.sd_path)

                header = tk.Frame(win, bg="#111827", padx=12, pady=10)
                header.pack(fill="x")

                api_lbl = tk.Label(
                    header,
                    text="",
                    fg="#fbbf24",
                    bg="#111827",
                    font=("Segoe UI", 10, "bold"),
                )
                api_lbl.pack(anchor="w")

                status_lbl = tk.Label(
                    header,
                    text="",
                    fg="#cbd5e1",
                    bg="#111827",
                    font=("Segoe UI", 9),
                )
                status_lbl.pack(anchor="w")

                sv_lbl = tk.Label(
                    header,
                    text=f"SavedVariables: {sv_str}",
                    fg="#94a3b8",
                    bg="#111827",
                    font=("Consolas", 8),
                )
                sv_lbl.pack(anchor="w")

                sd_lbl = tk.Label(
                    header,
                    text=f"SharedData.lua: {sd_str}",
                    fg="#94a3b8",
                    bg="#111827",
                    font=("Consolas", 8),
                )
                sd_lbl.pack(anchor="w")

                text_box = ScrolledText(
                    win,
                    bg="#0f172a",
                    fg="#e2e8f0",
                    insertbackground="#38bdf8",
                    font=("Consolas", 9),
                    relief="flat",
                    padx=8,
                    pady=8,
                )
                text_box.pack(fill="both", expand=True, padx=10, pady=(8, 6))

                last_rendered = {"count": -1, "last_line": ""}

                def refresh_text(force_logs: bool = False) -> None:
                    with self.lock:
                        cur_api = self.api_base
                        cur_sv = str(self.sv_path)
                        cur_sd = str(self.sd_path)

                    if self.api_online is True:
                        a_text, a_color = f"API Server: ONLINE ({cur_api})", "#4ade80"
                    elif self.api_online is False:
                        a_text, a_color = f"API Server: OFFLINE ({cur_api})", "#f87171"
                    else:
                        a_text, a_color = f"API Server: CHECKING ({cur_api})", "#fbbf24"

                    api_lbl.configure(text=a_text, fg=a_color)
                    status_lbl.configure(text=f"Status: {self.status_line}")
                    sv_lbl.configure(text=f"SavedVariables: {cur_sv}")
                    sd_lbl.configure(text=f"SharedData.lua: {cur_sd}")

                    lines = log_buffer.get_lines()
                    tail = lines[-1] if lines else ""
                    if force_logs or len(lines) != last_rendered["count"] or tail != last_rendered["last_line"]:
                        last_rendered["count"] = len(lines)
                        last_rendered["last_line"] = tail
                        text_box.configure(state="normal")
                        text_box.delete("1.0", "end")
                        text_box.insert("end", "\n".join(lines) if lines else "No log entries yet.")
                        text_box.see("end")
                        text_box.configure(state="disabled")

                def auto_refresh() -> None:
                    if win.winfo_exists():
                        refresh_text(force_logs=False)
                        win.after(2000, auto_refresh)

                refresh_text(force_logs=True)
                win.after(2000, auto_refresh)

                btn_bar = tk.Frame(win, bg="#0b1120", padx=10, pady=6)
                btn_bar.pack(fill="x")
                tk.Button(
                    btn_bar,
                    text="Sync Now",
                    command=lambda: (self._on_sync_now(), win.after(800, lambda: refresh_text(True))),
                    bg="#1e293b",
                    fg="#f8fafc",
                    relief="flat",
                    padx=12,
                ).pack(side="left")
                tk.Button(
                    btn_bar,
                    text="Refresh Logs",
                    command=lambda: refresh_text(True),
                    bg="#1e293b",
                    fg="#f8fafc",
                    relief="flat",
                    padx=12,
                ).pack(side="left", padx=8)
                tk.Button(
                    btn_bar,
                    text="Close",
                    command=win.destroy,
                    bg="#1e293b",
                    fg="#f8fafc",
                    relief="flat",
                    padx=12,
                ).pack(side="right")

                win.mainloop()
            except Exception as exc:
                log.warning("Could not open status/log viewer: %s", exc)
            finally:
                self._log_window_open = False

        threading.Thread(target=_show_window, daemon=True).start()

    def _on_quit(self, icon=None, _item=None) -> None:
        log.info("Quitting ForeverAH Sync Companion.")
        self.stop_event.set()
        self.wake_event.set()
        if icon is not None:
            icon.stop()

    def run(self) -> None:
        if pystray is None or Image is None:
            raise RuntimeError("pystray/Pillow not installed; run with --no-tray for console mode.")

        def _api_status_text(_item) -> str:
            if self.api_online is True:
                return f"API: Online ({self.api_base})"
            if self.api_online is False:
                return f"API: OFFLINE ({self.api_base})"
            return f"API: Checking ({self.api_base})"

        menu = pystray.Menu(
            pystray.MenuItem(_api_status_text, None, enabled=False),
            pystray.MenuItem(lambda _item: f"Status: {self.status_line}", None, enabled=False),
            pystray.Menu.SEPARATOR,
            pystray.MenuItem("Sync Now", self._on_sync_now),
            pystray.MenuItem("View Status & Logs", self._on_view_logs, default=True),
            pystray.MenuItem("Set Username...", self._on_set_username),
            pystray.MenuItem("Change WoW Folder / Account...", self._on_reconfigure),
            pystray.MenuItem("Open Config & Log Folder", self._on_open_folder),
            pystray.Menu.SEPARATOR,
            pystray.MenuItem(
                "Start with Windows",
                self._on_toggle_startup,
                checked=lambda _item: is_start_with_windows_enabled(),
            ),
            pystray.MenuItem("Quit", self._on_quit),
        )

        self.icon = pystray.Icon(
            "ForeverAH_Sync",
            create_tray_icon_image("waiting"),
            "ForeverAH Sync — Starting...",
            menu,
        )

        worker = threading.Thread(target=self._poll_loop, daemon=True)
        worker.start()

        self.icon.run()


def run_console_loop(
    sv_path: Path,
    sd_path: Path,
    api_base: str,
    poll_seconds: int,
    state: AgentState,
    username: str = "",
) -> None:
    session = requests.Session()
    market_cache: Dict[str, Dict[str, Any]] = {}
    prev_online: Optional[bool] = None
    try:
        while True:
            result = sync_once(
                sv_path,
                sd_path,
                api_base,
                state,
                session=session,
                market_cache=market_cache,
                username=username,
            )
            now_online = bool(result.get("api_online"))
            if not now_online and prev_online is not False:
                send_desktop_toast(
                    "ForeverAH API Offline",
                    f"Cannot reach {api_base}. Start server.py or check your connection.",
                )
            elif now_online and prev_online is False:
                send_desktop_toast(
                    "ForeverAH API Connected",
                    f"Reconnected to {api_base}. Community price sync resumed.",
                )
            prev_online = now_online
            time.sleep(max(5, poll_seconds))
    except KeyboardInterrupt:
        log.info("Stopping ForeverAH Sync Companion.")


def main() -> None:
    parser = argparse.ArgumentParser(description="ForeverAH background sync companion app")
    parser.add_argument(
        "--setup",
        "--reconfigure",
        dest="setup",
        action="store_true",
        help="Launch interactive WoW: Forever folder & account picker",
    )
    parser.add_argument("--config", default=str(default_config_path()), help="Path to foreverah_config.json")
    parser.add_argument("--saved-vars", default=None, help="Override SavedVariables\\ForeverAH.lua path")
    parser.add_argument("--shared-data", default=None, help="Override AddOns\\ForeverAH\\SharedData.lua path")
    parser.add_argument("--api-base", default=None, help="Override central API base URL")
    parser.add_argument("--username", default=None, help="Username sent with uploads for backend logs")
    parser.add_argument("--poll-seconds", type=int, default=None, help="Override poll interval in seconds")
    parser.add_argument("--state-file", default=str(default_state_path()))
    parser.add_argument("--once", action="store_true", help="Run a single sync cycle and exit")
    parser.add_argument("--no-tray", action="store_true", help="Run in foreground console mode without system tray")
    args = parser.parse_args()

    config_path = Path(args.config)
    config = load_config(config_path)

    if args.setup or needs_first_run_setup(args.saved_vars, args.shared_data, config):
        new_cfg = run_interactive_setup(
            config_path=config_path,
            api_base=args.api_base or os.environ.get("FOREVERAH_API_BASE") or config.get("api_base") or API_BASE,
            poll_seconds=args.poll_seconds
            or int(os.environ.get("FOREVERAH_POLL_SECONDS") or config.get("poll_seconds") or POLL_SECONDS),
        )
        if new_cfg:
            config = new_cfg

    sv_path = Path(
        args.saved_vars
        or os.environ.get("FOREVERAH_SAVED_VARS")
        or config.get("saved_vars_path")
        or SAVED_VARS_PATH
    )
    sd_path = Path(
        args.shared_data
        or os.environ.get("FOREVERAH_SHARED_DATA")
        or config.get("shared_data_lua")
        or SHARED_DATA_LUA
    )
    api_base = str(
        args.api_base
        or os.environ.get("FOREVERAH_API_BASE")
        or config.get("api_base")
        or API_BASE
    )
    poll_seconds = int(
        args.poll_seconds
        or os.environ.get("FOREVERAH_POLL_SECONDS")
        or config.get("poll_seconds")
        or POLL_SECONDS
    )
    username = str(
        args.username
        or os.environ.get("FOREVERAH_USERNAME")
        or config.get("username")
        or ""
    ).strip()[:64]

    state = AgentState(Path(args.state_file))

    log.info("Starting ForeverAH Sync Companion")
    log.info("  Username:       %s", username or "(not set)")
    log.info("  SavedVariables: %s", sv_path)
    log.info("  SharedData.lua: %s", sd_path)
    log.info("  API Base:       %s", api_base)
    log.info("  Poll Interval:  %ds", poll_seconds)

    if args.once:
        sync_once(sv_path, sd_path, api_base, state, username=username)
        return

    if not args.no_tray and pystray is not None and Image is not None:
        tray_app = ForeverAHTrayApp(
            sv_path=sv_path,
            sd_path=sd_path,
            api_base=api_base,
            poll_seconds=poll_seconds,
            config_path=config_path,
            state=state,
            username=username,
        )
        tray_app.run()
    else:
        run_console_loop(sv_path, sd_path, api_base, poll_seconds, state, username=username)


if __name__ == "__main__":
    main()
