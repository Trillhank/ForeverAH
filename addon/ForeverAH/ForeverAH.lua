-- ForeverAH.lua
-- Core scanning, rolling 30-day storage, realm/faction auto-detection,
-- tooltip integration, watchlist management, and alert engine for WoW: Forever.

ForeverAH = ForeverAH or {}
local FAH = ForeverAH

FAH.VERSION = "0.3-beta"
FAH.SCAN_COOLDOWN = 900         -- 15 minutes (Blizzard ReplicateItems cooldown)
FAH.SECONDS_24H = 86400
FAH.SECONDS_7D = 604800
FAH.SECONDS_30D = 2592000
FAH.RAID_WARNING_SOUND = 8959
FAH.MAX_PENDING_SCANS = 20
FAH.SCAN_CHUNK_SIZE = 500
FAH.DEFAULT_ICON = 134400       -- INV_Misc_QuestionMark

FAH.ahOpen = false
FAH.openedByAH = false
FAH.scanning = false
FAH.scanRequested = false
FAH.scanProgress = 0
FAH.scanProcessed = 0
FAH.scanTotal = 0
FAH.pendingScanTimer = nil
FAH.currentMarket = nil
FAH.uiCallbacks = {}

-- ---------------------------------------------------------------------------
-- Utility & Formatting Helpers (Lua 5.1 compatible)
-- ---------------------------------------------------------------------------

function FAH:Print(msg)
    DEFAULT_CHAT_FRAME:AddMessage("|cff38bdf8[ForeverAH]|r " .. tostring(msg))
end

function FAH:FormatMoney(copper)
    if not copper or copper <= 0 then
        return "|cff94a3b8--|r"
    end
    copper = math.floor(copper + 0.5)
    local g = math.floor(copper / 10000)
    local s = math.floor((copper % 10000) / 100)
    local c = copper % 100
    if g > 0 then
        return string.format("|cffffd100%dg|r |cffc7c7cf%02ds|r |cffeda55f%02dc|r", g, s, c)
    elseif s > 0 then
        return string.format("|cffc7c7cf%ds|r |cffeda55f%02dc|r", s, c)
    else
        return string.format("|cffeda55f%dc|r", c)
    end
end

function FAH:FormatMoneyPlain(copper)
    if not copper or copper <= 0 then
        return "--"
    end
    copper = math.floor(copper + 0.5)
    local g = math.floor(copper / 10000)
    local s = math.floor((copper % 10000) / 100)
    local c = copper % 100
    if g > 0 then
        return string.format("%dg %02ds %02dc", g, s, c)
    elseif s > 0 then
        return string.format("%ds %02dc", s, c)
    else
        return string.format("%dc", c)
    end
end

function FAH:FormatMoneyShort(copper)
    if not copper or copper <= 0 then
        return "--"
    end
    copper = math.floor(copper + 0.5)
    local g = copper / 10000
    if g >= 100 then
        return string.format("%.0fg", g)
    elseif g >= 1 then
        return string.format("%.2fg", g)
    elseif copper >= 100 then
        return string.format("%.1fs", copper / 100)
    else
        return string.format("%dc", copper)
    end
end

function FAH:FormatAge(ts)
    if not ts or ts <= 0 then
        return "Never"
    end
    local diff = time() - ts
    if diff < 0 then diff = 0 end
    if diff < 60 then
        return string.format("%ds ago", diff)
    elseif diff < 3600 then
        return string.format("%dm ago", math.floor(diff / 60))
    elseif diff < 86400 then
        return string.format("%dh ago", math.floor(diff / 3600))
    else
        return string.format("%dd ago", math.floor(diff / 86400))
    end
end

function FAH:GetItemNameSafe(itemID, fallbackName)
    if not itemID then return fallbackName or "Unknown Item" end
    local name
    if C_Item and C_Item.GetItemNameByID then
        name = C_Item.GetItemNameByID(itemID)
    end
    if not name then
        if C_Item and C_Item.GetItemInfo then
            name = C_Item.GetItemInfo(itemID)
        elseif GetItemInfo then
            name = GetItemInfo(itemID)
        end
    end
    if name and name ~= "" then
        return name
    end
    if fallbackName and fallbackName ~= "" then
        return fallbackName
    end
    return "Item #" .. tostring(itemID)
end

function FAH:GetItemIconSafe(itemID)
    if not itemID then return self.DEFAULT_ICON end
    local icon
    if C_Item and C_Item.GetItemIconByID then
        icon = C_Item.GetItemIconByID(itemID)
    elseif GetItemIcon then
        icon = GetItemIcon(itemID)
    end
    return icon or self.DEFAULT_ICON
end

function FAH:GetItemQualityColor(itemID)
    local quality
    if C_Item and C_Item.GetItemQualityByID then
        quality = C_Item.GetItemQualityByID(itemID)
    elseif GetItemInfo then
        local _, _, q = GetItemInfo(itemID)
        quality = q
    end
    if quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality] then
        local c = ITEM_QUALITY_COLORS[quality]
        return c.r, c.g, c.b
    end
    return 0.92, 0.95, 1.0
end

-- ---------------------------------------------------------------------------
-- Realm & Faction Auto-Detection (No Horde/Alliance Toggle)
-- ---------------------------------------------------------------------------

function FAH:DetectRulesetName()
    if ForeverAHDB and ForeverAHDB.rulesetOverride and ForeverAHDB.rulesetOverride ~= "" then
        return ForeverAHDB.rulesetOverride
    end
    if C_GameRules and C_GameRules.IsGameRuleActive and Enum and Enum.GameRule then
        local gr = Enum.GameRule
        if gr.HardcoreRuleset and C_GameRules.IsGameRuleActive(gr.HardcoreRuleset) then
            return "Hardcore"
        end
        local isRP = gr.RPRuleset and C_GameRules.IsGameRuleActive(gr.RPRuleset)
        local isPvP = gr.PvPRuleset and C_GameRules.IsGameRuleActive(gr.PvPRuleset)
        if isRP and isPvP then
            return "RoleplayPvP"
        elseif isRP then
            return "Roleplay"
        elseif isPvP then
            return "PvP"
        end
    end
    return "Normal"
end

function FAH:DetectRegionName()
    local region = GetCurrentRegionName and GetCurrentRegionName() or nil
    if region and region ~= "" then
        return string.upper(region)
    end
    return "US"
end

function FAH:DetectMarketKey()
    local realm = GetNormalizedRealmName and GetNormalizedRealmName() or nil
    if not realm or realm == "" then
        local rawRealm = GetRealmName and GetRealmName() or ""
        realm = string.gsub(rawRealm, "%s+", "")
    end

    local faction = UnitFactionGroup and UnitFactionGroup("player") or "Neutral"
    if not faction or faction == "" then
        faction = "Neutral"
    end

    local key
    if not realm or realm == "" then
        -- WoW: Forever (camelot) intentionally blanks GetRealmName(); use Region-Ruleset-Faction
        -- which matches Blizzard's dynamic-forever-{region} Auction House markets directly.
        key = self:DetectRegionName() .. "-" .. self:DetectRulesetName() .. "-" .. faction
    else
        key = realm .. "-" .. faction
    end

    self.currentMarket = key

    if ForeverAHDB then
        ForeverAHDB.lastMarket = key
        ForeverAHDB.knownMarkets = ForeverAHDB.knownMarkets or {}
        -- Clean up stale blank-realm keys (e.g. "-Horde") from earlier versions
        for mk in pairs(ForeverAHDB.knownMarkets) do
            if string.sub(mk, 1, 1) == "-" then
                ForeverAHDB.knownMarkets[mk] = nil
            end
        end
        ForeverAHDB.knownMarkets[key] = true
        ForeverAHDB.watchlist = ForeverAHDB.watchlist or {}
        ForeverAHDB.watchlist[key] = ForeverAHDB.watchlist[key] or {}
        ForeverAHDB.markets = ForeverAHDB.markets or {}
        ForeverAHDB.markets[key] = ForeverAHDB.markets[key] or {}
    end
    return key
end

function FAH:GetMarketKey()
    if not self.currentMarket
        or string.sub(self.currentMarket, 1, 1) == "-"
        or string.find(self.currentMarket, "UnknownRealm", 1, true)
    then
        return self:DetectMarketKey()
    end
    return self.currentMarket
end

-- ---------------------------------------------------------------------------
-- SavedVariables Initialization & Pruning
-- ---------------------------------------------------------------------------

function FAH:InitDB()
    ForeverAHDB = ForeverAHDB or {}
    ForeverAHDB.version = 1
    ForeverAHDB.lastScanTime = ForeverAHDB.lastScanTime or 0
    ForeverAHDB.lastSharedAlertTs = ForeverAHDB.lastSharedAlertTs or {}
    ForeverAHDB.knownMarkets = ForeverAHDB.knownMarkets or {}
    ForeverAHDB.markets = ForeverAHDB.markets or {}
    ForeverAHDB.pendingScans = ForeverAHDB.pendingScans or {}
    ForeverAHDB.watchlist = ForeverAHDB.watchlist or {}
    if ForeverAHDB.autoScan == nil then
        ForeverAHDB.autoScan = false
    end
    if ForeverAHDB.autoOpen == nil then
        ForeverAHDB.autoOpen = true
    end
    ForeverAHDB.settings = ForeverAHDB.settings or {}
    if ForeverAHDB.settings.showTooltips == nil then
        ForeverAHDB.settings.showTooltips = true
    end
    if ForeverAHDB.settings.alertBanner == nil then
        ForeverAHDB.settings.alertBanner = true
    end
    if ForeverAHDB.settings.alertSound == nil then
        ForeverAHDB.settings.alertSound = true
    end
    if ForeverAHDB.settings.alertChat == nil then
        ForeverAHDB.settings.alertChat = true
    end
    if ForeverAHDB.settings.promptReloadAfterScan == nil then
        ForeverAHDB.settings.promptReloadAfterScan = true
    end

    local market = self:DetectMarketKey()
    self:PruneLocalHistory(market)
end

function FAH:PruneLocalHistory(market)
    if not ForeverAHDB or not ForeverAHDB.markets or not ForeverAHDB.markets[market] then
        return
    end
    local cutoff = time() - self.SECONDS_30D
    local mkt = ForeverAHDB.markets[market]
    for itemID, entry in pairs(mkt) do
        if entry.history then
            local kept = {}
            for i = 1, #entry.history do
                local pt = entry.history[i]
                if pt and pt.t and pt.t >= cutoff then
                    kept[#kept + 1] = pt
                end
            end
            entry.history = kept
            if #kept == 0 and (not entry.lastSeen or entry.lastSeen < cutoff) then
                mkt[itemID] = nil
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- UI Listener Hooks
-- ---------------------------------------------------------------------------

function FAH:RegisterUICallback(fn)
    self.uiCallbacks[#self.uiCallbacks + 1] = fn
end

function FAH:NotifyUIUpdate(reason)
    for i = 1, #self.uiCallbacks do
        local ok, err = pcall(self.uiCallbacks[i], reason)
        if not ok then
            -- Avoid crashing AH events due to UI error
            self:Print("|cffff5555UI callback error:|r " .. tostring(err))
        end
    end
end

-- ---------------------------------------------------------------------------
-- Auction House Scanning (C_AuctionHouse.ReplicateItems)
-- ---------------------------------------------------------------------------

function FAH:GetScanCooldownRemaining()
    local last = (ForeverAHDB and ForeverAHDB.lastScanTime) or 0
    local rem = (last + self.SCAN_COOLDOWN) - time()
    if rem < 0 then return 0 end
    return rem
end

function FAH:IsAutoScanEnabled()
    return ForeverAHDB ~= nil and ForeverAHDB.autoScan == true
end

function FAH:SetAutoScanEnabled(enabled)
    ForeverAHDB = ForeverAHDB or {}
    ForeverAHDB.autoScan = enabled and true or false
    self:Print("Auto-scan on AH open: " .. (ForeverAHDB.autoScan and "|cff4ade80ON|r" or "|cffff5555OFF|r"))
    self:NotifyUIUpdate("autoscan_changed")
end

function FAH:IsAutoOpenEnabled()
    return ForeverAHDB == nil or ForeverAHDB.autoOpen ~= false
end

function FAH:SetAutoOpenEnabled(enabled)
    ForeverAHDB = ForeverAHDB or {}
    ForeverAHDB.autoOpen = enabled and true or false
    self:Print("Auto-open on AH open: " .. (ForeverAHDB.autoOpen and "|cff4ade80ON|r" or "|cffff5555OFF|r"))
    self:NotifyUIUpdate("autoopen_changed")
end

function FAH:StartScan(isAuto)
    if not self.ahOpen then
        if not isAuto then
            self:Print("Open the Auction House before scanning.")
        end
        return false
    end
    if self.scanning or self.scanRequested then
        if not isAuto then
            self:Print("A scan is already in progress.")
        end
        return false
    end
    local rem = self:GetScanCooldownRemaining()
    if rem > 0 then
        if not isAuto then
            local mins = math.floor(rem / 60)
            local secs = rem % 60
            self:Print(string.format("Replicate scan is on cooldown (%dm %02ds remaining).", mins, secs))
        end
        return false
    end
    if not C_AuctionHouse or not C_AuctionHouse.ReplicateItems then
        if not isAuto then
            self:Print("|cffff5555C_AuctionHouse.ReplicateItems API is unavailable on this client.|r")
        end
        return false
    end

    self.scanRequested = true
    self.scanProgress = 0
    self.scanProcessed = 0
    self.scanTotal = 0
    self:NotifyUIUpdate("scan_start")
    self:Print(isAuto and "Auto-scanning Auction House..." or "Requesting full Auction House scan...")

    local ok, err = pcall(C_AuctionHouse.ReplicateItems)
    if not ok then
        self.scanRequested = false
        self.scanProgress = 0
        self:NotifyUIUpdate("scan_end")
        self:Print("|cffff5555Failed to start scan:|r " .. tostring(err))
        return false
    end
    return true
end

function FAH:OnReplicateUpdate()
    if not self.scanRequested or self.scanning then
        return
    end
    local total = C_AuctionHouse.GetNumReplicateItems and C_AuctionHouse.GetNumReplicateItems() or 0
    if total <= 0 then
        self.scanRequested = false
        self.scanProgress = 0
        self.scanProcessed = 0
        self.scanTotal = 0
        self:NotifyUIUpdate("scan_end")
        self:Print("Auction House returned 0 items.")
        return
    end

    self.scanRequested = false
    self.scanning = true
    self.scanTotal = total
    self.scanProcessed = 0
    self.scanProgress = 0
    self:NotifyUIUpdate("scan_progress")

    local scanTs = time()
    local market = self:GetMarketKey()
    local aggregated = {} -- [itemID] = { p = lowestUnitBuyout, q = totalQty, n = name }
    local idx = 0
    local processedAuctions = 0
    local lastReportedPct = -1

    local function processChunk()
        if not self.scanning then
            return
        end
        local limit = math.min(idx + self.SCAN_CHUNK_SIZE - 1, total - 1)
        for i = idx, limit do
            local name, _, count, _, _, _, _, _, _, buyoutPrice, _, _, _, _, _, saleStatus, itemId =
                C_AuctionHouse.GetReplicateItemInfo(i)

            if itemId and itemId > 0 and buyoutPrice and buyoutPrice > 0 and saleStatus ~= 1 then
                local stackCount = (count and count > 0) and count or 1
                local unitPrice = math.floor(buyoutPrice / stackCount)
                if unitPrice > 0 then
                    local rec = aggregated[itemId]
                    if not rec then
                        aggregated[itemId] = {
                            p = unitPrice,
                            q = stackCount,
                            n = (name and name ~= "") and name or nil,
                        }
                    else
                        if unitPrice < rec.p then
                            rec.p = unitPrice
                        end
                        rec.q = rec.q + stackCount
                        if (not rec.n or rec.n == "") and name and name ~= "" then
                            rec.n = name
                        end
                    end
                    processedAuctions = processedAuctions + 1
                end
            end
        end

        idx = limit + 1
        self.scanProcessed = idx
        local pct = math.min(100, math.floor((idx / total) * 100))
        self.scanProgress = pct
        if pct ~= lastReportedPct then
            lastReportedPct = pct
            self:NotifyUIUpdate("scan_progress")
        end

        if idx < total then
            if C_Timer and C_Timer.After then
                C_Timer.After(0.01, processChunk)
            else
                processChunk()
            end
        else
            self:FinalizeScan(market, scanTs, aggregated, total, processedAuctions)
        end
    end

    processChunk()
end

function FAH:FinalizeScan(market, scanTs, aggregated, totalAuctions, buyoutAuctions)
    ForeverAHDB.markets[market] = ForeverAHDB.markets[market] or {}
    local mkt = ForeverAHDB.markets[market]
    local cutoff = scanTs - self.SECONDS_30D

    local uniqueItems = 0
    local uploadItems = {}

    for itemID, rec in pairs(aggregated) do
        uniqueItems = uniqueItems + 1
        local resolvedName = rec.n or self:GetItemNameSafe(itemID)
        local entry = mkt[itemID]
        if not entry then
            entry = {
                name = resolvedName,
                current = rec.p,
                qty = rec.q,
                lastSeen = scanTs,
                history = {},
            }
            mkt[itemID] = entry
        else
            if resolvedName and resolvedName ~= "" and not string.find(resolvedName, "^Item #") then
                entry.name = resolvedName
            end
            entry.current = rec.p
            entry.qty = rec.q
            entry.lastSeen = scanTs
        end

        -- Append snapshot and prune entries older than 30 days
        entry.history[#entry.history + 1] = { t = scanTs, p = rec.p, q = rec.q }
        if #entry.history > 1 then
            local kept = {}
            for i = 1, #entry.history do
                local pt = entry.history[i]
                if pt.t and pt.t >= cutoff then
                    kept[#kept + 1] = pt
                end
            end
            entry.history = kept
        end

        uploadItems[itemID] = {
            p = rec.p,
            q = rec.q,
            n = entry.name,
        }
    end

    -- Queue scan for the background companion app
    ForeverAHDB.pendingScans = ForeverAHDB.pendingScans or {}
    ForeverAHDB.pendingScans[#ForeverAHDB.pendingScans + 1] = {
        id = market .. "-" .. tostring(scanTs),
        market = market,
        ts = scanTs,
        items = uploadItems,
    }
    while #ForeverAHDB.pendingScans > self.MAX_PENDING_SCANS do
        table.remove(ForeverAHDB.pendingScans, 1)
    end

    ForeverAHDB.lastScanTime = scanTs
    self.scanning = false
    self.scanProgress = 100

    self:Print(string.format(
        "Scan complete (100%%) for %s: %d unique items from %d buyout listings (%d total). Log out or /reload to flush SavedVariables for upload.",
        market, uniqueItems, buyoutAuctions, totalAuctions
    ))

    self:CheckWatchlistAlerts("local", scanTs)
    self:InvalidateItemListCache(market)
    self:NotifyUIUpdate("scan_complete")
    self:PromptReloadAfterScan(market, uniqueItems)
end

function FAH:PromptReloadAfterScan(market, uniqueItems)
    if not self:GetSetting("promptReloadAfterScan") then
        return
    end
    if StaticPopupDialogs then
        StaticPopupDialogs["FOREVERAH_RELOAD_AFTER_SCAN"] = StaticPopupDialogs["FOREVERAH_RELOAD_AFTER_SCAN"] or {
            text = "%s\n\nReload your UI now to save this scan for upload and load the latest community prices?",
            button1 = "Reload Now",
            button2 = "Later",
            OnAccept = function()
                if ReloadUI then
                    ReloadUI()
                end
            end,
            timeout = 0,
            whileDead = true,
            hideOnEscape = true,
            preferredIndex = 3,
        }
    end
    if StaticPopup_Show then
        local summary = string.format(
            "|cff38bdf8ForeverAH|r scan complete for |cffffd100%s|r (%d items).",
            tostring(market or self:GetMarketKey()),
            tonumber(uniqueItems) or 0
        )
        StaticPopup_Show("FOREVERAH_RELOAD_AFTER_SCAN", summary)
    end
end

-- ---------------------------------------------------------------------------
-- Live Price Updates from AH Searches & Opened Items
-- ---------------------------------------------------------------------------

function FAH:RecordLiveItemPrice(itemID, minUnitPrice, totalQty, itemName, focusInUI, silent)
    itemID = tonumber(itemID)
    minUnitPrice = tonumber(minUnitPrice)
    totalQty = tonumber(totalQty) or 0
    if not itemID or itemID <= 0 or not minUnitPrice or minUnitPrice <= 0 then
        return false
    end

    local nowTs = time()
    local market = self:GetMarketKey()
    ForeverAHDB.markets[market] = ForeverAHDB.markets[market] or {}
    local mkt = ForeverAHDB.markets[market]
    local cutoff = nowTs - self.SECONDS_30D

    local resolvedName = self:GetItemNameSafe(itemID, itemName)
    local entry = mkt[itemID]
    local priceChanged = true

    if not entry then
        entry = {
            name = resolvedName,
            current = minUnitPrice,
            qty = totalQty,
            lastSeen = nowTs,
            history = { { t = nowTs, p = minUnitPrice, q = totalQty } },
        }
        mkt[itemID] = entry
    else
        priceChanged = (entry.current ~= minUnitPrice)
        if resolvedName and resolvedName ~= "" and not string.find(resolvedName, "^Item #") then
            entry.name = resolvedName
        end
        local prevSeen = entry.lastSeen or 0
        entry.current = minUnitPrice
        entry.qty = totalQty
        entry.lastSeen = nowTs
        entry.history = entry.history or {}

        -- Append a new history point if price changed or >= 60s elapsed since last point
        if priceChanged or (nowTs - prevSeen) >= 60 or #entry.history == 0 then
            entry.history[#entry.history + 1] = { t = nowTs, p = minUnitPrice, q = totalQty }
            if #entry.history > 1 then
                local kept = {}
                for i = 1, #entry.history do
                    local pt = entry.history[i]
                    if pt.t and pt.t >= cutoff then
                        kept[#kept + 1] = pt
                    end
                end
                entry.history = kept
            end
        end
    end

    -- Coalesce live AH search updates into a recent live pending scan bucket for companion upload
    ForeverAHDB.pendingScans = ForeverAHDB.pendingScans or {}
    local lastPending = ForeverAHDB.pendingScans[#ForeverAHDB.pendingScans]
    if lastPending and lastPending.live and lastPending.market == market and (nowTs - (lastPending.ts or 0)) <= 300 then
        lastPending.ts = nowTs
        lastPending.id = market .. "-live-" .. tostring(nowTs)
        lastPending.items[itemID] = { p = minUnitPrice, q = totalQty, n = entry.name }
    else
        ForeverAHDB.pendingScans[#ForeverAHDB.pendingScans + 1] = {
            id = market .. "-live-" .. tostring(nowTs),
            market = market,
            ts = nowTs,
            live = true,
            items = {
                [itemID] = { p = minUnitPrice, q = totalQty, n = entry.name },
            },
        }
        while #ForeverAHDB.pendingScans > self.MAX_PENDING_SCANS do
            table.remove(ForeverAHDB.pendingScans, 1)
        end
    end

    if priceChanged then
        self:CheckSingleItemWatchAlert(itemID, market)
    end

    -- Patch cached list row in place so UI never has to rebuild/sort 7,600+ items
    if self._itemListCache and self._itemListCache[market] then
        local cachedRec = self._itemListCache[market].byID[itemID]
        if cachedRec then
            cachedRec.current = minUnitPrice
            cachedRec.qty = totalQty
            cachedRec.ts = nowTs
        else
            self._itemListCache[market] = nil
        end
    end

    if not silent then
        if focusInUI and self.SelectItemInUI then
            self:SelectItemInUI(itemID)
        else
            self:NotifyUIUpdate("live_price_update")
        end
    end
    return true
end

function FAH:OnCommoditySearchResults(itemID)
    if not itemID or not C_AuctionHouse or not C_AuctionHouse.GetNumCommoditySearchResults then
        return
    end
    local count = C_AuctionHouse.GetNumCommoditySearchResults(itemID) or 0
    if count <= 0 then return end

    local minPrice, totalQty = nil, 0
    for i = 1, count do
        local info = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
        if info and info.unitPrice and info.unitPrice > 0 then
            local q = (info.quantity and info.quantity > 0) and info.quantity or 1
            if not minPrice or info.unitPrice < minPrice then
                minPrice = info.unitPrice
            end
            totalQty = totalQty + q
        end
    end

    if minPrice then
        self:RecordLiveItemPrice(itemID, minPrice, totalQty, nil, true)
    end
end

function FAH:OnItemSearchResults(itemKey)
    if not itemKey or not itemKey.itemID or not C_AuctionHouse or not C_AuctionHouse.GetNumItemSearchResults then
        return
    end
    local count = C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0
    if count <= 0 then return end

    local minPrice, totalQty = nil, 0
    for i = 1, count do
        local info = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
        if info and info.buyoutAmount and info.buyoutAmount > 0 then
            local q = (info.quantity and info.quantity > 0) and info.quantity or 1
            local unitPrice = math.floor(info.buyoutAmount / q)
            if unitPrice > 0 then
                if not minPrice or unitPrice < minPrice then
                    minPrice = unitPrice
                end
                totalQty = totalQty + q
            end
        end
    end

    if minPrice then
        self:RecordLiveItemPrice(itemKey.itemID, minPrice, totalQty, nil, true)
    end
end

function FAH:ProcessBrowseResults(results)
    if not results or #results == 0 then return end
    local updated = false
    local singleItemID = (#results == 1 and results[1].itemKey) and results[1].itemKey.itemID or nil
    for i = 1, #results do
        local res = results[i]
        if res and res.itemKey and res.itemKey.itemID and res.minPrice and res.minPrice > 0 then
            local qty = res.totalQuantity or 0
            -- Batch silently so we never re-sort all 7,600+ items once per browse row
            if self:RecordLiveItemPrice(res.itemKey.itemID, res.minPrice, qty, nil, false, true) then
                updated = true
            end
        end
    end
    if singleItemID and self.SelectItemInUI then
        self:SelectItemInUI(singleItemID)
    elseif updated then
        self:NotifyUIUpdate("live_price_update")
    end
end

function FAH:OnBrowseResultsUpdated()
    if C_AuctionHouse and C_AuctionHouse.GetBrowseResults then
        self:ProcessBrowseResults(C_AuctionHouse.GetBrowseResults())
    end
end

function FAH:OnBrowseResultsAdded(addedBrowseResults)
    if addedBrowseResults then
        self:ProcessBrowseResults(addedBrowseResults)
    end
end

-- ---------------------------------------------------------------------------
-- Statistics & Data Merging (SharedData.lua preferred, Local DB fallback)
-- ---------------------------------------------------------------------------

local function computeWindowStats(history, cutoffTs)
    local minP, maxP, sumP, count = nil, nil, 0, 0
    for i = 1, #history do
        local pt = history[i]
        if pt and pt.t and pt.p and pt.p > 0 and pt.t >= cutoffTs then
            if not minP or pt.p < minP then minP = pt.p end
            if not maxP or pt.p > maxP then maxP = pt.p end
            sumP = sumP + pt.p
            count = count + 1
        end
    end
    if count == 0 then
        return nil
    end
    return {
        min = minP,
        avg = math.floor((sumP / count) + 0.5),
        high = maxP,
    }
end

local function cloneStat(st)
    if not st then return nil end
    return { min = st.min, avg = st.avg, high = st.high }
end

local function mergeCurrentIntoStat(st, price)
    if not price or price <= 0 then return st end
    if not st then
        return { min = price, avg = price, high = price }
    end
    return {
        min = (price < st.min) and price or st.min,
        avg = st.avg,
        high = (price > st.high) and price or st.high,
    }
end

function FAH:GetSharedMarketData(market)
    market = market or self:GetMarketKey()
    if ForeverAH_SharedData and ForeverAH_SharedData.markets then
        return ForeverAH_SharedData.markets[market]
    end
    return nil
end

function FAH:GetItemMarketData(itemID, market)
    if not itemID then return nil end
    market = market or self:GetMarketKey()

    local sharedMarket = self:GetSharedMarketData(market)
    local sharedItem = sharedMarket and sharedMarket.items and sharedMarket.items[itemID] or nil
    local localMarket = ForeverAHDB and ForeverAHDB.markets and ForeverAHDB.markets[market] or nil
    local localItem = localMarket and localMarket[itemID] or nil

    if not sharedItem and not localItem then
        return nil
    end

    if sharedItem then
        local result = {
            itemID = itemID,
            name = self:GetItemNameSafe(itemID, sharedItem.n or (localItem and localItem.name)),
            current = sharedItem.c or 0,
            qty = sharedItem.q or 0,
            ts = sharedItem.ts or (sharedMarket and sharedMarket.updatedAt) or 0,
            h24 = cloneStat(sharedItem.h24),
            d7 = cloneStat(sharedItem.d7),
            d30 = cloneStat(sharedItem.d30),
            series = {},
            source = "Shared",
        }
        if sharedItem.series then
            for i = 1, #sharedItem.series do
                local pt = sharedItem.series[i]
                result.series[#result.series + 1] = { t = pt.t, p = pt.p }
            end
        end

        -- If local scan is newer than shared data, reflect the fresher local scan on top
        if localItem and localItem.lastSeen and localItem.lastSeen > result.ts then
            result.current = localItem.current or result.current
            result.qty = localItem.qty or result.qty
            result.ts = localItem.lastSeen
            result.source = "Shared+Local"
            result.h24 = mergeCurrentIntoStat(result.h24, result.current)
            result.d7 = mergeCurrentIntoStat(result.d7, result.current)
            result.d30 = mergeCurrentIntoStat(result.d30, result.current)
            result.series[#result.series + 1] = { t = localItem.lastSeen, p = result.current }
        end

        return result
    end

    -- Fallback to local scan history
    local nowTs = math.max(time(), localItem.lastSeen or 0)
    local hist = localItem.history or {}
    local series = {}
    for i = 1, #hist do
        local pt = hist[i]
        if pt.t and pt.p then
            series[#series + 1] = { t = pt.t, p = pt.p }
        end
    end

    return {
        itemID = itemID,
        name = self:GetItemNameSafe(itemID, localItem.name),
        current = localItem.current or 0,
        qty = localItem.qty or 0,
        ts = localItem.lastSeen or 0,
        h24 = computeWindowStats(hist, nowTs - self.SECONDS_24H),
        d7 = computeWindowStats(hist, nowTs - self.SECONDS_7D),
        d30 = computeWindowStats(hist, nowTs - self.SECONDS_30D),
        series = series,
        source = "Local",
    }
end

function FAH:InvalidateItemListCache(market)
    self._itemListCache = self._itemListCache or {}
    if market then
        self._itemListCache[market] = nil
    else
        self._itemListCache = {}
    end
end

-- Lightweight cached item list for the sidebar/search/status (no stats/series cloning).
function FAH:GetMarketItemList(market, forceRebuild)
    market = market or self:GetMarketKey()
    self._itemListCache = self._itemListCache or {}
    local sharedMarket = self:GetSharedMarketData(market)
    local sharedTs = (sharedMarket and sharedMarket.updatedAt) or 0
    local cached = self._itemListCache[market]

    if not forceRebuild and cached and cached.sharedTs == sharedTs then
        return cached.list, cached.byID
    end

    local byID = {}
    local list = {}

    if sharedMarket and sharedMarket.items then
        for itemID, s in pairs(sharedMarket.items) do
            local name = s.n or self:GetItemNameSafe(itemID)
            local rec = {
                itemID = itemID,
                name = name,
                nameLower = string.lower(name),
                current = s.c or 0,
                qty = s.q or 0,
                ts = s.ts or sharedTs,
            }
            byID[itemID] = rec
            list[#list + 1] = rec
        end
    end

    local localMarket = ForeverAHDB and ForeverAHDB.markets and ForeverAHDB.markets[market]
    if localMarket then
        for itemID, l in pairs(localMarket) do
            local existing = byID[itemID]
            if existing then
                if l.lastSeen and l.lastSeen > existing.ts then
                    existing.current = l.current or existing.current
                    existing.qty = l.qty or existing.qty
                    existing.ts = l.lastSeen
                end
                if (not existing.name or string.find(existing.name, "^Item #")) and l.name then
                    existing.name = l.name
                    existing.nameLower = string.lower(l.name)
                end
            else
                local name = l.name or self:GetItemNameSafe(itemID)
                local rec = {
                    itemID = itemID,
                    name = name,
                    nameLower = string.lower(name),
                    current = l.current or 0,
                    qty = l.qty or 0,
                    ts = l.lastSeen or 0,
                }
                byID[itemID] = rec
                list[#list + 1] = rec
            end
        end
    end

    table.sort(list, function(a, b)
        if a.nameLower == b.nameLower then
            return a.itemID < b.itemID
        end
        return a.nameLower < b.nameLower
    end)

    self._itemListCache[market] = {
        sharedTs = sharedTs,
        list = list,
        byID = byID,
    }
    return list, byID
end

function FAH:GetAllMarketItems(market)
    -- Kept for compatibility; returns the lightweight cached list instead of cloning
    -- hundreds of thousands of graph series tables.
    local list = self:GetMarketItemList(market, false)
    return list
end

-- ---------------------------------------------------------------------------
-- Watchlist Management
-- ---------------------------------------------------------------------------

function FAH:GetWatchlist(market)
    market = market or self:GetMarketKey()
    ForeverAHDB.watchlist = ForeverAHDB.watchlist or {}
    ForeverAHDB.watchlist[market] = ForeverAHDB.watchlist[market] or {}
    return ForeverAHDB.watchlist[market]
end

function FAH:IsWatched(itemID, market)
    local wl = self:GetWatchlist(market)
    return wl[itemID] ~= nil
end

function FAH:AddToWatchlist(itemID, itemName)
    itemID = tonumber(itemID)
    if not itemID or itemID <= 0 then
        return false
    end
    local wl = self:GetWatchlist()
    local resolvedName = self:GetItemNameSafe(itemID, itemName)
    if not wl[itemID] then
        wl[itemID] = {
            name = resolvedName,
            h24 = true,
            d7 = true,
            d30 = true,
        }
        self:Print("Added |cffffd100" .. resolvedName .. "|r to Price Monitor watchlist.")
    else
        if resolvedName and not string.find(resolvedName, "^Item #") then
            wl[itemID].name = resolvedName
        end
    end
    self:NotifyUIUpdate("watchlist_changed")
    return true
end

function FAH:RemoveFromWatchlist(itemID)
    itemID = tonumber(itemID)
    if not itemID then return end
    local wl = self:GetWatchlist()
    if wl[itemID] then
        local name = wl[itemID].name or ("Item #" .. tostring(itemID))
        wl[itemID] = nil
        self:Print("Removed |cffffd100" .. name .. "|r from Price Monitor watchlist.")
        self:NotifyUIUpdate("watchlist_changed")
    end
end

function FAH:SetWatchOption(itemID, field, value)
    itemID = tonumber(itemID)
    if not itemID then return end
    local wl = self:GetWatchlist()
    if wl[itemID] and (field == "h24" or field == "d7" or field == "d30") then
        wl[itemID][field] = value and true or false
        self:NotifyUIUpdate("watchlist_changed")
    end
end

-- ---------------------------------------------------------------------------
-- Price High Alert Engine
-- ---------------------------------------------------------------------------

function FAH:GetSetting(key)
    if key == "autoScan" then return self:IsAutoScanEnabled() end
    if key == "autoOpen" then return self:IsAutoOpenEnabled() end
    if ForeverAHDB and ForeverAHDB.settings and ForeverAHDB.settings[key] ~= nil then
        return ForeverAHDB.settings[key]
    end
    if key == "showTooltips" or key == "alertBanner" or key == "alertSound" or key == "alertChat" then
        return true
    end
    return false
end

function FAH:SetSetting(key, value)
    if key == "autoScan" then
        self:SetAutoScanEnabled(value)
        return
    elseif key == "autoOpen" then
        self:SetAutoOpenEnabled(value)
        return
    end
    ForeverAHDB = ForeverAHDB or {}
    ForeverAHDB.settings = ForeverAHDB.settings or {}
    ForeverAHDB.settings[key] = value and true or false
    self:NotifyUIUpdate("settings_changed")
end

function FAH:ResetSettings()
    ForeverAHDB = ForeverAHDB or {}
    ForeverAHDB.autoScan = false
    ForeverAHDB.autoOpen = true
    ForeverAHDB.rulesetOverride = nil
    ForeverAHDB.settings = {
        showTooltips = true,
        alertBanner = true,
        alertSound = true,
        alertChat = true,
        promptReloadAfterScan = true,
    }
    self.currentMarket = nil
    self:DetectMarketKey()
    self:InvalidateItemListCache()
    self:Print("Options reset to defaults.")
    self:NotifyUIUpdate("settings_changed")
end

function FAH:FirePriceAlert(itemName, currentPrice, triggeredLabels, sourceLabel)
    local joined = table.concat(triggeredLabels, ", ")
    local priceStr = self:FormatMoney(currentPrice)
    local plainPrice = self:FormatMoneyPlain(currentPrice)

    if self:GetSetting("alertChat") then
        local chatMsg = string.format(
            "|cffff4444PRICE HIGH ALERT (%s):|r |cffffd100%s|r hit |cff4ade80%s|r! Current: %s",
            sourceLabel, itemName, joined, priceStr
        )
        self:Print(chatMsg)
    end

    if self:GetSetting("alertBanner") then
        local bannerMsg = string.format(
            "ForeverAH: %s hit %s! (%s)",
            itemName, joined, plainPrice
        )
        if RaidNotice_AddMessage and RaidWarningFrame and ChatTypeInfo and ChatTypeInfo["RAID_WARNING"] then
            RaidNotice_AddMessage(RaidWarningFrame, bannerMsg, ChatTypeInfo["RAID_WARNING"])
        end
    end

    if self:GetSetting("alertSound") and PlaySound then
        PlaySound(self.RAID_WARNING_SOUND, "Master")
    end
end

function FAH:CheckSingleItemWatchAlert(itemID, market)
    market = market or self:GetMarketKey()
    local wl = self:GetWatchlist(market)
    local cfg = wl[itemID]
    if not cfg then return 0 end

    local data = self:GetItemMarketData(itemID, market)
    if not data or not data.current or data.current <= 0 then return 0 end

    local triggered = {}
    if cfg.h24 and data.h24 and data.h24.high and data.h24.high > 0 and data.current >= data.h24.high then
        triggered[#triggered + 1] = "24h HIGH"
    end
    if cfg.d7 and data.d7 and data.d7.high and data.d7.high > 0 and data.current >= data.d7.high then
        triggered[#triggered + 1] = "7d HIGH"
    end
    if cfg.d30 and data.d30 and data.d30.high and data.d30.high > 0 and data.current >= data.d30.high then
        triggered[#triggered + 1] = "30d HIGH"
    end

    if #triggered > 0 then
        local itemName = self:GetItemNameSafe(itemID, cfg.name or data.name)
        cfg.name = itemName
        self:FirePriceAlert(itemName, data.current, triggered, "Live AH Search")
        return 1
    end
    return 0
end

function FAH:CheckWatchlistAlerts(source, eventTs)
    local market = self:GetMarketKey()
    local wl = self:GetWatchlist(market)
    local alertCount = 0

    for itemID, cfg in pairs(wl) do
        local data = self:GetItemMarketData(itemID, market)
        if data and data.current and data.current > 0 then
            local triggered = {}
            if cfg.h24 and data.h24 and data.h24.high and data.h24.high > 0 and data.current >= data.h24.high then
                triggered[#triggered + 1] = "24h HIGH"
            end
            if cfg.d7 and data.d7 and data.d7.high and data.d7.high > 0 and data.current >= data.d7.high then
                triggered[#triggered + 1] = "7d HIGH"
            end
            if cfg.d30 and data.d30 and data.d30.high and data.d30.high > 0 and data.current >= data.d30.high then
                triggered[#triggered + 1] = "30d HIGH"
            end

            if #triggered > 0 then
                local itemName = self:GetItemNameSafe(itemID, cfg.name or data.name)
                cfg.name = itemName
                local sourceLabel = (source == "shared") and "Community Sync" or "Local Scan"
                self:FirePriceAlert(itemName, data.current, triggered, sourceLabel)
                alertCount = alertCount + 1
            end
        end
    end

    return alertCount
end

function FAH:CheckSharedDataOnLogin()
    local market = self:GetMarketKey()
    local sharedMarket = self:GetSharedMarketData(market)
    if not sharedMarket or not sharedMarket.updatedAt or sharedMarket.updatedAt <= 0 then
        return
    end
    ForeverAHDB.lastSharedAlertTs = ForeverAHDB.lastSharedAlertTs or {}
    local lastChecked = ForeverAHDB.lastSharedAlertTs[market] or 0
    if sharedMarket.updatedAt > lastChecked then
        ForeverAHDB.lastSharedAlertTs[market] = sharedMarket.updatedAt
        self:CheckWatchlistAlerts("shared", sharedMarket.updatedAt)
    end
end

-- ---------------------------------------------------------------------------
-- Tooltip Integration (24h / 7d / 30d Min / Avg / High)
-- ---------------------------------------------------------------------------

local function formatStatTriple(st)
    if not st then
        return "|cff64748bNo data|r"
    end
    return string.format(
        "%s |cff64748b/|r %s |cff64748b/|r %s",
        FAH:FormatMoney(st.min),
        FAH:FormatMoney(st.avg),
        FAH:FormatMoney(st.high)
    )
end

local function appendTooltipLines(tooltip, itemID)
    if not tooltip or not itemID then return end
    if not FAH:GetSetting("showTooltips") then return end
    if tooltip.ForeverAH_LastItemID == itemID and tooltip.ForeverAH_LastTime == GetTime() then
        return
    end

    local data = FAH:GetItemMarketData(itemID)
    if not data then return end

    tooltip.ForeverAH_LastItemID = itemID
    tooltip.ForeverAH_LastTime = GetTime()

    tooltip:AddLine(" ")
    tooltip:AddDoubleLine(
        string.format("|cff38bdf8ForeverAH|r |cff94a3b8(%s)|r", data.source),
        string.format("%s |cff94a3b8(x%d)|r", FAH:FormatMoney(data.current), data.qty or 0)
    )
    tooltip:AddDoubleLine("|cff94a3b824h Min / Avg / High|r", formatStatTriple(data.h24))
    tooltip:AddDoubleLine("|cff94a3b8 7d Min / Avg / High|r", formatStatTriple(data.d7))
    tooltip:AddDoubleLine("|cff94a3b830d Min / Avg / High|r", formatStatTriple(data.d30))
    tooltip:Show()
end

local function extractItemIDFromLink(itemLink)
    if not itemLink then return nil end
    local id = string.match(itemLink, "item:(%d+)")
    return id and tonumber(id) or nil
end

function FAH:InitTooltips()
    if TooltipDataProcessor and Enum and Enum.TooltipDataType and Enum.TooltipDataType.Item then
        TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, function(tooltip, tooltipData)
            local itemID = tooltipData and tooltipData.id
            if not itemID and tooltip and tooltip.GetItem then
                local _, link = tooltip:GetItem()
                itemID = extractItemIDFromLink(link)
            end
            if itemID then
                appendTooltipLines(tooltip, itemID)
            end
        end)
    else
        local function hookClassicTooltip(tt)
            if not tt or not tt.HookScript then return end
            tt:HookScript("OnTooltipSetItem", function(selfTooltip)
                local _, link = selfTooltip:GetItem()
                local itemID = extractItemIDFromLink(link)
                if itemID then
                    appendTooltipLines(selfTooltip, itemID)
                end
            end)
        end
        hookClassicTooltip(GameTooltip)
        hookClassicTooltip(ItemRefTooltip)
    end
end

-- ---------------------------------------------------------------------------
-- Events & Slash Commands
-- ---------------------------------------------------------------------------

local eventFrame = CreateFrame("Frame", "ForeverAHEventFrame")
eventFrame:RegisterEvent("ADDON_LOADED")
eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
eventFrame:RegisterEvent("AUCTION_HOUSE_SHOW")
eventFrame:RegisterEvent("AUCTION_HOUSE_CLOSED")
eventFrame:RegisterEvent("REPLICATE_ITEM_LIST_UPDATE")
pcall(eventFrame.RegisterEvent, eventFrame, "COMMODITY_SEARCH_RESULTS_UPDATED")
pcall(eventFrame.RegisterEvent, eventFrame, "ITEM_SEARCH_RESULTS_UPDATED")
pcall(eventFrame.RegisterEvent, eventFrame, "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED")
pcall(eventFrame.RegisterEvent, eventFrame, "AUCTION_HOUSE_BROWSE_RESULTS_ADDED")

eventFrame:SetScript("OnEvent", function(_, event, arg1)
    if event == "ADDON_LOADED" and arg1 == "ForeverAH" then
        FAH:InitDB()
        FAH:InitTooltips()
        if FAH.InitUI then
            FAH:InitUI()
        end
    elseif event == "PLAYER_ENTERING_WORLD" then
        FAH:DetectMarketKey()
        FAH:CheckSharedDataOnLogin()
        FAH:NotifyUIUpdate("market_ready")
    elseif event == "AUCTION_HOUSE_SHOW" then
        FAH.ahOpen = true
        FAH:NotifyUIUpdate("ah_open")
        if FAH:IsAutoOpenEnabled() and FAH.ShowMainWindow then
            FAH.openedByAH = true
            FAH:ShowMainWindow()
        end
        if FAH:IsAutoScanEnabled() then
            if C_Timer and C_Timer.After then
                C_Timer.After(0.5, function()
                    if FAH.ahOpen and FAH:IsAutoScanEnabled() then
                        FAH:StartScan(true)
                    end
                end)
            else
                FAH:StartScan(true)
            end
        end
    elseif event == "AUCTION_HOUSE_CLOSED" then
        FAH.ahOpen = false
        FAH.scanRequested = false
        if FAH.openedByAH and FAH.HideMainWindow then
            FAH.openedByAH = false
            FAH:HideMainWindow()
        end
        FAH:NotifyUIUpdate("ah_closed")
    elseif event == "REPLICATE_ITEM_LIST_UPDATE" then
        FAH:OnReplicateUpdate()
    elseif event == "COMMODITY_SEARCH_RESULTS_UPDATED" then
        FAH:OnCommoditySearchResults(arg1)
    elseif event == "ITEM_SEARCH_RESULTS_UPDATED" then
        FAH:OnItemSearchResults(arg1)
    elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED" then
        FAH:OnBrowseResultsUpdated()
    elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_ADDED" then
        FAH:OnBrowseResultsAdded(arg1)
    end
end)

SLASH_FOREVERAH1 = "/fah"
SLASH_FOREVERAH2 = "/foreverah"
SlashCmdList["FOREVERAH"] = function(msg)
    local cmd, rest = string.match(msg or "", "^%s*(%S*)%s*(.-)%s*$")
    cmd = string.lower(cmd or "")
    rest = string.lower(rest or "")
    if cmd == "" then
        if FAH.ToggleMainWindow then
            FAH:ToggleMainWindow()
        end
    elseif cmd == "scan" then
        FAH:StartScan()
    elseif cmd == "autoscan" then
        FAH:SetAutoScanEnabled(not FAH:IsAutoScanEnabled())
    elseif cmd == "autoopen" then
        FAH:SetAutoOpenEnabled(not FAH:IsAutoOpenEnabled())
    elseif cmd == "ruleset" then
        local map = {
            pvp = "PvP",
            normal = "Normal",
            pve = "Normal",
            rp = "Roleplay",
            roleplay = "Roleplay",
            rppvp = "RoleplayPvP",
            roleplaypvp = "RoleplayPvP",
            hardcore = "Hardcore",
            hc = "Hardcore",
        }
        if rest == "auto" or rest == "" then
            ForeverAHDB.rulesetOverride = nil
            FAH.currentMarket = nil
            local m = FAH:DetectMarketKey()
            FAH:Print("Ruleset set to auto-detect -> Market: |cffffd100" .. m .. "|r")
            FAH:NotifyUIUpdate("market_ready")
        elseif map[rest] then
            ForeverAHDB.rulesetOverride = map[rest]
            FAH.currentMarket = nil
            local m = FAH:DetectMarketKey()
            FAH:Print("Ruleset override set -> Market: |cffffd100" .. m .. "|r (run /reload to sync)")
            FAH:NotifyUIUpdate("market_ready")
        else
            FAH:Print("Usage: /fah ruleset <pvp|normal|rp|rppvp|hardcore|auto>")
        end
    elseif cmd == "watch" or cmd == "monitor" then
        if FAH.ToggleWatchlistWindow then
            FAH:ToggleWatchlistWindow()
        end
    elseif cmd == "options" or cmd == "config" or cmd == "settings" then
        if FAH.OpenOptionsPanel then
            FAH:OpenOptionsPanel()
        end
    elseif cmd == "status" then
        local market = FAH:GetMarketKey()
        local shared = FAH:GetSharedMarketData(market)
        local sharedAge = shared and FAH:FormatAge(shared.updatedAt) or "None"
        local rem = FAH:GetScanCooldownRemaining()
        local items = FAH:GetAllMarketItems(market)
        local autoTxt = FAH:IsAutoScanEnabled() and "ON" or "OFF"
        local openTxt = FAH:IsAutoOpenEnabled() and "ON" or "OFF"
        FAH:Print(string.format(
            "v%s | Market: |cffffd100%s|r | Items: %d | Shared sync: %s | Auto-scan: %s | Auto-open: %s | Scan CD: %ds",
            FAH.VERSION, market, #items, sharedAge, autoTxt, openTxt, rem
        ))
    else
        FAH:Print("Commands: |cffffd100/fah|r (browser), |cffffd100/fah scan|r, |cffffd100/fah autoscan|r, |cffffd100/fah autoopen|r, |cffffd100/fah watch|r, |cffffd100/fah options|r, |cffffd100/fah ruleset|r, |cffffd100/fah status|r")
    end
end
