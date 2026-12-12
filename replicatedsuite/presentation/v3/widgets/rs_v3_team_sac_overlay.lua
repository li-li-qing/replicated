-- Replicated Suite · 牺牲之舞团队覆盖层
-- 作者：Replicated
-- QQ群：1104129461
-- 只消费独立牺牲之舞 Feature，职责关闭不释放此视觉池。
-- 仅消费 combat_sac_highlight.sacActive 的表现；名单/职业/Aura 事实归 Domain，本文件负责短视觉投影节拍。
-- Tick/任务内不创建 Native，池仅在投影/生命周期边界分配。
if ReplicatedSuite == nil or ReplicatedSuite.BootError ~= nil then return end
local S = ReplicatedSuite
local Feature = S.Features and S.Features.combat_sac_highlight or nil
if type(Feature) ~= "table" or type(S.UI) ~= "table" or type(S.Scheduler) ~= "table" then return end

S.UIV3 = S.UIV3 or {}
S.UIV3.TeamSacOverlay = S.UIV3.TeamSacOverlay or {}
local P = S.UIV3.TeamSacOverlay

P.version = 1
P.owner = "v3:team_sac_overlay"
P.taskName = "v3_team_sac_overlay_visual"
P.pool = P.pool or {}
P.active = P.active or {}
P.running = P.running == true
P.lastVisible = tonumber(P.lastVisible) or 0
P.metrics = P.metrics or { allocations = 0, ticks = 0, projections = 0, hidden = 0 }

local function FeatureEnabled()
    return S.FeatureRuntime ~= nil and S.FeatureRuntime:IsEnabled(Feature.Id) == true
end

local function NewColorDrawable(parent, layer)
    if parent == nil or type(parent.CreateColorDrawable) ~= "function" then return nil end
    local ok, drawable = pcall(function() return parent:CreateColorDrawable(1, 1, 1, 1, layer or "artwork") end)
    return ok and drawable or nil
end

local function MakeMarker(index)
    local root, err = S.UI:CreateEmptyWidget(UIParent, "v3_team_sac_marker_" .. tostring(index), 0, 0, 154, 27, false, P.owner)
    if root == nil then return nil, err end
    root.rsUiOwner = P.owner
    local bg = NewColorDrawable(root, "artwork")
    local accent = NewColorDrawable(root, "overlay")
    local label = S.UI:CreateLabel(root, "v3_team_sac_label_" .. tostring(index), "SAC", 8, 0, 142, 27, 10, "strong", "LEFT", true)
    if S.Theme and S.Theme.SetWorldTextPalette then S.Theme:SetWorldTextPalette(label) end
    if bg == nil or accent == nil or label == nil then S.UI:SetVisible(root, false, P.owner); return nil, "team_sac_marker_child_create_failed" end
    S.UI:SetAnchor(bg, root, 0, 2, P.owner)
    S.UI:SetExtent(bg, 154, 23, P.owner)
    S.UI:SetColor(bg, 0.02, 0.025, 0.035, 0.80, P.owner)
    S.UI:SetVisible(bg, true, P.owner)
    S.UI:SetAnchor(accent, root, 0, 2, P.owner)
    S.UI:SetExtent(accent, 4, 23, P.owner)
    S.UI:SetColor(accent, 1, 0.78, 0.12, 0.96, P.owner)
    S.UI:SetVisible(accent, true, P.owner)
    S.UI:SetVisible(root, false, P.owner)
    return { window = root, label = label, bg = bg, accent = accent }
end

local MAX_MEMBERS, PROJECTIONS_PER_TICK = 100, 16
local projectionOptions = { worldZOffset = 1 }
P.tokens, P.lastPoints = P.tokens or {}, P.lastPoints or {}
P.cursor = P.cursor or 1
if not P.byToken then
    P.free, P.byToken, P.active, P.tokens, P.lastPoints = {}, {}, {}, {}, {}
    for _, marker in ipairs(P.pool) do
        S.UI:SetVisible(marker.window, false, P.owner)
        marker.drawn = false
        P.free[#P.free + 1] = marker
    end
    P.lastVisible = 0
end

function P:EnsurePool(count)
    count = math.max(0, math.min(MAX_MEMBERS, math.floor(tonumber(count) or 0)))
    local first = #self.pool + 1
    for index = first, count do
        local marker, err = MakeMarker(index)
        if not marker then return false, err end
        self.pool[index] = marker
        self.free[#self.free + 1] = marker
        self.metrics.allocations = index
    end
    return true
end

local function SetShown(self, marker, shown)
    if (marker.drawn == true) == shown then return end
    S.UI:SetVisible(marker.window, shown, self.owner)
    marker.drawn = shown
    self.lastVisible = self.lastVisible + (shown and 1 or -1)
end

local function ReleaseMarker(self, token)
    local marker = self.byToken[token]
    if not marker then return end
    SetShown(self, marker, false)
    local index, last = marker.index, #self.active
    if index < last then
        local other = self.active[last]
        self.active[index], self.tokens[index], self.byToken[other.unitToken].index = other, other.unitToken, index
    end
    self.active[last], self.tokens[last], self.byToken[token], self.lastPoints[token] = nil, nil, nil, nil
    self.free[#self.free + 1] = marker
end

function P:HideAll()
    for _, marker in pairs(self.byToken) do SetShown(self, marker, false) end
end

function P:Stop(reason)
    if self.running then S.Scheduler:RemoveTask(self.taskName) end
    self.running, self.interval, self.cursor = false, nil, 1
    while #self.tokens > 0 do ReleaseMarker(self, self.tokens[#self.tokens]) end
    return true
end

function P:DrawTokens(tokens)
    local service = S.Services and S.Services.ScreenProjectionV3
    if not service or type(service.ProjectUnitBatch) ~= "function" then
        self.lastError = "screen_projection_unavailable"
        self:HideAll()
        return false
    end
    -- 原生屏幕坐标避免相机与单位使用不同世界空间；无效深度继续由共享服务拒绝。
    local revision = self.bindingRevision
    local points, status = service:ProjectUnitBatch(tokens, projectionOptions)
    if revision ~= self.bindingRevision or not self.running then return true end
    self.metrics.ticks = self.metrics.ticks + 1
    self.metrics.projections = self.metrics.projections + #tokens
    self.lastError, self.lastBatchStatus, self.lastProjectionAt = nil, status, S.NowMs and S.NowMs()
    for _, token in ipairs(tokens) do
        local marker = self.byToken[token]
        local point = points and points[token]
        self.lastPoints[token] = point
        if point and point.visible and tonumber(point.x) and tonumber(point.y) then
            S.UI:SetAnchor(marker.window, "UIParent", math.floor(point.x - 77), math.floor(point.y - 62), self.owner)
            SetShown(self, marker, true)
        else
            SetShown(self, marker, false)
            self.metrics.hidden = self.metrics.hidden + 1
        end
    end
    return true
end

function P:VisualTick()
    local count = #self.tokens
    if not self.running or count == 0 then return true end
    if count <= PROJECTIONS_PER_TICK then return self:DrawTokens(self.tokens) end
    local batch = {}
    local target = Feature:GetSacPriorityTarget()
    if self.byToken.player then batch[1] = "player" end
    if target ~= "player" and self.byToken[target] then batch[#batch + 1] = target end
    while #batch < PROJECTIONS_PER_TICK do
        if self.cursor > count then self.cursor = 1 end
        local token = self.tokens[self.cursor]
        self.cursor = self.cursor + 1
        if token ~= "player" and token ~= target then batch[#batch + 1] = token end
    end
    return self:DrawTokens(batch)
end

function P:ApplyChanges(changes, interval)
    if next(changes) then self.bindingRevision = (self.bindingRevision or 0) + 1 end
    local added = {}
    for token, name in pairs(changes) do
        local marker = self.byToken[token]
        if marker and marker.name ~= name then ReleaseMarker(self, token) end
    end
    for token, name in pairs(changes) do
        if name and not self.byToken[token] then
            local ok, err = self:EnsurePool(#self.active + 1)
            if not ok then self.lastError = err; self:Stop("pool_failed"); return false, err end
            local marker = table.remove(self.free)
            if marker then
                local index = #self.active + 1
                marker.index, marker.name = index, name
                self.byToken[token], self.tokens[index] = marker, token
                self.active[index] = { unitToken = token, name = name }
                S.UI:SetText(marker.label, "牺牲之舞 · " .. name, self.owner)
                added[#added + 1] = token
            end
        end
    end
    if #self.active == 0 then return self:Stop("empty") end
    -- 将额外轮次摊在用户的绘制间隔内。帧率不足时优先保障自己/目标，每次仍最多投影16人。
    if #self.active > PROJECTIONS_PER_TICK then
        local rounds = math.ceil((#self.active - 2) / (PROJECTIONS_PER_TICK - 2))
        interval = math.max(1, math.floor(interval / rounds))
    end
    if not self.running or not S.Scheduler.tasks[self.taskName] then
        local add = S.Scheduler.AddHighFrequencyTask or S.Scheduler.AddTask
        if not add(S.Scheduler, self.taskName, interval, function() return P:VisualTick() end, false, self, "P4", 1) then
            self.lastError = "team sac overlay task failed"
            self:Stop("task_failed")
            return false, self.lastError
        end
        if S.Scheduler.SetTaskModule then S.Scheduler:SetTaskModule(self.taskName, Feature.Id, true) end
        self.running = true
    elseif self.interval ~= interval and S.Scheduler.SetTaskInterval then
        S.Scheduler:SetTaskInterval(self.taskName, interval, true)
    end
    self.interval = interval
    if #added > PROJECTIONS_PER_TICK then return self:VisualTick() end
    if #added > 0 then return self:DrawTokens(added) end
    return true
end

function P:Reconcile(reason, changes)
    if not FeatureEnabled() then return self:Stop(reason) end
    if changes then
        local enabled, interval = Feature:GetSacOverlaySettings()
        if not enabled then return self:Stop(reason) end
        return self:ApplyChanges(changes, interval)
    end
    local projection = Feature:GetProjection()
    if not projection.sacEnabled then return self:Stop(reason) end
    local wanted = {}
    for _, row in ipairs(projection.sacActive) do wanted[row.unitToken] = row.name end
    for token in pairs(self.byToken) do if not wanted[token] then wanted[token] = false end end
    return self:ApplyChanges(wanted, projection.sacRefreshMs or 50)
end

function P:Describe()
    return {
        version = self.version,
        running = self.running == true,
        active = #self.active,
        allocated = #self.pool,
        ticks = tonumber(self.metrics.ticks) or 0,
        projections = tonumber(self.metrics.projections) or 0,
        visible=self.lastVisible,lastError=self.lastError,hidden=tonumber(self.metrics.hidden) or 0,
        lastBatchStatus=self.lastBatchStatus,lastProjectionAt=self.lastProjectionAt, -- 读者可识别报告中的坐标是何时采集，避免把技能结束后的历史点误判为当前活跃。
        lastPoints=S.Utils and S.Utils.DeepCopy and S.Utils.DeepCopy(self.lastPoints or {}) or self.lastPoints, -- 导出包含每个活跃成员为何隐藏；缓存归渲染器，不能由诊断修改。
    }
end

if S.Events ~= nil and type(S.Events.SubscribeInternal) == "function" then
    S.Events:SubscribeInternal(Feature.UpdateTopic, P, function(_, _, reason, changes) P:Reconcile(reason, changes) end)
    S.Events:SubscribeInternal((S.FeatureRuntime and S.FeatureRuntime.LifecycleTopic) or "v3.feature.lifecycle", P,
        function(_, featureId) if tostring(featureId or "") == Feature.Id then P:Reconcile("sac_lifecycle") end end)
end
P:Reconcile("bootstrap")
P.TeamSacPresentationContractVersion = 1
