-- Replicated Suite · 治疗团队覆盖层
-- 作者：Replicated
-- QQ群：1104129461
-- 独立表现 Consumer，仅消费已提交 Healer Recommendation 与 Roster 投影。
-- 架构：RaidTeam 表示团队身份（TeamRosterV3 权威，teamIndex 1/2）；RaidPanel 为各自具有矩形几何的 A/B 屏幕容器；
-- Calibration 为每面板一个矩形，单元格由此推导。
-- 面板绑定团队可运行时变化而不改几何；几何归面板，单列表仅 A，双列表显示 A/B。每面板一次创建 50 个池槽，高亮由 v3.healer.updated 驱动，不逐帧全量扫描。
if ReplicatedSuite == nil or ReplicatedSuite.BootError ~= nil then return end
local S = ReplicatedSuite
local Feature = S.Features and S.Features.Healer or nil
if type(Feature) ~= "table" or type(S.UI) ~= "table" or type(S.Scheduler) ~= "table" then return end
local FEATURE_ID = "combat_healer"

S.UIV3 = S.UIV3 or {}
S.UIV3.HealerRaidOverlay = S.UIV3.HealerRaidOverlay or {}
local P = S.UIV3.HealerRaidOverlay

P.version = 4
P.NativeRosterGeometryContractVersion = 2
P.ColumnMajorSlotContractVersion = 2
P.StackedHalfRosterContractVersion = 1
P.owner = "v3:healer_raid_overlay"
P.consumerToken = "presentation:healer_raid_overlay"
P.taskName = "v3_healer_raid_overlay_effect"
P.running = P.running == true
P.consumerHeld = P.consumerHeld == true
P.taskActive = P.taskActive == true
P.calibrationMode = P.calibrationMode == true
P.panels = P.panels or {}
P.bindings = P.bindings or {}
P.candidates = P.candidates or {}
P.candidateSlots = P.candidateSlots or {}
P.candidatePanels = P.candidatePanels or {}
P.displayRows = P.displayRows or {}
P.slotRows = P.slotRows or {}
P.activePanels = P.activePanels or {}
P.rosterCount = tonumber(P.rosterCount) or 0
P.selfSlot = P.selfSlot or nil
P.locateUntil = tonumber(P.locateUntil) or 0
P.metrics = P.metrics or { starts=0, stops=0, refreshes=0, effectTicks=0, allocatedPanels=0, dragCommits=0 }
P.activeOwner = P.activeOwner or {}

local SLOTS_PER_PANEL = 50
local HALF_COLS, HALF_ROWS, HALF_SLOTS = 5, 5, 25
local DEFAULT_PANEL_WIDTH, DEFAULT_PANEL_HEIGHT = 340, 400
local DEFAULT_COLOR = { r=1, g=0.2, b=0.2, a=0.9 }
local function N(value, fallback) return tonumber(value) or tonumber(fallback) or 0 end
local function FeatureEnabled() return S.FeatureRuntime ~= nil and S.FeatureRuntime:IsEnabled(FEATURE_ID) == true end
local function Settings()
    local value = type(Feature.GetPresentationProjection) == "function" and Feature:GetPresentationProjection("raid") or nil
    return type(value) == "table" and value or {
        enabled=false, effectMode=1, showRanks=true, rankCount=10, rankFontSize=10,
        calibration=false, proximityMode=true, mode="auto", singleTeamId=0,
        testColors=false, slotNumbers=true, showMyself=false, panels={},
    }
end

-- 测试颜色模式使用确定性 HSL->RGB（h ∈ [0,1]）。
local function HslColor(h, s, l)
    h = (h % 1 + 1) % 1
    local r, g, b
    if s <= 0 then r, g, b = l, l, l
    else
        local q = l < 0.5 and l * (1 + s) or l + s - l * s
        local p = 2 * l - q
        local function Hue(pq, tt)
            if tt < 0 then tt = tt + 1 end
            if tt > 1 then tt = tt - 1 end
            if tt < 1/6 then return pq + (q - pq) * 6 * tt end
            if tt < 1/2 then return q end
            if tt < 2/3 then return pq + (q - pq) * (2/3 - tt) * 6 end
            return pq
        end
        r, g, b = Hue(p, h + 1/3), Hue(p, h), Hue(p, h - 1/3)
    end
    return r, g, b
end

local function AnimatedAlpha(color, mode, nowMs)
    local base = math.max(0.05, math.min(1, N(color and color.a, 1)))
    mode = math.floor(N(mode, 1))
    if mode == 2 then return base * (0.65 + 0.35 * ((math.sin(N(nowMs) / 180) + 1) * 0.5)) end
    if mode == 3 then return base * (((math.floor(N(nowMs) / 300) % 2) == 0) and 1 or 0.48) end
    return base
end

local function NewColorDrawable(parent, layer)
    if parent == nil or type(parent.CreateColorDrawable) ~= "function" then return nil end
    local ok, drawable = pcall(function() return parent:CreateColorDrawable(1, 1, 1, 1, layer or "overlay") end)
    return ok and drawable or nil
end

local function LayoutRevision()
    local layout = S.Layout
    if layout and type(layout.GetUiEnvironmentRevision) == "function" then return layout:GetUiEnvironmentRevision() end
    return layout and N(layout.metricsRevision) or 0
end

local function AppliedVisual(panel, revision)
    local applied = panel.appliedVisual
    if applied and (panel.visualRevision ~= revision or panel.visualGeneration ~= S.Generation or panel.visualParent ~= UIParent) then
        -- 定位和动画可先于布局/名单发布到达；先失效旧表现，不在动画中写几何。
        local ui = S.UI
        if type(ui.InvalidateNativeState) == "function" then
            for widget in pairs(applied) do ui:InvalidateNativeState(widget) end
        end
        applied = nil
    end
    if applied == nil then
        applied = {}
        panel.appliedVisual = applied
        panel.visualRevision, panel.visualGeneration, panel.visualParent = revision, S.Generation, UIParent
    end
    return applied
end

local function VisualState(applied, widget)
    local state = applied[widget]
    if state == nil then state = {}; applied[widget] = state end
    return state
end

local function ApplyVisible(applied, widget, value, panelShown, owner)
    if widget == nil then return end
    local ui = S.UI
    if type(ui.EnsureVisible) ~= "function" then ui:SetVisible(widget, value, owner); return end
    local state = VisualState(applied, widget)
    if state.visible == value and (not state.verifyVisible or not panelShown) then return end
    local accepted = ui:EnsureVisible(widget, value, owner)
    local actual, known
    if type(ui.NativeVisibleReadback) == "function" then actual, known = ui:NativeVisibleReadback(widget) end
    if known == true and actual ~= value then
        -- Show(false) 也能返回最终布尔值。只有读回不一致时撤销框架的确认，确保隐藏祖先下仍会重试。
        if type(ui.InvalidateNativeState) == "function" then ui:InvalidateNativeState(widget, "visible") end
        accepted = false
    end
    if accepted == true then
        state.visible = value
        -- 隐藏父窗可能让局部可见性无法确认，父窗重现后补一次读回。
        state.verifyVisible = not known and type(ui.NativeVisibleReadback) == "function" and type(widget.IsVisible) == "function"
    else
        state.visible, state.verifyVisible = nil, nil
    end
end

local function ApplyColor(applied, widget, r, g, b, a, owner)
    if widget == nil then return end
    local ui = S.UI
    if type(ui.EnsureColor) ~= "function" then ui:SetColor(widget, r, g, b, a, owner); return end
    local state = VisualState(applied, widget)
    if state.red == r and state.green == g and state.blue == b and state.alpha == a then return end
    if ui:EnsureColor(widget, r, g, b, a, owner) == true then
        state.red, state.green, state.blue, state.alpha = r, g, b, a
    else
        state.red, state.green, state.blue, state.alpha = nil, nil, nil, nil
    end
end

local function ApplyText(applied, widget, text, owner)
    local ui = S.UI
    if type(ui.EnsureText) ~= "function" then ui:SetText(widget, text, owner); return end
    local state = VisualState(applied, widget)
    if state.text == text then return end
    state.text = ui:EnsureText(widget, text, owner) == true and text or nil
end

function P:MakePanel(id)
    local settings = Settings()
    local bindings = self.bindings or {}
    local geometry = nil
    for _, b in ipairs(bindings) do if b.id == id then geometry = b.geometry; break end end
    if geometry == nil then
        local raid = type(settings.panels) == "table" and settings.panels[id] or nil
        geometry = type(raid) == "table" and raid.geometry or { x=(id == "B") and 360 or 0, y=140, width=DEFAULT_PANEL_WIDTH, height=DEFAULT_PANEL_HEIGHT }
    end
    local root, err
    local adapter = S.UIV3NativeAdapter
    if type(adapter) == "table" and type(adapter.CreateRootWindow) == "function" then
        root, err = adapter:CreateRootWindow("v3_healer_raid_panel_" .. tostring(id), P.owner)
    end
    if root == nil then
        root, err = S.UI:CreateEmptyWidget(UIParent, "v3_healer_raid_panel_" .. tostring(id), N(geometry.x), N(geometry.y), N(geometry.width,DEFAULT_PANEL_WIDTH), N(geometry.height,DEFAULT_PANEL_HEIGHT), false, P.owner)
    end
    if root == nil then return nil, err end
    root.rsUiOwner = P.owner
    local calibrationBg = NewColorDrawable(root, "artwork")
    local borders = { NewColorDrawable(root,"overlay"), NewColorDrawable(root,"overlay"), NewColorDrawable(root,"overlay"), NewColorDrawable(root,"overlay") }
    local title = S.UI:CreateLabel(root, "v3_healer_raid_title_" .. tostring(id), "队伍面板 " .. tostring(id), 5, 2, 180, 18, 10, "strong", "LEFT", true)
    if S.Theme and S.Theme.SetWorldTextPalette then S.Theme:SetWorldTextPalette(title) end
    local slots, ranks, calibrationLabels = {}, {}, {}
    for localIndex = 1, SLOTS_PER_PANEL do
        slots[localIndex] = NewColorDrawable(root, "overlay")
        ranks[localIndex] = S.UI:CreateLabel(root, "v3_healer_raid_rank_" .. tostring(id) .. "_" .. tostring(localIndex), "", 0, 0, 24, 14, 10, "strong", "CENTER", true)
        calibrationLabels[localIndex] = S.UI:CreateLabel(root, "v3_healer_raid_cal_" .. tostring(id) .. "_" .. tostring(localIndex), tostring(localIndex), 0, 0, 24, 14, 8, "muted", "CENTER", false)
        if S.Theme and S.Theme.SetWorldTextPalette then
            S.Theme:SetWorldTextPalette(ranks[localIndex]);S.Theme:SetWorldTextPalette(calibrationLabels[localIndex])
        end
        if ranks[localIndex] then ranks[localIndex].rsManualTextColor=true end -- 数字 alpha 由治疗 HUD 用户配置所有。
        if slots[localIndex] == nil or ranks[localIndex] == nil or calibrationLabels[localIndex] == nil then
            S.UI:SetVisible(root, false, P.owner)
            return nil, "raid_overlay_child_create_failed"
        end
    end
    local panel = { id=id, window=root, calibrationBg=calibrationBg, borders=borders, title=title, slots=slots, ranks=ranks, calibrationLabels=calibrationLabels, moving=false }
    S.UI:SetVisible(root, false, P.owner)
    if type(S.UI.EnsurePickable) ~= "function" then
        return nil, "healer_raid_pickable_contract_unavailable"
    end
    local initialPickOk, _, initialPickErr = S.UI:EnsurePickable(root, false, P.owner)
    if initialPickOk ~= true then return nil, "healer_raid_initial_pickable_failed:" .. tostring(initialPickErr or "unknown") end
    if type(S.UI.TryInteractionCall) ~= "function" or type(S.UI.RequireHandler) ~= "function" then
        S.UI:SetVisible(root, false, P.owner)
        return nil, "critical_interaction_contract_unavailable"
    end
    local dragEnabled, dragErr = S.UI:TryInteractionCall(root, "EnableDrag", false)
    if dragEnabled ~= true then
        S.UI:SetVisible(root, false, P.owner)
        return nil, "healer_raid_enable_drag_failed:" .. tostring(dragErr or "rejected")
    end

    local startBound, startErr = S.UI:RequireHandler(root, "OnDragStart", function()
        local current = Settings()
        if current.calibration ~= true then return false end
        if type(S.UI.BeginNativeGeometryLease) == "function" then
            local leaseOk = S.UI:BeginNativeGeometryLease(root, P.owner, "healer_raid_calibration")
            if leaseOk ~= true then return false end
        end
        -- RU Effective 几何可能返回 logical 或 scaled 单位；手势开始只校准一次，DragStop 用冻结 effectiveScale。
        -- viewport 签名只用于拒绝跨分辨率提交，不能再无条件除 uiScale。
        if S.Layout ~= nil and type(S.Layout.GetWindowLogicalRect) == "function" then
            local _, _, _, _, unit = S.Layout:GetWindowLogicalRect(root)
            panel.geometryUnitScale = type(unit) == "table" and unit.effectiveScale or nil
            panel.dragViewport = type(S.Layout.MakeSignature) == "function" and S.Layout:MakeSignature(S.Layout:GetContext()) or nil
        end
        local moving = S.UI:TryInteractionCall(root, "StartMoving")
        if moving ~= true then
            if type(S.UI.EndNativeGeometryLease) == "function" then S.UI:EndNativeGeometryLease(root, P.owner) end
            panel.geometryUnitScale, panel.dragViewport = nil, nil
            return false
        end
        -- Native 移动会绕过布局缓存，拖动结束要允许恢复原有已提交矩形。
        panel.appliedLayout = nil
        panel.moving = true
        return true
    end, "v3_healer_raid_drag_start_" .. tostring(id))
    local stopBound, stopErr = S.UI:RequireHandler(root, "OnDragStop", function()
        if panel.moving ~= true then return false end
        if type(root.StopMovingOrSizing) == "function" then pcall(function() root:StopMovingOrSizing() end) end
        if type(S.UI.EndNativeGeometryLease) == "function" then S.UI:EndNativeGeometryLease(root, P.owner) end
        panel.moving = false
        local x, y = nil, nil
        if S.Layout ~= nil and type(S.Layout.GetWindowLogicalRect) == "function" then
            x, y = S.Layout:GetWindowLogicalRect(root, panel.geometryUnitScale)
        end
        local viewportChanged = false
        if panel.dragViewport ~= nil and S.Layout ~= nil and type(S.Layout.MakeSignature) == "function" then
            local context = S.Layout:GetContext(true)
            viewportChanged = panel.dragViewport ~= S.Layout:MakeSignature(context)
        end
        panel.geometryUnitScale, panel.dragViewport = nil, nil
        if viewportChanged == true then
            -- 分辨率/UI Scale 在拖动期间改变时，Native 终点与起点已不在同一坐标事实中；
            -- 直接恢复 Store 中最后一次已提交几何，迟到 DragStop 没有写权限。
            P:LayoutPanel(id)
            return true
        end
        if tonumber(x) ~= nil and tonumber(y) ~= nil then
            local current = Settings()
            local saved = type(current.panels) == "table" and current.panels[id] or nil
            local geometryNow = type(saved) == "table" and saved.geometry or nil
            local ok = Feature.Commands:SetRaidPanelRect(id, {
                x=x, y=y,
                width=N(geometryNow and geometryNow.width, DEFAULT_PANEL_WIDTH),
                height=N(geometryNow and geometryNow.height, DEFAULT_PANEL_HEIGHT),
            })
            if ok == true then P.metrics.dragCommits = (tonumber(P.metrics.dragCommits) or 0) + 1 end
        end
        P:LayoutPanel(id)
        return true
    end, "v3_healer_raid_drag_stop_" .. tostring(id))
    if startBound ~= true or stopBound ~= true then
        S.UI:SetVisible(root, false, P.owner)
        return nil, tostring(startErr or stopErr or "healer_raid_required_handler_failed")
    end
    self.panels[id] = panel
    return panel
end

function P:EnsurePanels(bindings)
    local ok = true
    local err = nil
    for _, b in ipairs(bindings) do
        if self.panels[b.id] == nil then
            local panel, perr = self:MakePanel(b.id)
            if panel == nil then ok = false; err = perr end
        end
    end
    self.metrics.allocatedPanels = 0
    for _ in pairs(self.panels) do self.metrics.allocatedPanels = self.metrics.allocatedPanels + 1 end
    return ok, err
end

function P:LayoutPanel(id)
    local panel = self.panels[id]
    if panel == nil or panel.moving == true then return true end
    local settings = self.settings or Settings() -- 布局与本轮高亮共用 Start/Reconcile 的 detached 配置。
    local geometry = nil
    for _, b in ipairs(self.bindings) do if b.id == id then geometry = b.geometry; break end end
    if geometry == nil then
        local raid = type(settings.panels) == "table" and settings.panels[id] or nil
        geometry = type(raid) == "table" and raid.geometry or { x=(id == "B") and 360 or 0, y=140, width=DEFAULT_PANEL_WIDTH, height=DEFAULT_PANEL_HEIGHT }
    end
    if type(geometry) ~= "table" then return false end
    local panelX, panelY = N(geometry.x), N(geometry.y)
    local width, height = math.max(120, N(geometry.width, DEFAULT_PANEL_WIDTH)), math.max(160, N(geometry.height, DEFAULT_PANEL_HEIGHT))
    local rankFont = N(settings.rankFontSize, 10)
    local corner = math.floor(N(settings.rankCorner, 2))
    local rankOffsetX, rankOffsetY = N(settings.rankOffsetX, 1), N(settings.rankOffsetY, 1)
    local revision = LayoutRevision()
    local invalidateNative = panel.layoutRevision ~= nil and (panel.layoutRevision ~= revision
        or panel.layoutGeneration ~= S.Generation or panel.layoutParent ~= UIParent)
    local previous = panel.appliedLayout
    if not invalidateNative and previous and previous.x == panelX and previous.y == panelY
        and previous.width == width and previous.height == height and previous.font == rankFont
        and previous.corner == corner and previous.offsetX == rankOffsetX and previous.offsetY == rankOffsetY then
        return true
    end
    panel.appliedLayout = nil

    local ui, owner, accepted = S.UI, self.owner, true
    if invalidateNative then
        panel.appliedVisual = nil
        if type(ui.InvalidateNativeState) == "function" then
            if panel.title ~= nil then ui:InvalidateNativeState(panel.title) end
            for _, rank in ipairs(panel.ranks) do
                if rank.style ~= nil then ui:InvalidateNativeState(rank.style) end
            end
        end
    end
    local function Place(widget, parent, x, y, w, h, font)
        if widget == nil then return end -- 校准边框和底色为可选 drawable。
        if invalidateNative and type(ui.InvalidateNativeState) == "function" then ui:InvalidateNativeState(widget) end
        local anchorOk = ui:EnsureAnchor(widget, parent, x, y, owner)
        local extentOk = ui:EnsureExtent(widget, w, h, owner)
        local fontOk = font == nil or ui:EnsureFontSize(widget, font, owner)
        accepted = accepted and anchorOk == true and extentOk == true and fontOk == true
    end
    -- 几何常量对齐已验证旧治疗覆盖层。
    -- (参考的项目1 replicatedhealer_core2.lua:453-458 / rh_config.lua:95-98):
    -- outerPad=4、标题预留=22、列间距=4、行间距=1、区域间距=8；
    -- 默认 340x400 面板得到 sectionH=196、cellW=63、slotHeight=33，精确复现已验证槽位几何，避免初稿 5px 网格（192/63/34）压缩行。
    local outerPadX, outerPadY, cellGapX, cellGapY, sectionGapY, titlePadY = 4, 0, 4, 1, 8, 22
    local sectionH = math.max(60, math.floor((height - outerPadY * 2 - sectionGapY) / 2))
    local cellW = math.max(6, math.floor((width - outerPadX * 2 - (HALF_COLS - 1) * cellGapX) / HALF_COLS))
    local cellH = math.max(6, math.floor((sectionH - titlePadY - (HALF_ROWS - 1) * cellGapY) / HALF_ROWS))
    Place(panel.window, "UIParent", panelX, panelY, width, height)
    Place(panel.calibrationBg, panel.window, 0, 0, width, height)
    Place(panel.borders[1], panel.window, 0, 0, width, 2)
    Place(panel.borders[2], panel.window, 0, height - 2, width, 2)
    Place(panel.borders[3], panel.window, 0, 0, 2, height)
    Place(panel.borders[4], panel.window, width - 2, 0, 2, height)
    local rw, rh = math.max(18, rankFont * 2), math.max(12, rankFont + 4)
    -- 原生团队由上下两个 25 槽区域组成，1..25 在上、26..50 在下；每半区为列优先 5x5，不能按 10 列×5 行处理。
    for i = 1, SLOTS_PER_PANEL do
        local half = i > HALF_SLOTS and 1 or 0
        local within = ((i - 1) % HALF_SLOTS) + 1
        local col = math.floor((within - 1) / HALF_ROWS)
        local row = (within - 1) % HALF_ROWS
        local x = outerPadX + col * (cellW + cellGapX)
        local y = outerPadY + half * (sectionH + sectionGapY) + titlePadY + row * (cellH + cellGapY)
        Place(panel.slots[i], panel.window, x, y, cellW, cellH)
        Place(panel.calibrationLabels[i], panel.window, x, y, cellW, cellH)
        local rx = (corner == 2 or corner == 4) and (x + cellW - rw - rankOffsetX) or (x + rankOffsetX)
        local ry = (corner == 3 or corner == 4) and (y + cellH - rh - rankOffsetY) or (y + rankOffsetY)
        Place(panel.ranks[i], panel.window, rx, ry, rw, rh, rankFont)
    end
    panel.layoutRevision, panel.layoutGeneration, panel.layoutParent = revision, S.Generation, UIParent
    -- accepted=true 也包括原生已对齐；若任一布局写被拒，下一轮重新核对本面板。
    if accepted then
        panel.appliedLayout = { x=panelX, y=panelY, width=width, height=height, font=rankFont,
            corner=corner, offsetX=rankOffsetX, offsetY=rankOffsetY }
    end
    return accepted
end

function P:LayoutAll()
    for id in pairs(self.panels) do self:LayoutPanel(id) end
end

-- 按团队身份把成员映射到面板和局部槽下标；玩家（teamIndex 0/isSelf）解析到仅单列表的面板。
function P:GetOverlaySlot(member)
    local team = tonumber(member and member.teamIndex) or 0
    local memberIndex = tonumber(member and member.memberIndex) or 0
    if memberIndex < 1 or memberIndex > SLOTS_PER_PANEL then return nil, nil end
    for _, b in ipairs(self.bindings) do
        if b.team == team or (team == 0 and b.isOnly == true) then
            local panel = self.panels[b.id]
            if panel ~= nil then return panel, memberIndex end
        end
    end
    return nil, nil
end

function P:RefreshProjection()
    if self.running ~= true then return false end
    local projection, roster
    if type(Feature.GetRaidOverlayProjection) == "function" then projection, roster = Feature:GetRaidOverlayProjection() end
    self.displayRows = type(projection) == "table" and type(projection.rows) == "table" and projection.rows or {}
    self.candidates = {}
    self.candidateSlots = {}
    self.candidatePanels = {}
    self.slotRows = {}
    self.activePanels = {}
    self.selfSlot = nil
    for _, panel in pairs(self.panels) do panel.maxMemberIndex = 0 end
    -- 几何跟随原生名单人数，不跟随推荐投影；超距/死亡成员虽可能不在 displayRows 中，仍占原生队伍格，须保持覆盖宽度稳定。
    -- Feature 第二返回是本轮颜色投影使用的 detached 名单，不保留到下一轮；混版本首返回 Facade 仍走旧读取。
    if type(roster) ~= "table" then roster = type(Feature.GetRosterProjection) == "function" and Feature:GetRosterProjection() or nil end
    for _, member in ipairs(type(roster) == "table" and type(roster.members) == "table" and roster.members or {}) do
        local panel = self:GetOverlaySlot(member)
        if panel ~= nil then
            self.activePanels[panel.id] = true
            panel.maxMemberIndex = math.max(tonumber(panel.maxMemberIndex) or 0, tonumber(member.memberIndex) or 0)
        end
    end
    for _, row in ipairs(self.displayRows) do
        local panel, index = self:GetOverlaySlot(row)
        local slot = panel ~= nil and panel.slots[index] or nil
        if slot ~= nil then self.slotRows[slot] = row end
        if row.isCandidate == true then
            local candidateIndex = #self.candidates + 1
            self.candidates[candidateIndex] = row
            self.candidateSlots[candidateIndex] = slot
            self.candidatePanels[candidateIndex] = panel
        end
        if row.isSelf == true then self.selfSlot = panel ~= nil and { id = panel.id, index = index } or nil end
    end
    self.rosterCount = type(projection) == "table" and tonumber(projection.rosterCount) or 0
    self.metrics.refreshes = (tonumber(self.metrics.refreshes) or 0) + 1
    self:LayoutAll()
    local highlighted, highlightErr = self:RefreshHighlights()
    if highlighted == false then return false, highlightErr end
    return true
end

function P:RefreshHighlights(nowMs)
    if self.running ~= true then return false end
    -- Start/Reconcile 在设置事件边沿取得 detached 配置，
    -- 生命发布/颜色动画复用它；不在每次高亮刷新重复复制 panels/geometry。
    local settings = self.settings or Settings()
    local calibration = settings.calibration == true
    local useRaidRuntime = self.rosterCount > 1
    nowMs = nowMs or (S.NowMs and S.NowMs() or 0)
    -- 发布时解析的最终占用可供当前高亮、定位和下一次动画使用。
    local slotRows, owner = self.slotRows, self.owner
    local revision = LayoutRevision()
    for id, panel in pairs(self.panels) do
        local show = calibration == true or (useRaidRuntime and self.activePanels[id] == true)
        S.UI:SetVisible(panel.window, show, self.owner)
        if type(S.UI.EnsurePickable) ~= "function" then return false, "healer_raid_pickable_contract_unavailable" end
        local pickOk, _, pickErr = S.UI:EnsurePickable(panel.window, calibration, self.owner)
        if pickOk ~= true then return false, "healer_raid_pickable_state_failed:" .. tostring(id) .. ":" .. tostring(pickErr or "unknown") end
        if type(S.UI.TryInteractionCall) == "function" then
            local dragOk, dragStateErr = S.UI:TryInteractionCall(panel.window, "EnableDrag", calibration)
            if dragOk ~= true then return false, "healer_raid_drag_state_failed:" .. tostring(id) .. ":" .. tostring(dragStateErr or "rejected") end
        else
            return false, "critical_interaction_contract_unavailable"
        end
        if show then
            S.UI:TrySetUILayer(panel.window, "system")
            if type(panel.window.Raise) == "function" then pcall(function() panel.window:Raise() end) end
        end
        local applied = AppliedVisual(panel, revision)
        ApplyVisible(applied, panel.calibrationBg, calibration, show, owner)
        ApplyColor(applied, panel.calibrationBg, 0.04, 0.30, 0.58, 0.52, owner)
        ApplyVisible(applied, panel.title, false, show, owner)
        for _, border in ipairs(panel.borders) do
            ApplyVisible(applied, border, calibration, show, owner)
            ApplyColor(applied, border, 0.18, 0.82, 1.00, 0.92, owner)
        end
        local calibrationSlots = SLOTS_PER_PANEL
        for i = 1, SLOTS_PER_PANEL do
            local calibrationCell = calibration and i <= calibrationSlots
            local slot, row = panel.slots[i], slotRows[panel.slots[i]]
            local runtimeCell = useRaidRuntime and row ~= nil
            local rankVisible = runtimeCell and not calibration and row.isCandidate == true
                and settings.showRanks == true and N(row.rank, 99) <= N(settings.rankCount, 10)
            -- rank/slot 都只提交最终可见性；退出校准、成员离队和定位闪光结束
            -- 同样通过这一轮最终状态隐藏，避免保留已离队成员或旧排名。
            ApplyVisible(applied, panel.ranks[i], rankVisible == true, show, owner)
            ApplyVisible(applied, panel.calibrationLabels[i], calibrationCell, show, owner)
            local locateCell = (useRaidRuntime or calibration) and nowMs < self.locateUntil and self.selfSlot ~= nil
                and self.selfSlot.id == id and self.selfSlot.index == i
            ApplyVisible(applied, slot, (calibrationCell or runtimeCell or locateCell) == true, show, owner)
            if calibrationCell then
                ApplyColor(applied, slot, 0.18, 0.72, 1.00, 0.16, owner)
            elseif runtimeCell then
                local r, g, b, a
                if settings.testColors == true then
                    local hue = ((tonumber(row.teamIndex) or 1) - 1) * 0.5 + (tonumber(row.memberIndex) or 1) / (SLOTS_PER_PANEL + 1)
                    r, g, b = HslColor(hue, 0.65, 0.55)
                    a = 0.55
                else
                    local color = type(row.color) == "table" and row.color or DEFAULT_COLOR
                    r, g, b = N(color.r, 1), N(color.g, 0.2), N(color.b, 0.2)
                    a = row.isCandidate == true and AnimatedAlpha(color, settings.effectMode, nowMs) or N(color.a, 0.42)
                end
                ApplyColor(applied, slot, r, g, b, a, owner)
            end
            if rankVisible then
                ApplyText(applied, panel.ranks[i], tostring(row.rank or ""), owner)
                ApplyColor(applied, panel.ranks[i].style, 1, 1, 1, N(settings.rankAlpha, 1), owner)
            end
            if locateCell then
                ApplyColor(applied, slot, 1, 1, 0.2, 0.95, owner)
            end
        end
    end
    return true
end

function P:AnimateTick()
    if self.running ~= true then return false end
    local settings = self.settings or Settings() -- 动画只读已提交配置，设置事件由 Reconcile 失效缓存。
    if math.floor(N(settings.effectMode, 1)) == 1 then return true end
    local nowMs = S.NowMs and S.NowMs() or 0
    local revision = LayoutRevision()
    for index, candidate in ipairs(self.candidates) do
        local slot = self.candidateSlots[index]
        if slot ~= nil then
            local applied = AppliedVisual(self.candidatePanels[index], revision)
            local color = type(candidate.color) == "table" and candidate.color or DEFAULT_COLOR
            ApplyColor(applied, slot, N(color.r, 1), N(color.g, 0.2), N(color.b, 0.2), AnimatedAlpha(color, settings.effectMode, nowMs), self.owner)
        end
    end
    return true
end

function P:ReconcileEffectTask()
    local settings = self.settings or Settings() -- 任务需求与高亮共用同一配置快照。
    local needTask = self.running == true and self.calibrationMode ~= true and math.floor(N(settings.effectMode, 1)) ~= 1
    if needTask and self.taskActive and type(S.Scheduler.SetTaskInterval)=="function" then S.Scheduler:SetTaskInterval(self.taskName,N(settings.refreshMs,100),true) end
    if needTask and self.taskActive ~= true then
        self.taskActive = (S.Scheduler.AddHighFrequencyTask or S.Scheduler.AddTask)(S.Scheduler,self.taskName, N(settings.refreshMs,100), function()
            self.metrics.effectTicks = (tonumber(self.metrics.effectTicks) or 0) + 1
            return self:AnimateTick()
        end, false, self, "P4", 1) == true
    elseif not needTask and self.taskActive == true then
        S.Scheduler:RemoveTask(self.taskName); self.taskActive = false
    end
    return needTask == false or self.taskActive == true
end

function P:Start(reason)
    if self.running == true then return true end
    local settings = Settings()
    self.settings = settings
    local calibration = settings.calibration == true
    local runtimeMode = FeatureEnabled() and settings.enabled == true
    self.bindings = type(Feature.GetEffectivePanelBindings) == "function" and Feature:GetEffectivePanelBindings() or {}
    if calibration ~= true and runtimeMode ~= true then return true end
    local ok, err = self:EnsurePanels(self.bindings)
    if ok ~= true then return false, err end
    self:LayoutAll()
    self.calibrationMode = calibration
    if calibration == true then
        ok, err = Feature:AcquirePreviewConsumer(self.consumerToken)
        if ok ~= true then return false, err end
        -- 校准只持有预览租约；门禁和 Aura 验收均要求校准时 consumerHeld=false，不能把预览计为普通 Consumer 而误报 healer_v3_visual_lifecycle。
        self.previewHeld = true
        self.consumerHeld = false
    else
        ok, err = Feature:AcquireConsumer(self.consumerToken)
        if ok ~= true then return false, err end
        self.consumerHeld = true
    end
    local releaseLease = function()
        if self.consumerHeld == true then Feature:ReleaseConsumer(self.consumerToken); self.consumerHeld=false end
        if self.previewHeld == true then Feature:ReleaseConsumer(self.consumerToken); self.previewHeld=false end
    end
    if S.Events == nil or type(S.Events.SubscribeInternal) ~= "function" then releaseLease(); return false,"event bus unavailable" end
    ok = S.Events:SubscribeInternal("v3.healer.updated", self.activeOwner, function() self:RefreshProjection() end)
    if ok ~= true then releaseLease(); return false,"raid overlay event subscribe failed" end
    ok = S.Events:SubscribeInternal("v3.healer.locate_self", self.activeOwner, function() self.locateUntil = (S.NowMs and S.NowMs() or 0) + 2500; self:RefreshHighlights() end)
    if ok ~= true then releaseLease(); return false,"raid overlay locate event subscribe failed" end
    self.running = true
    self.metrics.starts = (tonumber(self.metrics.starts) or 0) + 1
    self:RefreshProjection()
    if self:ReconcileEffectTask() ~= true then self:Stop("effect_task_failed"); return false,"raid overlay effect scheduler failed" end
    return true
end

function P:Stop(reason)
    if self.consumerHeld == true then
        local ok, err = Feature:ReleaseConsumer(self.consumerToken)
        if ok ~= true and FeatureEnabled() then return false, err end
        self.consumerHeld=false
    end
    if self.previewHeld == true then
        local ok, err = Feature:ReleaseConsumer(self.consumerToken)
        if ok ~= true then return false, err end
        self.previewHeld=false
    end
    if self.taskActive == true then S.Scheduler:RemoveTask(self.taskName); self.taskActive=false end
    if S.Events ~= nil and type(S.Events.UnsubscribeInternalOwner) == "function" then S.Events:UnsubscribeInternalOwner(self.activeOwner) end
    for _, panel in pairs(self.panels) do
        -- Stop/模式切换必须主动终止 Native move + lease。
        -- 仅把 moving=false 会让客户端仍保留拖动捕获；迟到 DragStop 可能在重建后再次触碰旧几何。
        -- 这里先撤销交互再隐藏，且清空冻结单位/viewport，生命周期关闭不写任何用户配置。
        if panel.moving == true and type(panel.window.StopMovingOrSizing) == "function" then
            pcall(function() panel.window:StopMovingOrSizing() end)
        end
        if panel.moving == true and type(S.UI.EndNativeGeometryLease) == "function" then
            S.UI:EndNativeGeometryLease(panel.window, self.owner)
        end
        panel.moving = false
        panel.appliedLayout = nil
        panel.appliedVisual = nil
        panel.geometryUnitScale, panel.dragViewport = nil, nil
        S.UI:SetVisible(panel.window, false, self.owner)
        if type(S.UI.EnsurePickable) == "function" then S.UI:EnsurePickable(panel.window, false, self.owner) end
    end
    if self.running == true then self.metrics.stops = (tonumber(self.metrics.stops) or 0) + 1 end
    self.running=false; self.calibrationMode=false; self.rosterCount=0; self.selfSlot=nil
    self.candidates, self.candidateSlots, self.candidatePanels, self.displayRows, self.slotRows = {}, {}, {}, {}, {}
    return true
end

function P:Reconcile(reason)
    local settings = Settings()
    self.settings = settings
    self.bindings = type(Feature.GetEffectivePanelBindings) == "function" and Feature:GetEffectivePanelBindings() or {}
    local calibration = settings.calibration == true
    local shouldRun = calibration or (FeatureEnabled() and settings.enabled == true)
    if shouldRun then
        if self.running == true and self.calibrationMode ~= calibration then
            local stopped, stopErr = self:Stop("raid_overlay_mode_switch")
            if stopped ~= true then return false, stopErr end
        end
        if self.running ~= true then
            local ok, err = self:Start(reason)
            if ok ~= true then return false, err end
        end
        local ok, err = self:EnsurePanels(self.bindings)
        if ok ~= true then return false, err end
        if calibration == true and type(Feature.HasConsumer) == "function" and Feature:HasConsumer(self.consumerToken) ~= true then
            ok, err = Feature:AcquirePreviewConsumer(self.consumerToken)
            if ok ~= true then return false, err end
            self.previewHeld = true
            if S.Events ~= nil and type(S.Events.SubscribeInternal) == "function" then
                S.Events:SubscribeInternal("v3.healer.updated", self.activeOwner, function() self:RefreshProjection() end)
                S.Events:SubscribeInternal("v3.healer.locate_self", self.activeOwner, function() self.locateUntil = (S.NowMs and S.NowMs() or 0) + 2500; self:RefreshHighlights() end)
            end
        end
        self:LayoutAll(); self:RefreshProjection(); return self:ReconcileEffectTask()
    end
    return self:Stop(reason)
end

function P:Describe()
    return {
        version=self.version, nativeRosterGeometryContractVersion=self.NativeRosterGeometryContractVersion, columnMajorSlotContractVersion=self.ColumnMajorSlotContractVersion, running=self.running==true, calibrationMode=self.calibrationMode==true, consumerHeld=self.consumerHeld==true,
        taskActive=self.taskActive==true, previewHeld=self.previewHeld==true, allocatedPanels=self.metrics.allocatedPanels, rosterCount=tonumber(self.rosterCount) or 0,
        refreshes=tonumber(self.metrics.refreshes) or 0, effectTicks=tonumber(self.metrics.effectTicks) or 0,
        dragCommits=tonumber(self.metrics.dragCommits) or 0, bindings=#self.bindings,
    }
end

if S.Events ~= nil and type(S.Events.SubscribeInternal) == "function" then
    S.Events:SubscribeInternal((S.FeatureRuntime and S.FeatureRuntime.LifecycleTopic) or "v3.feature.lifecycle", P,
        function(_, featureId)
            if tostring(featureId or "") ~= FEATURE_ID then return end
            local ok, err = P:Reconcile("feature_lifecycle")
            if ok ~= true and S.DiagnosticsManager ~= nil and type(S.DiagnosticsManager.WarnRateLimited) == "function" then
                S.DiagnosticsManager:WarnRateLimited("healer_raid_overlay", "RAID_RECONCILE_FAILED", 5000,
                    "治疗团队能量条 overlay 启动失败", { error = tostring(err or "unknown") })
            end
        end)
    S.Events:SubscribeInternal("v3.healer.presentation", P,
        function(_, scope)
            if tostring(scope or "") ~= "raid" then return end
            local ok, err = P:Reconcile("raid_settings")
            if ok ~= true and S.DiagnosticsManager ~= nil and type(S.DiagnosticsManager.WarnRateLimited) == "function" then
                S.DiagnosticsManager:WarnRateLimited("healer_raid_overlay", "RAID_RECONCILE_FAILED", 5000,
                    "治疗团队能量条 overlay 重建失败", { error = tostring(err or "unknown") })
            end
        end)
end
P:Reconcile("bootstrap")
