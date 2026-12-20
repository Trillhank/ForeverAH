# ForeverAH

A lightweight **World of Warcraft: Forever** Auction House price tracker, community sync app, and price-high alert suite (`Interface: 16001` / `camelot`).

## Features
- **Dark-Themed Market Browser (`/fah`)**: Auto-opens at the Auction House (toggleable), searchable item list, `24h` / `7d` / `30d` Min / Avg / High stats, and an interactive line graph with hover tooltips.
- **Item Tooltip Prices**: Shows current buyout, quantity, and `24h` / `7d` / `30d` price history right on item tooltips.
- **Price Monitor & Watchlist (`/fah watch`)**: Drag and drop items from your bags (or search by name/itemID) to track **24h HIGH**, **7d HIGH**, and **30d HIGH** alerts with in-game Raid Warning banners, sound, and instant desktop toast notifications.
- **Live AH Updates & Optional Full Scan**: Updates item prices when you search or open items in the AH. Manual full AH scanning includes a live progress bar & percentage (`Auto-Scan` defaults to `OFF` so it never conflicts with Auctionator/TSM/Auctioneer).
- **Silent Windows System Tray Companion**: Runs in the background with no open terminal window, auto-detects your WoW: Forever folder and account, syncs community prices to `SharedData.lua`, and alerts you if the sync server goes offline.

## Quick Setup
1. **Install the Addon:** Copy `addon/ForeverAH` into:
   ```text
   World of Warcraft\_forever_\Interface\AddOns\ForeverAH\
   ```
2. **Start the Sync App:** Run `ForeverAH_Sync.exe` (or `Start_ForeverAH_Sync.vbs` to launch silently via signed Python). On first run, it auto-detects your WoW: Forever install and `WTF\Account` folder and sits quietly in your Windows System Tray.
3. **Sync In-Game:** Log into WoW: Forever and run `/reload` once so WoW registers your Region, Ruleset, and Faction. Wait ~30 seconds (or right-click the tray icon → **Sync Now**), then `/reload` once more to load live community prices.

## In-Game Commands
| Command | Action |
|---|---|
| `/fah` | Open or close the Market Browser |
| `/fah watch` | Open or close the Price Monitor & Watchlist |
| `/fah scan` | Run a manual full Auction House scan |
| `/fah autoscan` | Toggle Auto-Scan on AH open |
| `/fah autoopen` | Toggle Auto-Open browser on AH open |
| `/fah ruleset <mode>` | Override ruleset (`pvp`, `normal`, `rp`, `rppvp`, `hardcore`, `auto`) |
| `/fah status` | Show addon version, market key, item count, and sync status |

## Code Signing Policy
Free code signing for Windows releases is being applied for through [SignPath.io](https://signpath.io/), using a certificate provided by the [SignPath Foundation](https://signpath.org/).

## License
Released under the [MIT License](LICENSE).
