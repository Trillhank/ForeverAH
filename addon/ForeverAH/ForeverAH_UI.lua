-- ForeverAH_UI.lua
-- Dark-themed Auction House browser (wowauctions.net style), native line graph,
-- and movable Price Monitor / Watchlist window with drag-and-drop and search.

local FAH = ForeverAH

local COLORS = {
    bgDark     = { 0.05, 0.07, 0.11, 0.96 },
    bgPanel    = { 0.08, 0.11, 0.17, 0.96 },
    bgCard     = { 0.10, 0.14, 0.21, 0.95 },
    bgHover    = { 0.15, 0.21, 0.31, 0.95 },
    bgSelected = { 0.12, 0.25, 0.38, 0.98 },
    border     = { 0.20, 0.27, 0.38, 1.00 },
    borderGlow = { 0.22, 0.74, 0.97, 0.90 },
    accent     = { 0.22, 0.74, 0.97, 1.00 }, -- Sky blue
    green      = { 0.29, 0.87, 0.50, 1.00 },
    gold       = { 1.00, 0.82, 0.00, 1.00 },
    red        = { 0.94, 0.33, 0.31, 1.00 },
    textMuted  = { 0.58, 0.64, 0.72, 1.00 },
    gridLine   = { 0.22, 0.29, 0.40, 0.45 },
}

local SOLID_BACKDROP = {
    bgFile = "Interface\\Buttons\\WHITE8x8",
    edgeFile = "Interface\\Buttons\\WHITE8x8",
    tile = false,
    tileSize = 0,
    edgeSize = 1,
    insets = { left = 1, right = 1, top = 1, bottom = 1 },
}

local SIDEBAR_VISIBLE_ROWS = 16
local SIDEBAR_ROW_HEIGHT = 26
local WATCH_VISIBLE_ROWS = 9
local WATCH_ROW_HEIGHT = 34

local mainFrame = nil
local watchFrame = nil

local state = {
    allItems = {},
    filteredItems = {},
    selectedItemID = nil,
    timeframe = "24h", -- "24h", "7d", "30d"
    searchQuery = "",
    sidebarOffset = 0,
    watchOffset = 0,
    watchSearchQuery = "",
}

-- ---------------------------------------------------------------------------
-- Reusable Dark UI Primitives (BackdropTemplate + Lua 5.1 safe)
-- ---------------------------------------------------------------------------

local function applyBackdrop(frame, bgColor, borderColor)
    frame:SetBackdrop(SOLID_BACKDROP)
    frame:SetBackdropColor(bgColor[1], bgColor[2], bgColor[3], bgColor[4])
    local bc = borderColor or COLORS.border
    frame:SetBackdropBorderColor(bc[1], bc[2], bc[3], bc[4])
end

local function createButton(parent, width, height, text, onClick)
    local btn = CreateFrame("Button", nil, parent, "BackdropTemplate")
    btn:SetSize(width, height)
    applyBackdrop(btn, COLORS.bgCard, COLORS.border)

    local label = btn:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    label:SetPoint("CENTER")
    label:SetText(text or "")
    btn.label = label

    btn.SetActive = function(self, active)
        self.isActive = active
        if active then
            applyBackdrop(self, COLORS.bgSelected, COLORS.accent)
            self.label:SetTextColor(1, 1, 1)
        else
            applyBackdrop(self, COLORS.bgCard, COLORS.border)
            self.label:SetTextColor(0.85, 0.90, 0.96)
        end
    end

    btn:SetScript("OnEnter", function(self)
        if not self.isActive then
            applyBackdrop(self, COLORS.bgHover, COLORS.accent)
        end
    end)
    btn:SetScript("OnLeave", function(self)
        if not self.isActive then
            applyBackdrop(self, COLORS.bgCard, COLORS.border)
        end
    end)
    btn:SetScript("OnClick", function(self, mouseBtn)
        if onClick then onClick(self, mouseBtn) end
    end)

    return btn
end

local function createEditBox(parent, width, height, placeholder)
    local box = CreateFrame("EditBox", nil, parent, "BackdropTemplate")
    box:SetSize(width, height)
    box:SetAutoFocus(false)
    box:SetFontObject("ChatFontNormal")
    box:SetTextInsets(8, 8, 0, 0)
    applyBackdrop(box, COLORS.bgDark, COLORS.border)

    local ph = box:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    ph:SetPoint("LEFT", 8, 0)
    ph:SetText(placeholder or "")
    ph:SetTextColor(0.45, 0.52, 0.62)
    box.placeholder = ph

    box:SetScript("OnEscapePressed", function(self)
        self:ClearFocus()
    end)
    box:SetScript("OnEditFocusGained", function(self)
        self:SetBackdropBorderColor(COLORS.accent[1], COLORS.accent[2], COLORS.accent[3], 1)
    end)
    box:SetScript("OnEditFocusLost", function(self)
        self:SetBackdropBorderColor(COLORS.border[1], COLORS.border[2], COLORS.border[3], 1)
    end)

    return box
end

local function createDarkCheckbox(parent, labelText, onToggle)
    local cb = CreateFrame("Button", nil, parent)
    cb:SetSize(64, 20)
    cb.checked = false

    local box = CreateFrame("Frame", nil, cb, "BackdropTemplate")
    box:SetSize(14, 14)
    box:SetPoint("LEFT", 0, 0)
    applyBackdrop(box, COLORS.bgDark, COLORS.border)
    cb.box = box

    local mark = box:CreateTexture(nil, "OVERLAY")
    mark:SetPoint("TOPLEFT", 2, -2)
    mark:SetPoint("BOTTOMRIGHT", -2, 2)
    mark:SetColorTexture(COLORS.green[1], COLORS.green[2], COLORS.green[3], 1)
    mark:Hide()
    cb.mark = mark

    local txt = cb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    txt:SetPoint("LEFT", box, "RIGHT", 4, 0)
    txt:SetText(labelText or "")
    cb.text = txt

    cb.SetCheckedState = function(self, val)
        self.checked = val and true or false
        if self.checked then
            self.mark:Show()
            self.box:SetBackdropBorderColor(COLORS.green[1], COLORS.green[2], COLORS.green[3], 1)
        else
            self.mark:Hide()
            self.box:SetBackdropBorderColor(COLORS.border[1], COLORS.border[2], COLORS.border[3], 1)
        end
    end

    cb:SetScript("OnClick", function(self)
        self:SetCheckedState(not self.checked)
        if onToggle then
            onToggle(self.checked)
        end
    end)

    return cb
end

-- ---------------------------------------------------------------------------
-- Native Line Graph Renderer (uses Frame:CreateLine + pooled point dots)
-- ---------------------------------------------------------------------------

local function createPriceGraph(parent, width, height)
    local graph = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    graph:SetSize(width, height)
    applyBackdrop(graph, COLORS.bgDark, COLORS.border)

    local padLeft = 64
    local padRight = 14
    local padTop = 18
    local padBottom = 26

    local plotArea = CreateFrame("Frame", nil, graph)
    plotArea:SetPoint("TOPLEFT", padLeft, -padTop)
    plotArea:SetPoint("BOTTOMRIGHT", -padRight, padBottom)
    graph.plotArea = plotArea

    -- Subtle horizontal grid lines (high, mid, low)
    graph.gridLines = {}
    for i = 1, 3 do
        local gl = plotArea:CreateTexture(nil, "BACKGROUND")
        gl:SetHeight(1)
        gl:SetColorTexture(COLORS.gridLine[1], COLORS.gridLine[2], COLORS.gridLine[3], COLORS.gridLine[4])
        graph.gridLines[i] = gl
    end

    -- Y-Axis Labels (High, Mid, Low)
    graph.yHigh = graph:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    graph.yHigh:SetPoint("TOPRIGHT", plotArea, "TOPLEFT", -6, 4)
    graph.yHigh:SetJustifyH("RIGHT")
    graph.yHigh:SetTextColor(COLORS.green[1], COLORS.green[2], COLORS.green[3])

    graph.yMid = graph:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    graph.yMid:SetPoint("RIGHT", plotArea, "LEFT", -6, 0)
    graph.yMid:SetJustifyH("RIGHT")
    graph.yMid:SetTextColor(COLORS.textMuted[1], COLORS.textMuted[2], COLORS.textMuted[3])

    graph.yLow = graph:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    graph.yLow:SetPoint("BOTTOMRIGHT", plotArea, "BOTTOMLEFT", -6, -4)
    graph.yLow:SetJustifyH("RIGHT")
    graph.yLow:SetTextColor(COLORS.accent[1], COLORS.accent[2], COLORS.accent[3])

    -- X-Axis Labels (Start / End)
    graph.xStart = graph:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    graph.xStart:SetPoint("TOPLEFT", plotArea, "BOTTOMLEFT", 0, -6)

    graph.xEnd = graph:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    graph.xEnd:SetPoint("TOPRIGHT", plotArea, "BOTTOMRIGHT", 0, -6)

    graph.emptyText = plotArea:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    graph.emptyText:SetPoint("CENTER")
    graph.emptyText:SetText("No price history points in this timeframe.")
    graph.emptyText:Hide()

    graph.linePool = {}
    graph.dotPool = {}
    graph.renderedCoords = {}
    graph.hoveredIdx = nil

    -- Hover crosshair, highlight dot, and floating readout
    local hoverVLine = plotArea:CreateTexture(nil, "ARTWORK")
    hoverVLine:SetWidth(1)
    hoverVLine:SetColorTexture(COLORS.gold[1], COLORS.gold[2], COLORS.gold[3], 0.55)
    hoverVLine:Hide()

    local hoverDot = plotArea:CreateTexture(nil, "OVERLAY", nil, 7)
    hoverDot:SetSize(9, 9)
    hoverDot:SetColorTexture(COLORS.gold[1], COLORS.gold[2], COLORS.gold[3], 1)
    hoverDot:Hide()

    local function clearHover()
        graph.hoveredIdx = nil
        hoverVLine:Hide()
        hoverDot:Hide()
        if GameTooltip and GameTooltip:IsOwned(plotArea) then
            GameTooltip:Hide()
        end
    end

    local function updateHover()
        local coords = graph.renderedCoords
        if not coords or #coords == 0 then
            clearHover()
            return
        end
        local left = plotArea:GetLeft()
        if not left then return end
        local scale = plotArea:GetEffectiveScale()
        if not scale or scale <= 0 then scale = 1 end
        local cx = GetCursorPosition() / scale
        local relX = cx - left

        local bestIdx, bestDist = 1, math.huge
        for i = 1, #coords do
            local dist = math.abs(coords[i].x - relX)
            if dist < bestDist then
                bestDist = dist
                bestIdx = i
            end
        end

        if graph.hoveredIdx == bestIdx then
            return
        end
        graph.hoveredIdx = bestIdx

        local pt = coords[bestIdx]
        hoverVLine:ClearAllPoints()
        hoverVLine:SetPoint("TOP", plotArea, "TOPLEFT", pt.x, 0)
        hoverVLine:SetPoint("BOTTOM", plotArea, "BOTTOMLEFT", pt.x, 0)
        hoverVLine:Show()

        hoverDot:ClearAllPoints()
        hoverDot:SetPoint("CENTER", plotArea, "BOTTOMLEFT", pt.x, pt.y)
        hoverDot:Show()

        if GameTooltip then
            GameTooltip:SetOwner(plotArea, "ANCHOR_NONE")
            GameTooltip:ClearAllPoints()
            GameTooltip:SetPoint("BOTTOM", plotArea, "BOTTOMLEFT", pt.x, pt.y + 12)
            GameTooltip:ClearLines()
            GameTooltip:AddLine(FAH:FormatMoney(pt.p), 1, 1, 1)
            if pt.t and pt.t > 0 then
                GameTooltip:AddLine(
                    string.format("%s  (%s)", date("%b %d, %H:%M", pt.t), FAH:FormatAge(pt.t)),
                    0.75, 0.82, 0.90
                )
            end
            GameTooltip:Show()
        end
    end

    plotArea:EnableMouse(true)
    plotArea:SetScript("OnEnter", function(self)
        self:SetScript("OnUpdate", updateHover)
        updateHover()
    end)
    plotArea:SetScript("OnLeave", function(self)
        self:SetScript("OnUpdate", nil)
        clearHover()
    end)

    local function hidePools()
        clearHover()
        graph.renderedCoords = {}
        for i = 1, #graph.linePool do
            graph.linePool[i]:Hide()
        end
        for i = 1, #graph.dotPool do
            graph.dotPool[i]:Hide()
        end
    end

    local function getLine(idx)
        local ln = graph.linePool[idx]
        if not ln then
            ln = plotArea:CreateLine(nil, "ARTWORK")
            ln:SetThickness(2)
            ln:SetColorTexture(COLORS.accent[1], COLORS.accent[2], COLORS.accent[3], 1)
            graph.linePool[idx] = ln
        end
        ln:Show()
        return ln
    end

    local function getDot(idx)
        local dot = graph.dotPool[idx]
        if not dot then
            dot = plotArea:CreateTexture(nil, "OVERLAY")
            dot:SetSize(4, 4)
            dot:SetColorTexture(1, 1, 1, 0.95)
            graph.dotPool[idx] = dot
        end
        dot:Show()
        return dot
    end

    function graph:RenderSeries(series, timeframeKey)
        hidePools()

        local plotW = plotArea:GetWidth()
        local plotH = plotArea:GetHeight()
        if not plotW or plotW <= 10 then plotW = width - padLeft - padRight end
        if not plotH or plotH <= 10 then plotH = height - padTop - padBottom end

        -- Position grid lines
        self.gridLines[1]:ClearAllPoints()
        self.gridLines[1]:SetPoint("TOPLEFT", plotArea, "TOPLEFT", 0, 0)
        self.gridLines[1]:SetPoint("TOPRIGHT", plotArea, "TOPRIGHT", 0, 0)

        self.gridLines[2]:ClearAllPoints()
        self.gridLines[2]:SetPoint("LEFT", plotArea, "LEFT", 0, 0)
        self.gridLines[2]:SetPoint("RIGHT", plotArea, "RIGHT", 0, 0)

        self.gridLines[3]:ClearAllPoints()
        self.gridLines[3]:SetPoint("BOTTOMLEFT", plotArea, "BOTTOMLEFT", 0, 0)
        self.gridLines[3]:SetPoint("BOTTOMRIGHT", plotArea, "BOTTOMRIGHT", 0, 0)

        local windowSec = FAH.SECONDS_24H
        if timeframeKey == "7d" then
            windowSec = FAH.SECONDS_7D
        elseif timeframeKey == "30d" then
            windowSec = FAH.SECONDS_30D
        end

        local latestTs = time()
        if series and #series > 0 then
            local lastPt = series[#series]
            if lastPt and lastPt.t and lastPt.t > latestTs then
                latestTs = lastPt.t
            end
        end
        local cutoff = latestTs - windowSec

        local pts = {}
        if series then
            for i = 1, #series do
                local pt = series[i]
                if pt and pt.t and pt.p and pt.p > 0 and pt.t >= cutoff then
                    pts[#pts + 1] = pt
                end
            end
        end

        table.sort(pts, function(a, b) return a.t < b.t end)

        if #pts == 0 then
            self.emptyText:Show()
            self.yHigh:SetText("--")
            self.yMid:SetText("--")
            self.yLow:SetText("--")
            self.xStart:SetText("")
            self.xEnd:SetText("")
            return
        end

        self.emptyText:Hide()

        local minP, maxP = pts[1].p, pts[1].p
        local minT, maxT = pts[1].t, pts[#pts].t
        for i = 2, #pts do
            if pts[i].p < minP then minP = pts[i].p end
            if pts[i].p > maxP then maxP = pts[i].p end
        end

        self.yHigh:SetText(FAH:FormatMoneyShort(maxP))
        self.yMid:SetText(FAH:FormatMoneyShort(math.floor((minP + maxP) / 2)))
        self.yLow:SetText(FAH:FormatMoneyShort(minP))

        local fmt = (timeframeKey == "24h") and "%H:%M" or "%m/%d"
        self.xStart:SetText(date(fmt, minT))
        self.xEnd:SetText(date(fmt, maxT))

        local spanP = maxP - minP
        local spanT = maxT - minT

        local coords = {}
        for i = 1, #pts do
            local x
            if #pts == 1 then
                x = plotW * 0.5
            elseif spanT <= 0 then
                x = ((i - 1) / (#pts - 1)) * plotW
            else
                x = ((pts[i].t - minT) / spanT) * plotW
            end

            local y
            if spanP <= 0 then
                y = plotH * 0.5
            else
                y = ((pts[i].p - minP) / spanP) * plotH
            end

            coords[i] = { x = x, y = y, p = pts[i].p, t = pts[i].t }
        end

        self.renderedCoords = coords

        -- Draw line segments
        if #coords == 1 then
            local ln = getLine(1)
            ln:SetStartPoint("BOTTOMLEFT", plotArea, 0, coords[1].y)
            ln:SetEndPoint("BOTTOMLEFT", plotArea, plotW, coords[1].y)
            ln:SetColorTexture(COLORS.accent[1], COLORS.accent[2], COLORS.accent[3], 0.85)
        else
            for i = 1, #coords - 1 do
                local ln = getLine(i)
                ln:SetStartPoint("BOTTOMLEFT", plotArea, coords[i].x, coords[i].y)
                ln:SetEndPoint("BOTTOMLEFT", plotArea, coords[i + 1].x, coords[i + 1].y)
                if coords[i + 1].p >= coords[i].p then
                    ln:SetColorTexture(COLORS.green[1], COLORS.green[2], COLORS.green[3], 0.95)
                else
                    ln:SetColorTexture(COLORS.accent[1], COLORS.accent[2], COLORS.accent[3], 0.95)
                end
            end
        end

        -- Draw point markers
        for i = 1, #coords do
            local dot = getDot(i)
            dot:ClearAllPoints()
            dot:SetPoint("CENTER", plotArea, "BOTTOMLEFT", coords[i].x, coords[i].y)
            if coords[i].p >= maxP then
                dot:SetColorTexture(COLORS.gold[1], COLORS.gold[2], COLORS.gold[3], 1)
            else
                dot:SetColorTexture(0.92, 0.96, 1.0, 0.95)
            end
        end
    end

    return graph
end

-- ---------------------------------------------------------------------------
-- Main Market Browser Window (/fah)
-- ---------------------------------------------------------------------------

local function refreshDetailPanel()
    if not mainFrame then return end
    local d = mainFrame.detail

    if not state.selectedItemID then
        d.content:Hide()
        d.placeholder:Show()
        return
    end

    local data = FAH:GetItemMarketData(state.selectedItemID)
    if not data then
        d.content:Hide()
        d.placeholder:Show()
        return
    end

    d.placeholder:Hide()
    d.content:Show()

    d.icon:SetTexture(FAH:GetItemIconSafe(data.itemID))
    local r, g, b = FAH:GetItemQualityColor(data.itemID)
    d.itemName:SetText(data.name)
    d.itemName:SetTextColor(r, g, b)
    d.itemMeta:SetText(string.format(
        "Item #%d  |  Source: %s  |  Updated: %s",
        data.itemID, data.source, FAH:FormatAge(data.ts)
    ))

    d.currentPrice:SetText(FAH:FormatMoney(data.current))
    d.currentQty:SetText("Available Qty: " .. tostring(data.qty or 0))

    if FAH:IsWatched(data.itemID) then
        d.watchBtn.label:SetText("Watching")
        d.watchBtn:SetActive(true)
    else
        d.watchBtn.label:SetText("+ Watch")
        d.watchBtn:SetActive(false)
    end

    local function fillStatCard(card, stat)
        if not stat then
            card.minVal:SetText("|cff64748b--|r")
            card.avgVal:SetText("|cff64748b--|r")
            card.highVal:SetText("|cff64748b--|r")
        else
            card.minVal:SetText(FAH:FormatMoney(stat.min))
            card.avgVal:SetText(FAH:FormatMoney(stat.avg))
            card.highVal:SetText(FAH:FormatMoney(stat.high))
        end
    end

    fillStatCard(d.card24h, data.h24)
    fillStatCard(d.card7d, data.d7)
    fillStatCard(d.card30d, data.d30)

    d.btn24h:SetActive(state.timeframe == "24h")
    d.btn7d:SetActive(state.timeframe == "7d")
    d.btn30d:SetActive(state.timeframe == "30d")

    d.graph:RenderSeries(data.series, state.timeframe)
end

local function refreshSidebarRows()
    if not mainFrame then return end
    local list = state.filteredItems
    local total = #list
    local maxOffset = math.max(0, total - SIDEBAR_VISIBLE_ROWS)
    if state.sidebarOffset > maxOffset then state.sidebarOffset = maxOffset end
    if state.sidebarOffset < 0 then state.sidebarOffset = 0 end

    if mainFrame.sidebarSlider then
        mainFrame.sidebarSlider:SetMinMaxValues(0, maxOffset)
        mainFrame.sidebarSlider:SetValue(state.sidebarOffset)
        if maxOffset == 0 then
            mainFrame.sidebarSlider:Hide()
        else
            mainFrame.sidebarSlider:Show()
        end
    end

    mainFrame.itemCountLabel:SetText(string.format("%d items", total))

    for i = 1, SIDEBAR_VISIBLE_ROWS do
        local row = mainFrame.sidebarRows[i]
        local item = list[state.sidebarOffset + i]
        if item then
            row.itemID = item.itemID
            row.icon:SetTexture(FAH:GetItemIconSafe(item.itemID))
            row.nameText:SetText(item.name)
            local r, g, b = FAH:GetItemQualityColor(item.itemID)
            row.nameText:SetTextColor(r, g, b)
            row.priceText:SetText(FAH:FormatMoneyShort(item.current))

            if item.itemID == state.selectedItemID then
                applyBackdrop(row, COLORS.bgSelected, COLORS.accent)
            else
                applyBackdrop(row, COLORS.bgCard, COLORS.bgPanel)
            end
            row:Show()
        else
            row.itemID = nil
            row:Hide()
        end
    end
end

local function applyItemFilter()
    local q = string.lower(state.searchQuery or "")
    local out = {}
    for i = 1, #state.allItems do
        local item = state.allItems[i]
        if q == "" then
            out[#out + 1] = item
        else
            local nl = item.nameLower or string.lower(item.name or "")
            local nameMatch = string.find(nl, q, 1, true)
            local idMatch = string.find(tostring(item.itemID), q, 1, true)
            if nameMatch or idMatch then
                out[#out + 1] = item
            end
        end
    end
    state.filteredItems = out
    state.sidebarOffset = 0

    if not state.selectedItemID and #out > 0 then
        state.selectedItemID = out[1].itemID
    end
    refreshSidebarRows()
    refreshDetailPanel()
end

local function updateScanButtonText()
    if not mainFrame or not mainFrame.scanBtn then return end
    local bar = mainFrame.scanProgressBar
    local barFill = mainFrame.scanProgressFill

    if FAH.scanRequested then
        mainFrame.scanBtn.label:SetText("Waiting...")
        if bar and barFill then
            bar:Show()
            barFill:SetWidth(math.max(4, (bar:GetWidth() or 778) * 0.08))
            barFill:SetColorTexture(COLORS.gold[1], COLORS.gold[2], COLORS.gold[3], 0.9)
        end
        if mainFrame.marketBadge then
            mainFrame.marketBadge:SetText(FAH:GetMarketKey() .. "  |  |cffffd100Waiting for AH data...|r")
        end
        return
    end

    if FAH.scanning then
        local pct = FAH.scanProgress or 0
        mainFrame.scanBtn.label:SetText(string.format("Scan %d%%", pct))
        if bar and barFill then
            bar:Show()
            local totalW = bar:GetWidth() or 778
            barFill:SetWidth(math.max(2, totalW * (pct / 100)))
            barFill:SetColorTexture(COLORS.accent[1], COLORS.accent[2], COLORS.accent[3], 1)
        end
        if mainFrame.marketBadge then
            mainFrame.marketBadge:SetText(string.format(
                "%s  |  |cff38bdf8Scanning AH: %d%% (%d / %d)|r",
                FAH:GetMarketKey(), pct, FAH.scanProcessed or 0, FAH.scanTotal or 0
            ))
        end
        return
    end

    if bar then
        bar:Hide()
    end

    local rem = FAH:GetScanCooldownRemaining()
    if rem > 0 then
        local m = math.floor(rem / 60)
        local s = rem % 60
        mainFrame.scanBtn.label:SetText(string.format("CD %dm%02ds", m, s))
    else
        mainFrame.scanBtn.label:SetText("Scan AH")
    end
end

local function refreshMainWindow()
    if not mainFrame then return end
    local market = FAH:GetMarketKey()
    local shared = FAH:GetSharedMarketData(market)
    local syncText = (shared and shared.updatedAt and shared.updatedAt > 0)
        and ("Community Sync: " .. FAH:FormatAge(shared.updatedAt))
        or "Community Sync: Not loaded"
    mainFrame.marketBadge:SetText(market .. "  |  " .. syncText)

    state.allItems = FAH:GetMarketItemList(market, false)
    applyItemFilter()
    updateScanButtonText()
    if mainFrame.autoScanCb then
        mainFrame.autoScanCb:SetCheckedState(FAH:IsAutoScanEnabled())
    end
    if mainFrame.autoOpenCb then
        mainFrame.autoOpenCb:SetCheckedState(FAH:IsAutoOpenEnabled())
    end
end

local function createStatCard(parent, title, width)
    local card = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    card:SetSize(width, 76)
    applyBackdrop(card, COLORS.bgCard, COLORS.border)

    local hdr = card:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    hdr:SetPoint("TOPLEFT", 8, -7)
    hdr:SetText(title)
    hdr:SetTextColor(COLORS.accent[1], COLORS.accent[2], COLORS.accent[3])

    local function makeRow(label, yOff)
        local l = card:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        l:SetPoint("TOPLEFT", 8, yOff)
        l:SetText(label)

        local v = card:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        v:SetPoint("TOPRIGHT", -8, yOff)
        v:SetJustifyH("RIGHT")
        v:SetText("--")
        return v
    end

    card.minVal = makeRow("Min:", -24)
    card.avgVal = makeRow("Avg:", -40)
    card.highVal = makeRow("High:", -56)
    return card
end

local function buildMainWindow()
    local f = CreateFrame("Frame", "ForeverAHMainFrame", UIParent, "BackdropTemplate")
    f:SetSize(780, 520)
    f:SetPoint("CENTER")
    f:SetFrameStrata("HIGH")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    f:SetClampedToScreen(true)
    applyBackdrop(f, COLORS.bgDark, COLORS.border)
    tinsert(UISpecialFrames, "ForeverAHMainFrame")

    -- Header Bar
    local header = CreateFrame("Frame", nil, f, "BackdropTemplate")
    header:SetPoint("TOPLEFT", 0, 0)
    header:SetPoint("TOPRIGHT", 0, 0)
    header:SetHeight(36)
    applyBackdrop(header, COLORS.bgPanel, COLORS.border)

    local title = header:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("LEFT", 12, 0)
    title:SetText(string.format("|cff38bdf8ForeverAH|r Market Browser |cff94a3b8v%s|r", FAH.VERSION or "0.0.0"))

    local marketBadge = header:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    marketBadge:SetPoint("RIGHT", -38, 0)
    marketBadge:SetTextColor(COLORS.textMuted[1], COLORS.textMuted[2], COLORS.textMuted[3])
    f.marketBadge = marketBadge

    local closeBtn = createButton(header, 24, 24, "X", function() f:Hide() end)
    closeBtn:SetPoint("RIGHT", -6, 0)

    local optionsBtn = createButton(header, 64, 24, "Options", function()
        FAH:OpenOptionsPanel()
    end)
    optionsBtn:SetPoint("RIGHT", closeBtn, "LEFT", -6, 0)
    f.optionsBtn = optionsBtn

    marketBadge:ClearAllPoints()
    marketBadge:SetPoint("RIGHT", optionsBtn, "LEFT", -10, 0)

    -- Top Control Bar (Search, Scan AH, Price Monitor)
    local topBar = CreateFrame("Frame", nil, f, "BackdropTemplate")
    topBar:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, 1)
    topBar:SetPoint("TOPRIGHT", header, "BOTTOMRIGHT", 0, 1)
    topBar:SetHeight(40)
    applyBackdrop(topBar, COLORS.bgPanel, COLORS.border)

    local searchBox = createEditBox(topBar, 250, 26, "Search items by name or itemID...")
    searchBox:SetPoint("LEFT", 12, 0)
    searchBox:SetScript("OnTextChanged", function(self)
        local txt = self:GetText() or ""
        if txt == "" then
            self.placeholder:Show()
        else
            self.placeholder:Hide()
        end
        state.searchQuery = txt
        applyItemFilter()
    end)
    f.searchBox = searchBox

    local scanBtn = createButton(topBar, 104, 26, "Scan AH", function()
        FAH:StartScan()
    end)
    scanBtn:SetPoint("LEFT", searchBox, "RIGHT", 8, 0)
    f.scanBtn = scanBtn

    local autoScanCb = createDarkCheckbox(topBar, "Auto-Scan", function(val)
        FAH:SetAutoScanEnabled(val)
    end)
    autoScanCb:SetSize(84, 20)
    autoScanCb:SetPoint("LEFT", scanBtn, "RIGHT", 10, 0)
    autoScanCb:SetCheckedState(FAH:IsAutoScanEnabled())
    f.autoScanCb = autoScanCb

    local autoOpenCb = createDarkCheckbox(topBar, "Auto-Open", function(val)
        FAH:SetAutoOpenEnabled(val)
    end)
    autoOpenCb:SetSize(86, 20)
    autoOpenCb:SetPoint("LEFT", autoScanCb, "RIGHT", 6, 0)
    autoOpenCb:SetCheckedState(FAH:IsAutoOpenEnabled())
    f.autoOpenCb = autoOpenCb

    local monitorBtn = createButton(topBar, 118, 26, "Price Monitor", function()
        FAH:ToggleWatchlistWindow()
    end)
    monitorBtn:SetPoint("RIGHT", -12, 0)
    f.monitorBtn = monitorBtn

    -- Scan Progress Bar along bottom edge of topBar (shown while scanning)
    local scanProgressBar = CreateFrame("Frame", nil, topBar)
    scanProgressBar:SetPoint("BOTTOMLEFT", topBar, "BOTTOMLEFT", 1, 1)
    scanProgressBar:SetPoint("BOTTOMRIGHT", topBar, "BOTTOMRIGHT", -1, 1)
    scanProgressBar:SetHeight(4)
    local scanProgressBg = scanProgressBar:CreateTexture(nil, "BACKGROUND")
    scanProgressBg:SetAllPoints(scanProgressBar)
    scanProgressBg:SetColorTexture(COLORS.bgDark[1], COLORS.bgDark[2], COLORS.bgDark[3], 0.9)
    local scanProgressFill = scanProgressBar:CreateTexture(nil, "ARTWORK")
    scanProgressFill:SetPoint("TOPLEFT", scanProgressBar, "TOPLEFT", 0, 0)
    scanProgressFill:SetPoint("BOTTOMLEFT", scanProgressBar, "BOTTOMLEFT", 0, 0)
    scanProgressFill:SetWidth(2)
    scanProgressFill:SetColorTexture(COLORS.accent[1], COLORS.accent[2], COLORS.accent[3], 1)
    scanProgressBar:Hide()
    f.scanProgressBar = scanProgressBar
    f.scanProgressFill = scanProgressFill

    -- Left Sidebar (Searchable, Scrollable Item List)
    local sidebar = CreateFrame("Frame", nil, f, "BackdropTemplate")
    sidebar:SetPoint("TOPLEFT", topBar, "BOTTOMLEFT", 8, -8)
    sidebar:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 8, 8)
    sidebar:SetWidth(258)
    applyBackdrop(sidebar, COLORS.bgPanel, COLORS.border)

    local sbHeader = sidebar:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    sbHeader:SetPoint("TOPLEFT", 10, -8)
    sbHeader:SetText("ITEM")
    sbHeader:SetTextColor(COLORS.textMuted[1], COLORS.textMuted[2], COLORS.textMuted[3])

    local sbPriceHdr = sidebar:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    sbPriceHdr:SetPoint("TOPRIGHT", -22, -8)
    sbPriceHdr:SetText("BUYOUT")
    sbPriceHdr:SetTextColor(COLORS.textMuted[1], COLORS.textMuted[2], COLORS.textMuted[3])

    local itemCountLabel = sidebar:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    itemCountLabel:SetPoint("BOTTOMLEFT", 10, 6)
    itemCountLabel:SetText("0 items")
    f.itemCountLabel = itemCountLabel

    f.sidebarRows = {}
    for i = 1, SIDEBAR_VISIBLE_ROWS do
        local row = CreateFrame("Button", nil, sidebar, "BackdropTemplate")
        row:SetHeight(SIDEBAR_ROW_HEIGHT - 2)
        row:SetPoint("TOPLEFT", 6, -24 - (i - 1) * SIDEBAR_ROW_HEIGHT)
        row:SetPoint("TOPRIGHT", -18, -24 - (i - 1) * SIDEBAR_ROW_HEIGHT)
        applyBackdrop(row, COLORS.bgCard, COLORS.bgPanel)

        local icon = row:CreateTexture(nil, "ARTWORK")
        icon:SetSize(18, 18)
        icon:SetPoint("LEFT", 4, 0)
        row.icon = icon

        local priceText = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        priceText:SetPoint("RIGHT", -6, 0)
        priceText:SetJustifyH("RIGHT")
        priceText:SetTextColor(COLORS.gold[1], COLORS.gold[2], COLORS.gold[3])
        row.priceText = priceText

        local nameText = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        nameText:SetPoint("LEFT", icon, "RIGHT", 6, 0)
        nameText:SetPoint("RIGHT", priceText, "LEFT", -6, 0)
        nameText:SetJustifyH("LEFT")
        nameText:SetWordWrap(false)
        row.nameText = nameText

        row:SetScript("OnEnter", function(self)
            if self.itemID and self.itemID ~= state.selectedItemID then
                applyBackdrop(self, COLORS.bgHover, COLORS.border)
            end
        end)
        row:SetScript("OnLeave", function(self)
            if self.itemID and self.itemID ~= state.selectedItemID then
                applyBackdrop(self, COLORS.bgCard, COLORS.bgPanel)
            end
        end)
        row:SetScript("OnClick", function(self)
            if self.itemID then
                state.selectedItemID = self.itemID
                refreshSidebarRows()
                refreshDetailPanel()
            end
        end)

        row:Hide()
        f.sidebarRows[i] = row
    end

    local slider = CreateFrame("Slider", nil, sidebar, "BackdropTemplate")
    slider:SetOrientation("VERTICAL")
    slider:SetPoint("TOPRIGHT", -4, -24)
    slider:SetPoint("BOTTOMRIGHT", -4, 22)
    slider:SetWidth(10)
    slider:SetMinMaxValues(0, 0)
    slider:SetValueStep(1)
    slider:SetObeyStepOnDrag(true)
    applyBackdrop(slider, COLORS.bgDark, COLORS.border)

    local thumb = slider:CreateTexture(nil, "OVERLAY")
    thumb:SetSize(8, 28)
    thumb:SetColorTexture(COLORS.accent[1], COLORS.accent[2], COLORS.accent[3], 0.85)
    slider:SetThumbTexture(thumb)

    slider:SetScript("OnValueChanged", function(_, val)
        local newOff = math.floor(val + 0.5)
        if newOff ~= state.sidebarOffset then
            state.sidebarOffset = newOff
            refreshSidebarRows()
        end
    end)
    f.sidebarSlider = slider

    sidebar:EnableMouseWheel(true)
    sidebar:SetScript("OnMouseWheel", function(_, delta)
        state.sidebarOffset = state.sidebarOffset - (delta * 3)
        refreshSidebarRows()
    end)

    -- Right Detail Panel
    local detailPanel = CreateFrame("Frame", nil, f, "BackdropTemplate")
    detailPanel:SetPoint("TOPLEFT", sidebar, "TOPRIGHT", 8, 0)
    detailPanel:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -8, 8)
    applyBackdrop(detailPanel, COLORS.bgPanel, COLORS.border)

    local placeholder = detailPanel:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    placeholder:SetPoint("CENTER")
    placeholder:SetText("Select an item on the left or run /fah scan at the Auction House.")

    local content = CreateFrame("Frame", nil, detailPanel)
    content:SetAllPoints(detailPanel)
    content:Hide()

    -- Item Header
    local icon = content:CreateTexture(nil, "ARTWORK")
    icon:SetSize(40, 40)
    icon:SetPoint("TOPLEFT", 14, -14)

    local itemName = content:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    itemName:SetPoint("TOPLEFT", icon, "TOPRIGHT", 10, -2)
    itemName:SetPoint("RIGHT", -115, 0)
    itemName:SetJustifyH("LEFT")

    local itemMeta = content:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    itemMeta:SetPoint("TOPLEFT", itemName, "BOTTOMLEFT", 0, -4)

    local watchBtn = createButton(content, 96, 26, "+ Watch", function()
        if not state.selectedItemID then return end
        if FAH:IsWatched(state.selectedItemID) then
            FAH:RemoveFromWatchlist(state.selectedItemID)
        else
            local itemData = FAH:GetItemMarketData(state.selectedItemID)
            FAH:AddToWatchlist(state.selectedItemID, itemData and itemData.name)
        end
        refreshDetailPanel()
    end)
    watchBtn:SetPoint("TOPRIGHT", -14, -18)

    -- Current Price Strip
    local currentBox = CreateFrame("Frame", nil, content, "BackdropTemplate")
    currentBox:SetPoint("TOPLEFT", 14, -64)
    currentBox:SetPoint("TOPRIGHT", -14, -64)
    currentBox:SetHeight(34)
    applyBackdrop(currentBox, COLORS.bgCard, COLORS.border)

    local curLbl = currentBox:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    curLbl:SetPoint("LEFT", 10, 0)
    curLbl:SetText("CURRENT LOWEST BUYOUT:")

    local currentPrice = currentBox:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    currentPrice:SetPoint("LEFT", curLbl, "RIGHT", 8, 0)

    local currentQty = currentBox:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    currentQty:SetPoint("RIGHT", -10, 0)
    currentQty:SetTextColor(COLORS.textMuted[1], COLORS.textMuted[2], COLORS.textMuted[3])

    -- 24h / 7d / 30d Stat Cards
    local cardW = 152
    local card24h = createStatCard(content, "24 HOUR STATS", cardW)
    card24h:SetPoint("TOPLEFT", 14, -106)

    local card7d = createStatCard(content, "7 DAY STATS", cardW)
    card7d:SetPoint("LEFT", card24h, "RIGHT", 7, 0)

    local card30d = createStatCard(content, "30 DAY STATS", cardW)
    card30d:SetPoint("LEFT", card7d, "RIGHT", 7, 0)

    -- Graph Header & Timeframe Toggles
    local graphTitle = content:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    graphTitle:SetPoint("TOPLEFT", 14, -196)
    graphTitle:SetText("PRICE HISTORY")
    graphTitle:SetTextColor(COLORS.textMuted[1], COLORS.textMuted[2], COLORS.textMuted[3])

    local function setTimeframe(tf)
        state.timeframe = tf
        refreshDetailPanel()
    end

    local btn30d = createButton(content, 48, 22, "30d", function() setTimeframe("30d") end)
    btn30d:SetPoint("TOPRIGHT", -14, -190)

    local btn7d = createButton(content, 48, 22, "7d", function() setTimeframe("7d") end)
    btn7d:SetPoint("RIGHT", btn30d, "LEFT", -6, 0)

    local btn24h = createButton(content, 48, 22, "24h", function() setTimeframe("24h") end)
    btn24h:SetPoint("RIGHT", btn7d, "LEFT", -6, 0)

    -- Native Line Graph
    local graph = createPriceGraph(content, 470, 200)
    graph:SetPoint("TOPLEFT", 14, -218)
    graph:SetPoint("BOTTOMRIGHT", -14, 14)

    f.detail = {
        placeholder = placeholder,
        content = content,
        icon = icon,
        itemName = itemName,
        itemMeta = itemMeta,
        watchBtn = watchBtn,
        currentPrice = currentPrice,
        currentQty = currentQty,
        card24h = card24h,
        card7d = card7d,
        card30d = card30d,
        btn24h = btn24h,
        btn7d = btn7d,
        btn30d = btn30d,
        graph = graph,
    }

    -- Periodically update cooldown button label while visible
    f.elapsed = 0
    f:SetScript("OnUpdate", function(self, elapsed)
        self.elapsed = self.elapsed + elapsed
        if self.elapsed >= 1.0 then
            self.elapsed = 0
            updateScanButtonText()
        end
    end)

    f:Hide()
    return f
end

-- ---------------------------------------------------------------------------
-- Movable Price Monitor / Watchlist Pop-Out Window
-- ---------------------------------------------------------------------------

local function refreshWatchlistWindow()
    if not watchFrame then return end

    local market = FAH:GetMarketKey()
    watchFrame.marketSub:SetText("Market: " .. market)

    local wl = FAH:GetWatchlist(market)
    local entries = {}
    for itemID, cfg in pairs(wl) do
        local data = FAH:GetItemMarketData(itemID, market)
        entries[#entries + 1] = {
            itemID = itemID,
            name = FAH:GetItemNameSafe(itemID, cfg.name or (data and data.name)),
            h24 = cfg.h24 and true or false,
            d7 = cfg.d7 and true or false,
            d30 = cfg.d30 and true or false,
            current = data and data.current or 0,
        }
    end

    table.sort(entries, function(a, b)
        return string.lower(a.name) < string.lower(b.name)
    end)

    local maxOffset = math.max(0, #entries - WATCH_VISIBLE_ROWS)
    if state.watchOffset > maxOffset then state.watchOffset = maxOffset end
    if state.watchOffset < 0 then state.watchOffset = 0 end

    if #entries == 0 then
        watchFrame.emptyLabel:Show()
    else
        watchFrame.emptyLabel:Hide()
    end

    for i = 1, WATCH_VISIBLE_ROWS do
        local row = watchFrame.rows[i]
        local entry = entries[state.watchOffset + i]
        if entry then
            row.itemID = entry.itemID
            row.icon:SetTexture(FAH:GetItemIconSafe(entry.itemID))
            row.nameText:SetText(entry.name)
            local r, g, b = FAH:GetItemQualityColor(entry.itemID)
            row.nameText:SetTextColor(r, g, b)
            row.priceText:SetText(entry.current > 0 and FAH:FormatMoneyShort(entry.current) or "--")
            row.cb24:SetCheckedState(entry.h24)
            row.cb7:SetCheckedState(entry.d7)
            row.cb30:SetCheckedState(entry.d30)
            row:Show()
        else
            row.itemID = nil
            row:Hide()
        end
    end
end

local function addWatchFromQuery(query)
    local trimmed = string.match(query or "", "^%s*(.-)%s*$")
    if not trimmed or trimmed == "" then
        return
    end

    -- Check direct numeric itemID or item link
    local directID = tonumber(trimmed) or tonumber(string.match(trimmed, "item:(%d+)"))
    if directID and directID > 0 then
        FAH:AddToWatchlist(directID)
        return
    end

    -- Search scanned/shared items by name (exact first, then partial)
    local qLower = string.lower(trimmed)
    local all = FAH:GetAllMarketItems()
    local partialMatch = nil
    for i = 1, #all do
        local item = all[i]
        local nLower = string.lower(item.name or "")
        if nLower == qLower then
            FAH:AddToWatchlist(item.itemID, item.name)
            return
        elseif not partialMatch and string.find(nLower, qLower, 1, true) then
            partialMatch = item
        end
    end

    if partialMatch then
        FAH:AddToWatchlist(partialMatch.itemID, partialMatch.name)
    else
        FAH:Print("No item found matching '" .. trimmed .. "'. Try dragging from bags or entering an exact itemID.")
    end
end

local function buildWatchlistWindow()
    local f = CreateFrame("Frame", "ForeverAHWatchlistFrame", UIParent, "BackdropTemplate")
    f:SetSize(490, 445)
    f:SetPoint("CENTER", 240, 0)
    f:SetFrameStrata("DIALOG")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    f:SetClampedToScreen(true)
    applyBackdrop(f, COLORS.bgDark, COLORS.accent)
    tinsert(UISpecialFrames, "ForeverAHWatchlistFrame")

    -- Header
    local header = CreateFrame("Frame", nil, f, "BackdropTemplate")
    header:SetPoint("TOPLEFT", 0, 0)
    header:SetPoint("TOPRIGHT", 0, 0)
    header:SetHeight(34)
    applyBackdrop(header, COLORS.bgPanel, COLORS.border)

    local title = header:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    title:SetPoint("LEFT", 12, 0)
    title:SetText(string.format("|cff38bdf8ForeverAH|r Price Monitor |cff94a3b8v%s|r", FAH.VERSION or "0.0.0"))

    local marketSub = header:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    marketSub:SetPoint("RIGHT", -36, 0)
    f.marketSub = marketSub

    local closeBtn = createButton(header, 22, 22, "X", function() f:Hide() end)
    closeBtn:SetPoint("RIGHT", -6, 0)

    -- Drag-and-Drop Zone
    local dropZone = CreateFrame("Button", nil, f, "BackdropTemplate")
    dropZone:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 10, -10)
    dropZone:SetPoint("TOPRIGHT", header, "BOTTOMRIGHT", -10, -10)
    dropZone:SetHeight(42)
    applyBackdrop(dropZone, COLORS.bgCard, COLORS.accent)

    local dropText = dropZone:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    dropText:SetPoint("CENTER")
    dropText:SetText("|cff38bdf8Drag & Drop an item from your bags here|r to watch for price highs")

    local function handleCursorDrop()
        local infoType, itemID = GetCursorInfo()
        if infoType == "item" and itemID then
            FAH:AddToWatchlist(itemID)
            ClearCursor()
            refreshWatchlistWindow()
            refreshDetailPanel()
        end
    end

    dropZone:SetScript("OnReceiveDrag", handleCursorDrop)
    dropZone:SetScript("OnMouseUp", handleCursorDrop)
    dropZone:SetScript("OnEnter", function(self)
        local infoType = GetCursorInfo()
        if infoType == "item" then
            applyBackdrop(self, COLORS.bgSelected, COLORS.green)
        else
            applyBackdrop(self, COLORS.bgHover, COLORS.accent)
        end
    end)
    dropZone:SetScript("OnLeave", function(self)
        applyBackdrop(self, COLORS.bgCard, COLORS.accent)
    end)

    -- Search / Add by Name or ItemID Bar
    local addBox = createEditBox(f, 386, 26, "Add by item name or itemID (e.g., Black Lotus or 13468)...")
    addBox:SetPoint("TOPLEFT", dropZone, "BOTTOMLEFT", 0, -8)
    addBox:SetScript("OnTextChanged", function(self)
        local txt = self:GetText() or ""
        if txt == "" then
            self.placeholder:Show()
        else
            self.placeholder:Hide()
        end
    end)
    addBox:SetScript("OnEnterPressed", function(self)
        addWatchFromQuery(self:GetText())
        self:SetText("")
        self:ClearFocus()
    end)

    local addBtn = createButton(f, 76, 26, "Add Item", function()
        addWatchFromQuery(addBox:GetText())
        addBox:SetText("")
        addBox:ClearFocus()
    end)
    addBtn:SetPoint("LEFT", addBox, "RIGHT", 8, 0)

    -- Watchlist Container
    local listBox = CreateFrame("Frame", nil, f, "BackdropTemplate")
    listBox:SetPoint("TOPLEFT", addBox, "BOTTOMLEFT", 0, -10)
    listBox:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -10, 10)
    applyBackdrop(listBox, COLORS.bgPanel, COLORS.border)

    local emptyLabel = listBox:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    emptyLabel:SetPoint("CENTER")
    emptyLabel:SetText("Watchlist is empty. Drag an item above or search to add.")
    f.emptyLabel = emptyLabel

    listBox:EnableMouseWheel(true)
    listBox:SetScript("OnMouseWheel", function(_, delta)
        state.watchOffset = state.watchOffset - delta
        refreshWatchlistWindow()
    end)

    f.rows = {}
    for i = 1, WATCH_VISIBLE_ROWS do
        local row = CreateFrame("Frame", nil, listBox, "BackdropTemplate")
        row:SetHeight(WATCH_ROW_HEIGHT - 3)
        row:SetPoint("TOPLEFT", 6, -6 - (i - 1) * WATCH_ROW_HEIGHT)
        row:SetPoint("TOPRIGHT", -6, -6 - (i - 1) * WATCH_ROW_HEIGHT)
        applyBackdrop(row, COLORS.bgCard, COLORS.border)

        local icon = row:CreateTexture(nil, "ARTWORK")
        icon:SetSize(22, 22)
        icon:SetPoint("LEFT", 6, 0)
        row.icon = icon

        local infoBtn = CreateFrame("Button", nil, row)
        infoBtn:SetPoint("LEFT", icon, "RIGHT", 6, 0)
        infoBtn:SetSize(160, 26)
        infoBtn:SetScript("OnClick", function()
            if row.itemID then
                state.selectedItemID = row.itemID
                if mainFrame and not mainFrame:IsShown() then
                    mainFrame:Show()
                end
                refreshMainWindow()
            end
        end)

        local nameText = infoBtn:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        nameText:SetPoint("TOPLEFT", 0, -1)
        nameText:SetPoint("RIGHT", 0, 0)
        nameText:SetJustifyH("LEFT")
        nameText:SetWordWrap(false)
        row.nameText = nameText

        local priceText = infoBtn:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        priceText:SetPoint("BOTTOMLEFT", 0, 1)
        priceText:SetTextColor(COLORS.gold[1], COLORS.gold[2], COLORS.gold[3])
        row.priceText = priceText

        local cb24 = createDarkCheckbox(row, "24h HI", function(val)
            if row.itemID then FAH:SetWatchOption(row.itemID, "h24", val) end
        end)
        cb24:SetPoint("LEFT", infoBtn, "RIGHT", 6, 0)
        row.cb24 = cb24

        local cb7 = createDarkCheckbox(row, "7d HI", function(val)
            if row.itemID then FAH:SetWatchOption(row.itemID, "d7", val) end
        end)
        cb7:SetPoint("LEFT", cb24, "RIGHT", 4, 0)
        row.cb7 = cb7

        local cb30 = createDarkCheckbox(row, "30d HI", function(val)
            if row.itemID then FAH:SetWatchOption(row.itemID, "d30", val) end
        end)
        cb30:SetPoint("LEFT", cb7, "RIGHT", 4, 0)
        row.cb30 = cb30

        local removeBtn = createButton(row, 22, 22, "X", function()
            if row.itemID then
                FAH:RemoveFromWatchlist(row.itemID)
            end
        end)
        removeBtn:SetPoint("RIGHT", -5, 0)
        removeBtn.label:SetTextColor(COLORS.red[1], COLORS.red[2], COLORS.red[3])

        row:Hide()
        f.rows[i] = row
    end

    f:Hide()
    return f
end

-- ---------------------------------------------------------------------------
-- Options Panel (WoW Options -> AddOns -> ForeverAH & /fah options)
-- ---------------------------------------------------------------------------

local optionsPanel = nil
local optionsCategory = nil

local function buildOptionsPanel()
    local panel = CreateFrame("Frame", "ForeverAHOptionsPanel", UIParent)
    panel.name = "ForeverAH"
    panel:Hide()

    local title = panel:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -16)
    title:SetText(string.format("|cff38bdf8ForeverAH|r Settings |cff94a3b8v%s|r", FAH.VERSION or "2.0.0"))

    local subtitle = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    subtitle:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -6)
    subtitle:SetTextColor(COLORS.textMuted[1], COLORS.textMuted[2], COLORS.textMuted[3])
    subtitle:SetText("Configure Auction House behavior, tooltip display, price-high alerts, and market ruleset.")

    local statusText = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    statusText:SetPoint("TOPLEFT", subtitle, "BOTTOMLEFT", 0, -10)
    panel.statusText = statusText

    -- General Section
    local genHeader = panel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    genHeader:SetPoint("TOPLEFT", statusText, "BOTTOMLEFT", 0, -18)
    genHeader:SetText("General")

    local function makeOptionCheckbox(anchor, yOff, label, settingKey)
        local cb = createDarkCheckbox(panel, label, function(val)
            FAH:SetSetting(settingKey, val)
        end)
        cb:SetSize(420, 22)
        cb:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 0, yOff)
        cb.settingKey = settingKey
        return cb
    end

    local cbAutoOpen = makeOptionCheckbox(genHeader, -8, "Auto-open Market Browser when opening the Auction House", "autoOpen")
    local cbAutoScan = makeOptionCheckbox(cbAutoOpen, -6, "Auto-scan full Auction House on open (may conflict with Auctionator/TSM)", "autoScan")
    local cbTooltips = makeOptionCheckbox(cbAutoScan, -6, "Show 24h / 7d / 30d price history on item tooltips", "showTooltips")
    local cbReloadPrompt = makeOptionCheckbox(cbTooltips, -6, "Prompt to /reload UI after a full Auction House scan completes", "promptReloadAfterScan")

    -- Alerts Section
    local alertHeader = panel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    alertHeader:SetPoint("TOPLEFT", cbReloadPrompt, "BOTTOMLEFT", 0, -20)
    alertHeader:SetText("Watchlist Price-High Alerts")

    local cbBanner = makeOptionCheckbox(alertHeader, -8, "Show Raid Warning banner on price high", "alertBanner")
    local cbSound = makeOptionCheckbox(cbBanner, -6, "Play Raid Warning sound (8959) on price high", "alertSound")
    local cbChat = makeOptionCheckbox(cbSound, -6, "Print price high alert message in chat", "alertChat")

    panel.checkboxes = { cbAutoOpen, cbAutoScan, cbTooltips, cbReloadPrompt, cbBanner, cbSound, cbChat }

    -- Ruleset Override Section
    local rsHeader = panel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    rsHeader:SetPoint("TOPLEFT", cbChat, "BOTTOMLEFT", 0, -20)
    rsHeader:SetText("Market Ruleset Override")

    local rsDesc = panel:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    rsDesc:SetPoint("TOPLEFT", rsHeader, "BOTTOMLEFT", 0, -4)
    rsDesc:SetText("Auto-detection works for most servers. Use an override if /fah status shows the wrong ruleset.")

    local rulesetButtons = {}
    local rulesets = {
        { label = "Auto", value = nil },
        { label = "PvP", value = "PvP" },
        { label = "Normal", value = "Normal" },
        { label = "Roleplay", value = "Roleplay" },
        { label = "RP-PvP", value = "RoleplayPvP" },
        { label = "Hardcore", value = "Hardcore" },
    }
    local prevBtn = nil
    for i = 1, #rulesets do
        local spec = rulesets[i]
        local btn = createButton(panel, 76, 24, spec.label, function()
            ForeverAHDB = ForeverAHDB or {}
            ForeverAHDB.rulesetOverride = spec.value
            FAH.currentMarket = nil
            local mkt = FAH:DetectMarketKey()
            FAH:InvalidateItemListCache()
            FAH:Print("Market set to |cffffd100" .. mkt .. "|r" .. (spec.value and " (run /reload to sync)" or " (auto-detect)"))
            panel:RefreshControls()
            FAH:NotifyUIUpdate("settings_changed")
        end)
        if not prevBtn then
            btn:SetPoint("TOPLEFT", rsDesc, "BOTTOMLEFT", 0, -10)
        else
            btn:SetPoint("LEFT", prevBtn, "RIGHT", 6, 0)
        end
        btn.rulesetValue = spec.value
        rulesetButtons[#rulesetButtons + 1] = btn
        prevBtn = btn
    end
    panel.rulesetButtons = rulesetButtons

    -- Bottom Action Buttons
    local openBrowserBtn = createButton(panel, 130, 26, "Open Browser", function()
        FAH:ShowMainWindow()
    end)
    openBrowserBtn:SetPoint("TOPLEFT", rulesetButtons[1], "BOTTOMLEFT", 0, -24)

    local openWatchBtn = createButton(panel, 130, 26, "Open Watchlist", function()
        FAH:ToggleWatchlistWindow()
    end)
    openWatchBtn:SetPoint("LEFT", openBrowserBtn, "RIGHT", 8, 0)

    local resetBtn = createButton(panel, 130, 26, "Reset Defaults", function()
        FAH:ResetSettings()
        panel:RefreshControls()
    end)
    resetBtn:SetPoint("LEFT", openWatchBtn, "RIGHT", 8, 0)

    function panel:RefreshControls()
        local market = FAH:GetMarketKey()
        local shared = FAH:GetSharedMarketData(market)
        local syncStr = (shared and shared.updatedAt and shared.updatedAt > 0)
            and FAH:FormatAge(shared.updatedAt)
            or "Not loaded"
        self.statusText:SetText(string.format(
            "Active Market: |cffffd100%s|r   |   Community Sync: |cff38bdf8%s|r",
            market, syncStr
        ))

        for i = 1, #self.checkboxes do
            local cb = self.checkboxes[i]
            cb:SetCheckedState(FAH:GetSetting(cb.settingKey))
        end

        local curOverride = ForeverAHDB and ForeverAHDB.rulesetOverride or nil
        for i = 1, #self.rulesetButtons do
            local b = self.rulesetButtons[i]
            b:SetActive(b.rulesetValue == curOverride)
        end
    end

    panel:SetScript("OnShow", function(self)
        self:RefreshControls()
    end)

    -- Register inside WoW's Options -> AddOns -> ForeverAH (modern Settings API + classic fallback)
    if Settings and Settings.RegisterCanvasLayoutCategory and Settings.RegisterAddOnCategory then
        local category = Settings.RegisterCanvasLayoutCategory(panel, "ForeverAH")
        category.ID = "ForeverAH"
        Settings.RegisterAddOnCategory(category)
        optionsCategory = category
    elseif InterfaceOptions_AddCategory then
        InterfaceOptions_AddCategory(panel)
    end

    return panel
end

function FAH:OpenOptionsPanel()
    if not optionsPanel then
        optionsPanel = buildOptionsPanel()
    end
    optionsPanel:RefreshControls()
    if Settings and Settings.OpenToCategory and optionsCategory then
        Settings.OpenToCategory(optionsCategory:GetID())
    elseif InterfaceOptionsFrame_OpenToCategory then
        InterfaceOptionsFrame_OpenToCategory(optionsPanel)
        InterfaceOptionsFrame_OpenToCategory(optionsPanel)
    end
end

-- ---------------------------------------------------------------------------
-- Public UI API
-- ---------------------------------------------------------------------------

local refreshPending = false

local function scheduleMainRefresh()
    if refreshPending then return end
    if C_Timer and C_Timer.After then
        refreshPending = true
        C_Timer.After(0.2, function()
            refreshPending = false
            if mainFrame and mainFrame:IsShown() then
                refreshMainWindow()
            end
        end)
    elseif mainFrame and mainFrame:IsShown() then
        refreshMainWindow()
    end
end

function FAH:InitUI()
    if not mainFrame then
        mainFrame = buildMainWindow()
    end
    if not watchFrame then
        watchFrame = buildWatchlistWindow()
    end
    if not optionsPanel then
        optionsPanel = buildOptionsPanel()
    end

    self:RegisterUICallback(function(reason)
        if reason == "scan_progress" or reason == "scan_start" or reason == "scan_end" then
            if mainFrame and mainFrame:IsShown() then
                updateScanButtonText()
            end
            return
        end
        if reason == "settings_changed" and optionsPanel and optionsPanel:IsShown() then
            optionsPanel:RefreshControls()
        end
        if reason == "live_price_update" then
            if mainFrame and mainFrame:IsShown() then
                scheduleMainRefresh()
            end
            return
        end
        if mainFrame and mainFrame:IsShown() then
            scheduleMainRefresh()
        end
        if watchFrame and watchFrame:IsShown() then
            refreshWatchlistWindow()
        end
    end)
end

function FAH:SelectItemInUI(itemID)
    if not itemID then return end
    local id = tonumber(itemID)
    if not id then return end
    state.selectedItemID = id
    if mainFrame and mainFrame:IsShown() then
        -- Fast path: update detail panel & highlight without re-sorting 7,600+ items
        if #state.allItems > 0 then
            refreshSidebarRows()
            refreshDetailPanel()
        else
            scheduleMainRefresh()
        end
    end
    if watchFrame and watchFrame:IsShown() then
        refreshWatchlistWindow()
    end
end

function FAH:ShowMainWindow()
    if not mainFrame then self:InitUI() end
    mainFrame:Show()
    updateScanButtonText()
    -- Defer full list load briefly so opening the AH frame stays instant
    scheduleMainRefresh()
end

function FAH:HideMainWindow()
    if mainFrame and mainFrame:IsShown() then
        mainFrame:Hide()
    end
end

function FAH:ToggleMainWindow()
    if not mainFrame then self:InitUI() end
    if mainFrame:IsShown() then
        self.openedByAH = false
        mainFrame:Hide()
    else
        self.openedByAH = false
        refreshMainWindow()
        mainFrame:Show()
    end
end

function FAH:ToggleWatchlistWindow()
    if not watchFrame then self:InitUI() end
    if watchFrame:IsShown() then
        watchFrame:Hide()
    else
        refreshWatchlistWindow()
        watchFrame:Show()
    end
end
