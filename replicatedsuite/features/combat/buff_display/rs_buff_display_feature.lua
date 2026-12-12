-- Replicated Suite · 状态显示功能入口
-- 作者：Replicated
-- QQ群：1104129461
-- Aura 事实归 AuraObservationV3；本文件管理 player/target 策略和 aura、position、distance、metadata、equipment、cast 六通道。
-- RU 已验证 UnitGearScore 可按 player/target token 读取；GetEquippedItemTooltipInfo 会忽略目标标志，装备图标只读 player。
-- 关闭组件释放通道并清缓存；窗口隐藏不等于禁用组件。管理会话留存和导入导出分别由配套文件处理。
if ReplicatedSuite == nil or ReplicatedSuite.BootError ~= nil then return end
local S = ReplicatedSuite
local Runtime = S.FeatureRuntime
S.Features = S.Features or {}
S.Features.BuffDisplay = S.Features.BuffDisplay or {}
local F = S.Features.BuffDisplay
if type(Runtime) ~= "table" then return end

F.Id = "combat_buff_display"
F.EquipmentReadContractVersion = 2 -- 玩家装备图标通过共享 GearV3 权威读取。
F.GearScoreApiContractVersion = 1 -- UnitGearScore(unit, comma=false) 与目标读取不依赖 kind 分类。
F.enabled = F.enabled == true
F.consumers, F.consumerCount = {}, 0
F.auraHeld = false
F.castingHeld = false
F.cooldownHeld = false
F.cooldownRevision = tonumber(F.cooldownRevision) or 0
F.cooldownHudEvidence = {ticks=0,nonemptyTicks=0,lastActive={}}
F.taskName = "v3_buff_display_refresh"          -- 保留契约的光环通道任务。
F.eventTaskName = "v3_buff_display_event_refresh"
F.eventSubscribed = false
F.eventEdges = tonumber(F.eventEdges) or 0
F.revision = tonumber(F.revision) or 0
F.settingsRevision = tonumber(F.settingsRevision) or 0
F.projections = F.projections or { player = {}, target = {} }
F.coverage = F.coverage or { player = {}, target = {} }
F.laneData = F.laneData or { player = {}, target = {} }
F.trackedIndex = F.trackedIndex or { player={buff={},debuff={},auto={}}, target={buff={},debuff={},auto={}}, buff={},debuff={},auto={} }
-- 清理旧 tracked-only 快照引用；唯一会话快照由 Management 文件建立。
F.frozenRows = nil
F.lanes = F.lanes or {
    -- Aura 通道必须用 P1；P3 在团战曾持续被延后，造成数秒 Buff 延迟。任务名与 FoundationGate/GetHealth 共用，不能随意改。
    aura      = { active = false, revision = 0, task = "v3_buff_display_refresh",     priority = "P1", cost = 2 },
    position  = { active = false, revision = 0, task = "v3_buff_display_lane_position",  priority = "P1", cost = 1 },
    distance  = { active = false, revision = 0, task = "v3_buff_display_lane_distance",  priority = "P2", cost = 1 },
    metadata  = { active = false, revision = 0, task = "v3_buff_display_lane_metadata",  priority = "P3", cost = 1 },
    equipment = { active = false, revision = 0, task = "v3_buff_display_lane_equipment", priority = "P1", cost = 2 },
    cast      = { active = false, revision = 0, task = "v3_buff_display_lane_cast",      priority = "P2", cost = 1 },
}
-- 文件级重载不能让光环通道指向陈旧任务名；契约名称是唯一来源。
F.lanes.aura.task = F.taskName
-- 运动与换武器是当前两单位的时效性事实，不是全场后台扫描。
-- 只提升这两条有界 lane；职业/装分慢项仍限频，避免把整个模块无差别提升到 P1。
F.lanes.position.priority, F.lanes.equipment.priority = "P1", "P1"
F.PvpPatch = "pvp-hud-1"
F.pendingEdges = {}
F.eventEpoch = (tonumber(F.eventEpoch) or 0) + 1
F.pvpMetrics = { queued=0, merged=0, drained=0, maxQueueAgeMs=0, positionTicks=0,
    equipmentTicks=0, targetInvalidations=0, lastEquipmentAt=0, lastAuraAt=0 }

-- 装备通道诊断有界，遵循 RU 验收流程 BuffGear；禁止持久化和逐帧打印，仅从 GetHealth() 暴露。
F.EquipmentDiagnostics = F.EquipmentDiagnostics or {
    laneTicks = 0, reads = 0, readErrors = 0, emptySlots = 0, validIcons = 0,
    nameOnlyTooltips = 0, unresolvedSlots = 0,
    lastError = nil, lastReadSource = nil, iconField = nil, lastIcon = nil,
    sampleItemKeys = nil, lastTickAt = 0,
    -- 记录 equipment lane 最近一次装分原值、解析值和错误，仅作有界会话诊断。
    -- UnitGearScore 的 comma 参数可能返回千分位文本；装分仍按 1 秒限频，换武器快项用 P1。
    gearScoreReads = 0, gearScoreErrors = 0, gearScoreUnavailable = 0, gearScoreFormatted = 0,
    gearScoreLastScope = nil, gearScoreLastRawType = nil, gearScoreLastRaw = nil,
    gearScoreLastValue = nil, gearScoreLastError = nil, gearScoreLastAt = 0,
}

local function Aura() return S.Services and S.Services.AuraObservationV3 or nil end
local function CanReadAura(aura)
    return type(aura) == "table" and (type(aura.GetUnitStatusMap) == "function"
        or (type(aura.GetSnapshot) == "function" and type(aura.GetStatusMap) == "function"))
end
local function Casting() return S.Services and S.Services.CastingObservationV3 or nil end
local function Cooldowns() return S.Services and S.Services.CooldownObservationV3 or nil end
local function Settings() return F.State and F.State.settings or {} end
local function ManagementRetaining()
    return (F.managementFreeze and F.managementFreeze.active==true)
        or (F.managementListFreeze and F.managementListFreeze.active==true)
end
local function Classification() return S.Services and S.Services.StatusClassificationV3 or nil end
local function Projection() return S.Services and S.Services.ScreenProjectionV3 or nil end
local function Api() return S.Api or nil end
local function Publish(event, ...)
    if S.Events ~= nil and type(S.Events.Publish) == "function" then S.Events:Publish(event, ...) end
end

-- 故意从 _G 动态解析客户端全局：RU API 名称未必在加载时可用，文件级捕获 nil 的 X2*/常量会永久关闭调用路径。能力宿主逐次由 S.Api:ResolveCapabilityHost() 解析。
local function Global(name)
    local value = rawget(_G, name)
    if value == nil then return nil end
    return value
end
-- 独立设置快照缓存：Presentation 每轮刷新多次调用 GetSettingsProjection()，必须按 Store revision 复用，避免每次深拷贝完整设置。
local function CopySettings()
    if S.Utils ~= nil and type(S.Utils.DeepCopy) == "function" then return S.Utils.DeepCopy(F.State.settings) end
    local out = {}
    for key, value in pairs(F.State.settings) do out[key] = value end
    return out
end
local settingsCache, settingsCacheRevision = nil, -1
local scopeSettingsCache, scopeSettingsCacheRevision = {}, -1
local cooldownSelectionIndex, cooldownSelectionRevision = {skill={},mate={}}, -1
local function SettingsRevision() return tonumber(F.settingsRevision) or 0 end
function F:InvalidateSettingsCache()
    self.settingsRevision = SettingsRevision() + 1
    settingsCache, settingsCacheRevision = nil, -1
    scopeSettingsCache, scopeSettingsCacheRevision = {}, -1
    cooldownSelectionRevision = -1
    return true
end

-- 与 Buff 通道一样，用户保存的选择决定 HUD；自动发现只提供可选技能，不能自动恢复已取消的追踪。
function F:IsTrackedCooldownId(id, kind)
    if kind ~= "skill" and kind ~= "mate" then return false end
    local revision = SettingsRevision()
    if cooldownSelectionRevision ~= revision then
        local tracked = type(Settings().trackedCooldowns) == "table" and Settings().trackedCooldowns or {}
        cooldownSelectionIndex = {skill={},mate={}}
        for _, key in ipairs({"skill","mate"}) do
            for _, value in ipairs(tracked[key] or {}) do cooldownSelectionIndex[key][value] = true end
        end
        cooldownSelectionRevision = revision
    end
    return cooldownSelectionIndex[kind][tonumber(id)] == true
end

local HUD_SCOPES = { "player", "target" } -- 帧位置路径复用，不逐帧创建单位列表
local COMPONENT_KEYS = { "buffs", "debuffs", "distance", "class", "gearScore", "mainHand", "offHand", "ranged", "wings", "castBar", "cooldowns" }

local function SplitLines(text)
    local lines = {}
    text = tostring(text or "")
    local start = 1
    while true do
        local _, stop = string.find(text, "\r?\n", start)
        if stop == nil then
            lines[#lines + 1] = string.sub(text, start)
            break
        end
        lines[#lines + 1] = string.sub(text, start, stop - 1)
        start = stop + 1
    end
    return lines
end

-- 无 scope 时判断任一 HUD 是否需要共享 lane；带 scope 时只判断该单位的独立 profile，避免目标组件被 player 配置误关。
local function RawScopeLayout(scope)
    if type(F.GetScopeLayoutSettings) == "function" then
        local profile = F:GetScopeLayoutSettings(scope)
        if type(profile) == "table" then return profile end
    end
    local settings = Settings()
    return { plateScale=settings.plateScale, plate=settings.plate, info=settings.info, components=settings.components }
end

local function EnsureScopeSettingsCache()
    local revision = SettingsRevision()
    if scopeSettingsCacheRevision == revision then return end
    local settings = Settings()
    scopeSettingsCache = {}
    for _, name in ipairs({ "player", "target" }) do
        local profile = RawScopeLayout(name)
        scopeSettingsCache[name] = {
            headEnabled = settings.headEnabled ~= false, headShowAll = settings.headShowAll == true,
            headPlayer = settings.headPlayer ~= false, headTarget = settings.headTarget ~= false,
            headShowStacks = settings.headShowStacks ~= false, headShowTime = settings.headShowTime ~= false,
            -- 装备槽视觉顺序是 Store 的布局代际，不属于 target/player 独立几何；
            -- 必须随轻量 scope projection 进入 Renderer，否则 v4 新排列在 50ms HUD 路径会退回 v3。
            layoutPresetVersion = tonumber(profile.layoutPresetVersion) or tonumber(settings.layoutPresetVersion) or 3,
            plateScale = profile.plateScale,
            plate = S.Utils.DeepCopy(profile.plate or {}),
            info = S.Utils.DeepCopy(profile.info or {}),
            components = S.Utils.DeepCopy(profile.components or {}),
            placement = S.Utils.DeepCopy(profile.placement),
        }
        -- 目标别名几何在独立 alias Store；settingsRevision 变化时才复制小快照，投影/渲染热路径不读 Store。
        if name == "target" and type(F.GetTargetAliasHudConfigProjection) == "function" then
            scopeSettingsCache[name].targetAlias = F:GetTargetAliasHudConfigProjection()
        end
    end
    scopeSettingsCacheRevision = revision
end

local function ScopeLayout(scope)
    -- ComponentEnabled 可每 50ms 调用；按 settingsRevision 缓存 scope 配置，避免每次 Normalize/DeepCopy。对外仍返回副本。
    scope = tostring(scope or "player") == "target" and "target" or "player"
    EnsureScopeSettingsCache()
    return scopeSettingsCache[scope] or RawScopeLayout(scope)
end

local function ComponentEnabled(key, scope)
    if scope ~= nil then
        local layout = ScopeLayout(scope)
        local component = type(layout.components) == "table" and layout.components[key] or nil
        -- 职业元数据同时服务名称和图标；任一可见都需要采集，关图标不能关名字，反之亦然。
        if key=="class" then
            local info=type(layout.info)=="table" and layout.info or {}
            return info.enabled~=false and (info.showClass~=false or (component~=nil and component.enabled~=false))
        end
        if component == nil or component.enabled == false then return false end
        -- distance/gearScore 只画在 info 行，info 关闭也须停止对应采集。
        -- 不影响 Buff/Debuff/装备/施法条；info 重开后由 Reconcile 恢复 lane。
        if key == "distance" or key == "gearScore" then
            local info = type(layout.info) == "table" and layout.info or {}
            if info.enabled == false then return false end
            if key == "gearScore" then return info.showGear ~= false end
            return info.showDistance ~= false
        end
        return true
    end
    return ComponentEnabled(key, "player") or ComponentEnabled(key, "target")
end

local function AnyHeadComponent(scope)
    for _, key in ipairs(COMPONENT_KEYS) do if ComponentEnabled(key, scope) then return true end end
    -- 自定义名字是目标 HUD 的独立语义槽；当其它目标组件全部关闭时，有已保存别名仍需位置 lane。
    if scope == "target" and type(F.IsTargetAliasHeadEnabled) == "function" and F:IsTargetAliasHeadEnabled() then return true end
    return false
end

local function HeadScopeActive()
    local settings = Settings()
    -- headEnabled 是 VisualTick/Start/Reconcile 的头顶总开关；所有通道门槛必须一致，关闭时同时停止位置、距离、元数据、装备和施法通道，避免隐藏渲染器仍轮询。
    return settings.headEnabled ~= false
        and ((settings.headPlayer ~= false and AnyHeadComponent("player"))
            or (settings.headTarget ~= false and AnyHeadComponent("target")))
end

local function LaneInterval(laneKey)
    local settings = Settings()
    -- 留存短状态时复用 aura lane 的50ms兜底；停止留存恢复用户间隔，不写配置。
    if laneKey == "aura" then return ManagementRetaining() and 50 or settings.refreshMs or 120 end
    -- 位置 lane 仅两次原生屏幕点读取，由既有单 OnUpdate 调度器每渲染帧最多执行一次。
    -- 1ms 是请求每帧，不是保证 1000Hz；这里严禁 Buff/装备/职业读取与布局重建。
    if laneKey == "position" then return 1 end
    if laneKey == "distance" or laneKey == "cast" then return settings.headRefreshMs or 50 end
    if laneKey == "metadata" then return 1000 end
    -- 事件合并上限50ms；丢事件时200ms兜底，仅自己最多四个已启用装备槽。
    -- EquipmentTick 的装分读仍单独限为1秒，不能让兜底提频放大所有 Native 调用。
    if laneKey == "equipment" then return 200 end
    return 400
end

-- 小于后台下限 50ms 的任务进入最小可达 1ms 的高频通道，不能向上钳制。Reconcile 必须幂等：未变化的活动通道保留原 Scheduler 任务，避免反复移除/添加与 runImmediately 峰值。
local function SetLaneActive(laneKey, needed, callback, runImmediately)
    local lane = F.lanes[laneKey]
    if lane == nil then return false end
    if needed ~= true then
        if lane.active == true then
            if S.Scheduler ~= nil and type(S.Scheduler.RemoveTask) == "function" then S.Scheduler:RemoveTask(lane.task) end
            lane.active = false
            lane.interval = nil
        end
        return true
    end
    if S.Scheduler == nil then return false end
    local interval = math.max(1, math.floor(tonumber(LaneInterval(laneKey)) or 400))
    local taskExists = S.Scheduler.tasks ~= nil and S.Scheduler.tasks[lane.task] ~= nil
    if lane.active == true and lane.interval == interval and taskExists then return true end
    S.Scheduler:RemoveTask(lane.task)
    local ok
    if interval < 50 then
        if type(S.Scheduler.AddHighFrequencyTask) ~= "function" then lane.active = false; lane.interval = nil; return false end
        ok = S.Scheduler:AddHighFrequencyTask(lane.task, interval, callback, runImmediately, F, lane.priority, lane.cost)
    else
        if type(S.Scheduler.AddTask) ~= "function" then lane.active = false; lane.interval = nil; return false end
        ok = S.Scheduler:AddTask(lane.task, interval, callback, runImmediately, F, lane.priority, lane.cost)
    end
    if ok == true and type(S.Scheduler.SetTaskModule) == "function" then S.Scheduler:SetTaskModule(lane.task, F.Id) end
    lane.active = ok == true
    lane.interval = ok == true and interval or nil
    return ok
end

local function BumpLane(laneKey)
    local lane = F.lanes[laneKey]
    if lane ~= nil then lane.revision = (tonumber(lane.revision) or 0) + 1 end
end

local function UpdateAuraLanes(self, scope, settings, index)
    local lane = self.laneData[scope] or {}
    local buffs, debuffs = {}, {}
    local scoped = index[scope]
    for _, row in ipairs(self.projections[scope] or {}) do
        local category, displayRow = row.category, row
        if category == "unknown" and F.HasTrackedStatus(scoped, row.id) then
            category = F.ResolveTrackedStatusCategory(index, row.id)
            if category ~= "unknown" then
                displayRow = {}
                for key, value in pairs(row) do displayRow[key] = value end
                displayRow.category, displayRow.effectType = category, category
                displayRow.effectTypeText = category == "debuff" and "Debuff" or "Buff"
            end
        end
        if category == "buff" and settings.showBuffs ~= false then buffs[#buffs + 1] = displayRow
        elseif category == "debuff" and settings.showDebuffs ~= false then debuffs[#debuffs + 1] = displayRow end
    end
    lane.buffRows, lane.debuffRows = buffs, debuffs
    self.laneData[scope] = lane
end

-- 各通道 Tick 处理。

function F:RefreshScope(scope, forceRefresh)
    scope = tostring(scope or "")
    if scope ~= "player" and scope ~= "target" then return false, "invalid buff display scope" end
    -- 先撤销旧目标类型，再读取当前实时事实。读取失败/目标消失
    -- 不等于继续沿用上一目标；管理留存仍独立，不因 HUD 失败而删除历史。
    if scope == "target" then
        self.laneData.target = self.laneData.target or {}
        self.laneData.target.targetLoadout = {}
    end
    local aura = Aura()
    if not CanReadAura(aura) then
        self.projections[scope], self.coverage[scope] = {}, { available = false, complete = false, reliable = false, total = 0, error = "AuraObservationV3 unavailable" }
        -- 不可读不是当前Buff仍生效；只清live HUD，不删除独立的管理留存。
        local live=self.laneData[scope] or {};live.buffRows,live.debuffRows={},{};self.laneData[scope]=live
        return false, "AuraObservationV3 unavailable"
    end
    local settings = Settings()
    -- 快照 TTL 为通道间隔的一半。TTL 等于完整间隔会令缓存再旧一个间隔，使最坏 Buff 延迟加倍；TTL < interval 保证每次通道 Tick 重采事实，Tick 间其他消费者仍可合并扫描。
    local retaining=ManagementRetaining()
    local snapshotTtlMs = math.max(1, math.floor((tonumber(LaneInterval("aura")) or 120) / 2))
    local requestOptions = {
        buff = true, debuff = true, hidden = true, limit = retaining and 128 or 64, ttlMs = snapshotTtlMs, forceRefresh=forceRefresh==true or (scope=="target" and self.targetInvalidated==true),
    }
    -- 只需要状态与覆盖标量时，合并读取省去完整原生行快照的中间副本。
    -- 旧服务仍走原接口；合并读取失败保持失败事实，不能再扫一次旧路径而改变本次时效。
    local combined = type(aura.GetUnitStatusMap) == "function"
    local snapshot, snapshotErr, statusMap, meta
    local targetRevision = scope == "target" and self.pvpMetrics.targetInvalidations or nil
    if combined then
        statusMap, meta, snapshot, snapshotErr = aura:GetUnitStatusMap(scope, requestOptions)
        -- 归一化可能触发 Metadata 读取；期间目标事件已推进身份时，拒绝把旧目标写回刚清空的 HUD。
        if scope == "target" and self.pvpMetrics.targetInvalidations ~= targetRevision then
            self.targetInvalidated = true
            snapshot, snapshotErr = nil, "target changed during aura read"
        end
    else snapshot, snapshotErr = aura:GetSnapshot(scope, requestOptions) end
    if type(snapshot) ~= "table" then
        self.projections[scope], self.coverage[scope] = {}, { available = false, complete = false, reliable = false, total = 0, error = snapshotErr }
        -- 清除Presentation所用的live行，避免服务暂不可用时仍展示上次Buff图标。
        local live=self.laneData[scope] or {};live.buffRows,live.debuffRows={},{};self.laneData[scope]=live
        -- 不可读不是已消失；留存仍保留旧行，只更新覆盖状态。
        if type(self.ObserveManagementRows)=="function" then self:ObserveManagementRows(scope,nil,self.coverage[scope],nil) end
        return false, snapshotErr or "aura snapshot unavailable"
    end
    if scope == "target" then self.targetInvalidated = false end
    self.pvpMetrics.lastAuraAt = S.NowMs and S.NowMs() or 0
    if not combined then statusMap, meta = aura:GetStatusMap(snapshot, { buff = true, debuff = true, hidden = true }) end
    -- 类型识别与 Buff 可视白名单/冻结列表分离，不需要用户额外追踪这些被动效果。
    if scope == "target" and type(self.ProjectTargetLoadout) == "function" then
        self.laneData.target.targetLoadout = self.ProjectTargetLoadout(statusMap)
    end
    -- 管理事实不受分页/HUD 显隐截断：普通模式三类各 64，留存模式各 128，总投影上限 192/384。组件几何再决定显示数量。
    local limit = retaining and 384 or 192
    self.trackedIndex = self:BuildTrackedIndex(settings)
    local rows, coverage = self.ProjectStatusMap(statusMap, {
        available = meta and meta.available, complete = meta and meta.complete, reliable = meta and meta.reliable,
        revision = snapshot.revision,
    }, {showBuffs=true,showDebuffs=true,classification=settings.classification,tracked=settings.tracked}, scope, limit, self.trackedIndex)
    -- 这里只构建实时 Aura/HUD；管理冻结由独立 Session Snapshot 拥有，
    -- 不得再把过期冻结行写入 laneData，否则头顶状态永远不消失。unknown 也不能误入 Buff lane。
    coverage.scannedAt, coverage.buffCount = tonumber(snapshot.at) or 0, snapshot.buff and tonumber(snapshot.buff.count) or 0
    coverage.debuffCount, coverage.hiddenCount = snapshot.debuff and tonumber(snapshot.debuff.count) or 0, snapshot.hidden and tonumber(snapshot.hidden.count) or 0
    self.projections[scope], self.coverage[scope] = rows, coverage
    -- 实时已读事实 -> Feature会话留存。副本去重，永不回写HUD，取消追踪不删除记录。
    if retaining and type(self.ObserveManagementRows)=="function" then self:ObserveManagementRows(scope,rows,coverage,snapshot.at) end
    UpdateAuraLanes(self, scope, settings, self.trackedIndex)
    return true
end

-- 追踪索引只在 settings revision 改变时重建；Aura 的 50ms 热路径不能遍历整库。
function F:BuildTrackedIndex(settings)
    settings=type(settings)=="table" and settings or Settings()
    local revision=SettingsRevision()
    if settings==Settings() and self.trackedIndexRevision==revision then return self.trackedIndex end
    -- schema8 以嵌套 scope 索引作为 HUD 权威；顶层并集仅为管理/旧纯投影提供独立兼容数据，禁止控制 scope 放置。
    local index={player={buff={},debuff={},auto={}},target={buff={},debuff={},auto={}},buff={},debuff={},auto={}}
    local tracked=type(settings.tracked)=="table" and settings.tracked or {}
    local hasNested=type(tracked.player)=="table" or type(tracked.target)=="table"
    for _,scope in ipairs({"player","target"}) do
        local scoped=hasNested and (type(tracked[scope])=="table" and tracked[scope] or {}) or tracked
        for _,category in ipairs({"buff","debuff","auto"}) do
            for _,id in ipairs(type(scoped[category])=="table" and scoped[category] or {}) do
                id=math.floor(tonumber(id) or 0)
                if id>0 then index[scope][category][id]=true;index[category][id]=true end
            end
        end
    end
    if settings==Settings() then self.trackedIndex,self.trackedIndexRevision=index,revision end
    return index
end

-- 追踪是用户设置修改，不是Native Aura修改；立即重标已有有界投影行，让表格追踪列与头顶白名单同次点击响应，禁止额外Aura扫描。
function F:SyncTrackedProjectionFlags()
    local settings = Settings()
    local index = self:BuildTrackedIndex(settings)
    for _, scope in ipairs({ "player", "target" }) do
        for _, row in ipairs(self.projections[scope] or {}) do
            local tracked = F.HasTrackedStatus(index[scope], row.id)
            row.tracked = tracked == true
            row.trackedText = tracked == true and "已追踪" or ""
        end
        UpdateAuraLanes(self, scope, settings, index)
    end
    self.revision = (tonumber(self.revision) or 0) + 1
    Publish("v3.buff_display.updated", "tracked_projection")
    Publish("v3.buff_display.plates.updated", "tracked_projection")
    return true
end

-- 留存的唯一实现位于 rs_buff_display_management.lua；仅管理列表读取历史，HUD不读。
-- 不保留旧 ApplyFreezeRows 旁路；TOC 在完整加载 Feature 后注册管理命令。

local auraHudState, auraHudSettingsRevision = {}, nil
local EMPTY_AURA_ROWS = {}

local function NextVisibleAura(rows, index, showAll)
    local row = rows[index]
    while row and not F.StatusHudRowVisible(row.tracked, row.detectionSource, showAll) do
        index = index + 1
        row = rows[index]
    end
    return row, index + 1
end

local AURA_UNCHANGED, AURA_LABELS, AURA_CONTENT = 0, 1, 2
local function AuraRowChange(previous, current, component, settings)
    if previous == current or (component and component.enabled == false) then return AURA_UNCHANGED end
    previous, current = previous or EMPTY_AURA_ROWS, current or EMPTY_AURA_ROWS
    if #previous == 0 and #current == 0 then return AURA_UNCHANGED end
    local change = AURA_UNCHANGED
    local oldIndex, newIndex = 1, 1
    local showAll = settings.headShowAll == true
    local showStacks, showTime = settings.headShowStacks ~= false, settings.headShowTime ~= false
    for i = 1, F.StatusHudIconLimit(component) do
        local before, after
        before, oldIndex = NextVisibleAura(previous, oldIndex, showAll)
        after, newIndex = NextVisibleAura(current, newIndex, showAll)
        if before == nil or after == nil then return before == after and change or AURA_CONTENT end
        if before.id ~= after.id or before.iconPath ~= after.iconPath or before.detectionSource ~= after.detectionSource then
            return AURA_CONTENT
        end
        -- 先发现文字变化后仍须检查后续槽位；同一采样里可能还有短状态插入或顺序变化。
        if (showStacks and before.stack ~= after.stack) or (showTime and before.timeText ~= after.timeText) then
            change = AURA_LABELS
        end
    end
    return change
end

local function SameAuraLoadoutItem(previous, current)
    if previous == current then return true end
    return previous ~= nil and current ~= nil and previous.icon == current.icon
        and previous.gradeIconPath == current.gradeIconPath and previous.source == current.source
        and previous.name == current.name and previous.buffId == current.buffId
end

local function AuraHudChanged(scope, lane)
    local previous = auraHudState[scope]
    if previous == nil then previous = {}; auraHudState[scope] = previous end
    local oldLoadout, loadout = previous.loadout, lane.targetLoadout
    local settings = ScopeLayout(scope)
    local components = settings.components
    local changed = AuraRowChange(previous.buffs, lane.buffRows, components.buffs, settings)
    if changed ~= AURA_CONTENT then
        changed = math.max(changed, AuraRowChange(previous.debuffs, lane.debuffRows, components.debuffs, settings))
    end
    if (oldLoadout == nil) ~= (loadout == nil) or (loadout and oldLoadout and
        (not SameAuraLoadoutItem(oldLoadout.weapon, loadout.weapon) or not SameAuraLoadoutItem(oldLoadout.armor, loadout.armor))) then
        changed = AURA_CONTENT
    end
    -- RefreshScope 也供设置入口使用。单独保留上次通知的行，下次采样仍能发现这些变化。
    previous.buffs, previous.debuffs, previous.loadout = lane.buffRows, lane.debuffRows, loadout
    return changed
end

local function RefreshIsCurrent(epoch, generation)
    return F.eventEpoch == epoch and S.Generation == generation
        and F.enabled == true and (tonumber(F.consumerCount) or 0) > 0
end

function F:Refresh(reason, forceRefresh, targetOnly)
    if self.auraHeld ~= true then return false, "buff display aura lease not held" end
    local epoch, generation = self.eventEpoch, S.Generation
    if targetOnly ~= true then self:RefreshScope("player",forceRefresh) end
    self:RefreshScope("target",forceRefresh)
    BumpLane("aura")
    self.revision = self.revision + 1
    -- 管理监听者可同步更新任一侧或重开租约；通知返回后才比较当前 HUD。
    -- 嵌套刷新若已通知相同内容，比较会命中它提交的快照。
    reason = tostring(reason or "refresh")
    Publish("v3.buff_display.updated", reason)
    if self.auraHeld ~= true or not RefreshIsCurrent(epoch, generation) then return true end
    local revision = SettingsRevision()
    local playerChanged = AuraHudChanged("player", self.laneData.player)
    local targetChanged = AuraHudChanged("target", self.laneData.target)
    local settingsChanged = auraHudSettingsRevision ~= revision
    auraHudSettingsRevision = revision
    local change = math.max(playerChanged, targetChanged)
    if change ~= AURA_UNCHANGED or settingsChanged then
        local auraScope
        if not settingsChanged and (playerChanged == AURA_UNCHANGED or targetChanged == AURA_UNCHANGED) then
            auraScope = playerChanged ~= AURA_UNCHANGED and "player" or "target"
        end
        Publish("v3.buff_display.plates.updated", reason, auraScope, not settingsChanged and change == AURA_LABELS)
    end
    return true
end

local function ScopeHeadEnabled(scope)
    local settings = Settings()
    if scope == "player" then return settings.headPlayer ~= false end
    if scope == "target" then return settings.headTarget ~= false end
    return false
end

local function TargetRefreshIsCurrent(epoch, generation, revision)
    return F.pvpMetrics.targetInvalidations == revision and RefreshIsCurrent(epoch, generation)
end

local positionSettingsRevision, positionPlayer, positionTarget
local function NeedsWorldAnchor(scope)
    if not ScopeHeadEnabled(scope) or not AnyHeadComponent(scope) then return false end
    -- 固定位置仍消费内容和帧通知，只有需要头顶位置的配置才读取单位投影。
    local placement = ScopeLayout(scope).placement
    return placement == nil or (placement.needsHead ~= false and (placement.slots ~= nil or placement.mode ~= "fixed"))
end

local function ProjectScope(scope)
    local projection = Projection()
    if type(projection) ~= "table" or type(projection.ProjectUnit) ~= "function" then
        local lane = F.laneData[scope] or {}
        lane.x, lane.y, lane.depth, lane.source = nil, nil, nil, nil
        lane.projectErr = "projection_service_unavailable"
        F.laneData[scope] = lane
        return false
    end
    -- 原生血条与附着图标必须共用 native_unit 锚点；缺失时隐藏，不在不同帧
    -- 切换到 world+1 米的另一投影（也不覆写 behind_camera 否决），避免跳位和背面残影。
    local x, y, depth, err = projection:ProjectUnit(scope)
    local source = x ~= nil and "native_unit" or nil
    local lane = F.laneData[scope] or {}
    local changed = lane.x ~= x or lane.y ~= y or lane.depth ~= depth
    if x ~= nil and y ~= nil and depth ~= nil then
        lane.x, lane.y, lane.depth, lane.source = x, y, depth, source
        lane.projectErr = nil
    else
        lane.x, lane.y, lane.depth, lane.source = nil, nil, nil, nil
        lane.projectErr = err or "projection_failed"
    end
    F.laneData[scope] = lane
    return changed
end

function F:PositionTick()
    if (tonumber(self.consumerCount) or 0) <= 0 then return true end
    local revision = SettingsRevision()
    if positionSettingsRevision ~= revision then
        positionPlayer, positionTarget = NeedsWorldAnchor("player"), NeedsWorldAnchor("target")
        positionSettingsRevision = revision
    end
    if positionPlayer then ProjectScope("player") end
    if positionTarget then ProjectScope("target") end
    -- raw屏幕视口由同一Service提供，不再用插件logical尺寸裁剪raw投影。
    -- 有限缓存仅减少视口getter；分辨率变更最多等待250ms，位置本身从不缓存/插值。
    local now = S.NowMs and S.NowMs() or 0
    if self.viewportAt == nil or now - self.viewportAt >= 250 then
        local service = Projection()
        if service and type(service.GetUiParentViewport) == "function" then
            self.viewportWidth, self.viewportHeight = service:GetUiParentViewport()
        end
        self.viewportAt = now
        local api=Api()
        if api and type(api.GetUiMetrics)=='function'then
            local _,_,_,logicalWidth,logicalHeight=api:GetUiMetrics()
            self.fixedViewportWidth,self.fixedViewportHeight=logicalWidth,logicalHeight
        end
    end
    self.pvpMetrics.positionTicks = self.pvpMetrics.positionTicks + 1
    BumpLane("position")
    -- 位置事件只移动父容器；静止帧也允许消费待提交的内容dirty，不再重复ProjectPlates。
    Publish("v3.buff_display.plates.motion", "position")
    return true
end

function F:GetHeadViewport() return self.viewportWidth, self.viewportHeight end
function F:GetFixedHudViewport() return self.fixedViewportWidth,self.fixedViewportHeight end

local function NormalizeDistance(value)
    if type(value) == "table" then value = value.distance end
    local n = tonumber(value)
    return n ~= nil and n >= 0 and n or nil
end

function F:DistanceTick()
    if (tonumber(self.consumerCount) or 0) <= 0 then return true end
    local api = Api()
    local changed = false
    -- 距离仅对目标有意义；玩家自身距离按定义为 0。
    if ScopeHeadEnabled("target") then
        local lane = self.laneData.target or {}
        local value = nil
        if api ~= nil and type(api.CallCapability) == "function" and X2Unit ~= nil then
            local ok, raw = api:CallCapability("X2Unit:UnitDistance", X2Unit, "UnitDistance", "target")
            value = ok and NormalizeDistance(raw) or nil
        elseif type(Global("UnitDistance")) == "function" then
            local unitDistance = Global("UnitDistance")
            local ok, raw = pcall(unitDistance, "target")
            value = ok and NormalizeDistance(raw) or nil
        end
        if lane.distance ~= value then lane.distance, changed = value, true end
        self.laneData.target = lane
    end
    BumpLane("distance")
    if changed == true then Publish("v3.buff_display.plates.updated", "distance") end
    return true
end

-- 职业模板仅允许已确认 PLAYER；UnitGearScore 按 unit token 读取，不共用此门。装备图标仍只读 player。
-- UnitIdentityV3 已有 60s kind TTL 和 1.5s 失败 TTL，此处不增加重复缓存成本。
local targetKindCache = { kind = nil, at = 0 }
local TARGET_KIND_TTL_MS = 1200
local function ResolveTargetKind()
    local now = math.max(0, tonumber(S.NowMs and S.NowMs()) or 0)
    if targetKindCache.kind ~= nil and now - targetKindCache.at <= TARGET_KIND_TTL_MS then return targetKindCache.kind end
    local kind = nil
    local identity = S.Services and S.Services.UnitIdentityV3 or nil
    local api = Api()
    if type(identity) == "table" and type(identity.GetById) == "function"
        and api ~= nil and type(api.CallCapability) == "function" and X2Unit ~= nil then
        local ok, targetId = api:CallCapability("X2Unit:GetTargetUnitId", X2Unit, "GetTargetUnitId")
        if ok ~= true or targetId == nil then
            ok, targetId = api:CallCapability("X2Unit:GetUnitId", X2Unit, "GetUnitId", "target")
        end
        local idText = tostring(targetId or "")
        if idText ~= "" and idText ~= "0" and idText ~= "nil" then
            local info = identity:GetById(idText, { includeKind = true })
            if type(info) == "table" and info.kind ~= nil then kind = info.kind end
        end
    end
    targetKindCache.kind, targetKindCache.at = kind, now
    return kind
end
local function TargetIsPlayer()
    return ResolveTargetKind() == "PLAYER"
end

-- 仅 TARGET_CHANGED、Consumer 启动或显式编辑时读取 UnitName，不能接入位置/距离/视觉 Tick。
-- 别名只是本地映射，不改真实身份。RU kind 曾延迟误判，故不作为保存硬门；未保存的 NPC/物件自然没有备注。
local function ReadCurrentTargetName()
    local api = Api()
    if api == nil or type(api.CallCapability) ~= "function" or X2Unit == nil then return nil, "X2Unit 不可用" end
    local ok, value, err = api:CallCapability("X2Unit:UnitName", X2Unit, "UnitName", "target")
    if ok ~= true then return nil, tostring(err or "目标名字读取失败") end
    local name = tostring(value or "")
    if type(S.Utils) == "table" and type(S.Utils.Trim) == "function" then name = S.Utils.Trim(name)
    else name = name:match("^%s*(.-)%s*$") end
    if name == "" then return nil, "当前没有可读目标" end
    return name
end

function F:RefreshTargetAliasIdentity(reason)
    self.laneData.target = self.laneData.target or {}
    local lane = self.laneData.target
    -- 仅在已有身份刷新边读取两个受能力门保护的ID；不以名字/零距离猜自身，不进入逐帧查询。
    local isSelf,targetPresent=false,false
    local api=Api()
    if api and type(api.CallCapability)=='function'and X2Unit~=nil then
        local okPlayer,playerId=api:CallCapability('X2Unit:GetUnitId',X2Unit,'GetUnitId','player')
        local okTarget,targetId=api:CallCapability('X2Unit:GetUnitId',X2Unit,'GetUnitId','target')
        local playerText,targetText=tostring(playerId or ''),tostring(targetId or '')
        isSelf=okPlayer==true and okTarget==true and playerText~=''and playerText~='0'and playerText~='nil'and playerText==targetText
        targetPresent=okTarget==true and targetText~=''and targetText~='0'and targetText~='nil'
    end
    local name = ReadCurrentTargetName()
    local alias = nil
    if name ~= nil and type(self.ResolveTargetAlias) == "function" then alias = self:ResolveTargetAlias(name) end
    local changed = lane.targetName ~= name or lane.targetAlias ~= alias or lane.isSelf~=isSelf
    lane.targetName, lane.targetAlias, lane.isSelf = name, alias, isSelf
    -- 复用身份事件边的现有 getter 结果；固定模式的显隐不得靠头顶投影或零距离猜目标存在。
    lane.targetPresent = targetPresent or name ~= nil
    self.laneData.target = lane
    if changed then
        BumpLane("metadata") -- 仅复用内容 revision；不触发 Metadata Native 读取。
        Publish("v3.buff_display.plates.updated", tostring(reason or "target_alias"), "target")
    end
    Publish("v3.buff_display.target_alias", tostring(reason or "target_alias"))
    return true, name
end

function F:IsTargetSelf()
    return type(self.laneData.target)=='table'and self.laneData.target.isSelf==true
end

function F:IsHudUnitAvailable(scope)
    return scope == "player" or (scope == "target" and type(self.laneData.target) == "table" and self.laneData.target.targetPresent == true)
end

function F:GetCurrentTargetAliasEditorSnapshot()
    local storeOk, storeErr = true, nil
    if type(self.EnsureTargetAliasStoreLoaded) == "function" then storeOk, storeErr = self:EnsureTargetAliasStoreLoaded() end
    local name, nameErr = ReadCurrentTargetName()
    local alias = nil
    if name ~= nil and type(self.ResolveTargetAlias) == "function" then
        -- 编辑器需要在“显示关闭”时仍能看到已保存别名；直接读索引而不是 Resolve 的显示门。
        alias = type(self.TargetAliasIndex) == "table" and self.TargetAliasIndex[name] or nil
    end
    local snapshotErr = storeOk == true and nameErr or tostring(storeErr or "目标自定义名字存档不可用")
    if storeOk == true and nameErr == nil then snapshotErr = nil end
    local hud = type(self.GetTargetAliasHudConfigProjection) == "function" and self:GetTargetAliasHudConfigProjection()
        or { enabled=true, x=0, y=-94, fontSize=12, alpha=1.0 }
    return {
        available = storeOk == true,
        targetAvailable = name ~= nil,
        name = name,
        alias = alias,
        enabled = hud.enabled ~= false,
        hud = { x=hud.x, y=hud.y, fontSize=hud.fontSize, alpha=hud.alpha },
        count = type(self.TargetAliasState) == "table" and #(self.TargetAliasState.entries or {}) or 0,
        error = snapshotErr,
    }
end

function F:SaveCurrentTargetAlias(alias)
    local name, nameErr = ReadCurrentTargetName()
    if name == nil then return false, nameErr or "当前没有可读目标" end
    if type(self.UpsertTargetAlias) ~= "function" then return false, "目标自定义名字 Store 未加载" end
    local ok, err = self:UpsertTargetAlias(name, alias, "target_alias_save")
    if ok ~= true then return false, err end
    self:RefreshTargetAliasIdentity("target_alias_saved")
    self:ReconcileLanes()
    Publish("v3.buff_display.target_alias.config", "saved")
    return true, "已保存 " .. name .. " 的自定义名字"
end

function F:RemoveCurrentTargetAlias()
    local name, nameErr = ReadCurrentTargetName()
    if name == nil then return false, nameErr or "当前没有可读目标" end
    if type(self.RemoveTargetAlias) ~= "function" then return false, "目标自定义名字 Store 未加载" end
    local ok, err = self:RemoveTargetAlias(name, "target_alias_remove")
    if ok ~= true then return false, err end
    self:RefreshTargetAliasIdentity("target_alias_removed")
    self:ReconcileLanes()
    Publish("v3.buff_display.target_alias.config", "removed")
    return true, "已删除 " .. name .. " 的自定义名字"
end

function F:SetCurrentTargetAliasDisplayEnabled(value)
    if type(self.SetTargetAliasDisplayEnabled) ~= "function" then return false, "目标自定义名字 Store 未加载" end
    local ok, err = self:SetTargetAliasDisplayEnabled(value == true, "target_alias_display")
    if ok ~= true then return false, err end
    self:RefreshTargetAliasIdentity("target_alias_display")
    self:ReconcileLanes()
    Publish("v3.buff_display.target_alias.config", "display")
    return true
end

-- 校准只提交 alias 的 enabled/x/y/fontSize/alpha；名字映射另由保存/删除命令维护，取消校准不写几何。
function F:PersistTargetAliasHudCalibration(value, reason)
    if type(self.PersistTargetAliasHudConfig) ~= "function" then return false, "目标自定义名字 HUD Store 未加载" end
    local ok, err = self:PersistTargetAliasHudConfig(value, reason or "target_alias_hud_calibration")
    if ok ~= true then return false, err end
    self:RefreshTargetAliasIdentity("target_alias_hud_calibration")
    self:ReconcileLanes()
    Publish("v3.buff_display.target_alias.config", "hud")
    Publish("v3.buff_display.plates.updated", "target_alias_hud")
    return true
end

-- X2Unit 是装分 Authority；格式解析统一收敛到 S.Utils.ParseGearScore，避免状态显示与
-- 团队战备检查各自维护一套地区数字规则。Feature 只负责调用 API 与记录最近诊断。
local function ReadGearScore(scope)
    local dia = F.EquipmentDiagnostics
    if dia ~= nil then
        dia.gearScoreReads = (tonumber(dia.gearScoreReads) or 0) + 1
        dia.gearScoreLastScope = tostring(scope or "")
        dia.gearScoreLastAt = math.max(0, tonumber(S.NowMs and S.NowMs()) or 0)
        dia.gearScoreLastError = nil
    end
    local api = Api()
    if api == nil or type(api.CallCapability) ~= "function" or X2Unit == nil then
        if dia ~= nil then
            dia.gearScoreErrors = (tonumber(dia.gearScoreErrors) or 0) + 1
            dia.gearScoreLastError = "api_unavailable"
            dia.gearScoreLastRawType, dia.gearScoreLastRaw, dia.gearScoreLastValue = nil, nil, nil
        end
        return nil
    end
    -- comma=false 是文档契约；目标由 unit token target 表达，禁止通过第二参数选择目标。
    local ok, raw, err = api:CallCapability("X2Unit:UnitGearScore", X2Unit, "UnitGearScore", scope, false)
    local value, formatted = nil, false
    if ok == true and S.Utils ~= nil and type(S.Utils.ParseGearScore) == "function" then
        value, formatted = S.Utils.ParseGearScore(raw)
    end
    if dia ~= nil then
        dia.gearScoreLastRawType = type(raw)
        local rawText = raw == nil and "nil" or tostring(raw)
        if #rawText > 48 then rawText = string.sub(rawText, 1, 48) .. "…" end
        dia.gearScoreLastRaw = rawText
        dia.gearScoreLastValue = value
        if formatted == true then dia.gearScoreFormatted = (tonumber(dia.gearScoreFormatted) or 0) + 1 end
        if ok ~= true then
            dia.gearScoreErrors = (tonumber(dia.gearScoreErrors) or 0) + 1
            dia.gearScoreLastError = tostring(err or "read_failed")
        elseif value == nil then
            -- NPC 或不可查看单位返回 nil/0 属正常情况；保留可观察信息，不能每个 P3 Tick 都计为 API 故障。
            dia.gearScoreUnavailable = (tonumber(dia.gearScoreUnavailable) or 0) + 1
            dia.gearScoreLastError = "unavailable"
        end
    end
    return value
end

local function UpdateGearScore(lane, scope, due, epoch, generation)
    -- 装分 nil/0/异常时清旧值，不能将自身值复制给目标。
    local score = nil
    if ComponentEnabled("gearScore", scope) then
        if not due then return false end
        local previousLane = F.laneData[scope]
        score = ReadGearScore(scope)
        if not RefreshIsCurrent(epoch, generation) or F.laneData[scope] ~= previousLane then return false end
    end
    if lane.gearScore == score then return false end
    lane.gearScore = score
    return true
end

local function RefreshTargetGearScore()
    if Settings().headEnabled == false or not ScopeHeadEnabled("target") then return end
    -- 目标切换已清空原目标的缓存。补采只读新目标装分，并保留周期读的时点。
    if UpdateGearScore(F.laneData.target, "target", true, F.eventEpoch, S.Generation) then
        BumpLane("equipment")
        Publish("v3.buff_display.plates.updated", "equipment", "target")
    end
end

local function ReadClass(scope)
    local api = Api()
    if api == nil or type(api.CallCapability) ~= "function" then return nil end
    local ok, templates = api:CallCapability("X2Unit:GetTargetAbilityTemplates", X2Unit, "GetTargetAbilityTemplates", scope)
    if ok ~= true or type(templates) ~= "table" or templates[1] == nil or templates[2] == nil or templates[3] == nil then return nil end
    local indices = { tonumber(templates[1].index), tonumber(templates[2].index), tonumber(templates[3].index) }
    if indices[1] == nil or indices[2] == nil or indices[3] == nil then return nil end
    table.sort(indices)
    local key = string.format("name_%d_%d_%d", indices[1], indices[2], indices[3])
    if key == "name_30_30_30" then return nil end
    local x2Locale, combinedText = Global("X2Locale"), Global("COMBINED_ABILITY_NAME_TEXT")
    if x2Locale == nil or type(x2Locale.LocalizeUiText) ~= "function" or combinedText == nil then return nil end
    local localizedOk, localized = api:CallCapability("X2Locale:LocalizeUiText", x2Locale, "LocalizeUiText", combinedText, key, "")
    if localizedOk ~= true or localized == nil or tostring(localized) == "" then return nil end
    -- 沿用中央精确三天赋分类，不以装备/名称猜职业；
    -- 图标是类别提示而非新的团队职责判定，未知组合保留真职业名且不冒用别人的图标。
    local catalog = S.Data and S.Data.TeamAutoRoleCatalog
    local row = catalog and catalog.byClassKey and catalog.byClassKey[key]
    local icon = row and catalog.iconByClassType and catalog.iconByClassType[row.classType]
    return { name = tostring(localized), key = key, icon = icon }
end

function F:MetadataTick(onlyScope)
    if (tonumber(self.consumerCount) or 0) <= 0 then return true end
    local changed = false
    for _, scope in ipairs(HUD_SCOPES) do
        if (onlyScope == nil or scope == onlyScope) and ScopeHeadEnabled(scope) and ComponentEnabled("class", scope) then
            local lane = self.laneData[scope] or {}
            -- UNIT-SCOPE 门槛：职业模板是玩家元数据，NPC/UNKNOWN 目标必须拒绝，不能把自身职业显示在其他单位头顶。
            local value = nil
            if scope == "player" or TargetIsPlayer() then value = ReadClass(scope) end
            -- 将旧字符串通道值归一化为 { name } 记录。
            local normalized = value
            if type(value) == "string" then normalized = { name = value, key = nil } end
            local same = (lane.class == nil and normalized == nil)
                or (type(lane.class) == "table" and type(normalized) == "table"
                    and tostring(lane.class.name) == tostring(normalized.name)
                    and lane.class.key == normalized.key and lane.class.icon == normalized.icon)
            if same ~= true then lane.class, changed = normalized, true end
            self.laneData[scope] = lane
        end
    end
    BumpLane("metadata")
    if changed then Publish("v3.buff_display.plates.updated", "metadata", onlyScope) end
    return true
end

-- 装备槽常量加载时未必存在；通过安全全局读取器解析，缺失时按文档槽位回退，不能让通道异常。
local EQUIPMENT_SLOTS = {
    mainHand = function() local v = Global("ES_MAINHAND"); return type(v) == "number" and v or 16 end,
    offHand = function() local v = Global("ES_OFFHAND"); return type(v) == "number" and v or 17 end,
    ranged = function() local v = Global("ES_RANGED"); return type(v) == "number" and v or 18 end,
    wings = function() local v = Global("ES_BACKPACK"); return type(v) == "number" and v or nil end,
}

-- slotId 是数值装备槽，scope 只接受 player/target。RU 实测忽略 targetEquippedItem，因此目标读取须在上游拒绝。
-- 错误和图标字段记入有界 EquipmentDiagnostics；不能因 GearV3 路由存在就认定客户端图标可用。
local function ReadEquippedIcon(slotId, scope)
    if slotId == nil or scope ~= "player" then
        if slotId == nil then
            local dia = F.EquipmentDiagnostics
            if dia ~= nil then dia.unresolvedSlots = (tonumber(dia.unresolvedSlots) or 0) + 1 end
        end
        return nil
    end

    local dia = F.EquipmentDiagnostics
    local item, readErr = nil, nil
    local gear = S.Services and S.Services.GearV3 or nil
    local readSource = "direct"
    if type(gear) == "table" and type(gear.GetEquipped) == "function" then
        item, readErr = gear:GetEquipped(slotId)
        readSource = "gear_v3"
    else
        -- 仅供启动阶段的温和回退；toc.g 中 Service 先于 Feature 加载，正常运行应使用 GearV3。这里只读 PLAYER，targetEquippedItem 必须为 false，与 GearV3 一致；禁止通过本 API 推断目标装备。
        local api = Api()
        local equipment = Global("X2Equipment")
        if api ~= nil and type(api.CallCapability) == "function" and equipment ~= nil then
            local ok, value, err = api:CallCapability("X2Equipment:GetEquippedItemTooltipInfo", equipment, "GetEquippedItemTooltipInfo", slotId, false)
            if ok == true then item = value else readErr = err end
        else
            readErr = "api_unavailable"
        end
    end
    if dia ~= nil then
        dia.reads = (tonumber(dia.reads) or 0) + 1
        dia.lastReadSource = readSource
        if readErr ~= nil then
            dia.readErrors = (tonumber(dia.readErrors) or 0) + 1
            dia.lastError = tostring(readErr)
        elseif type(item) ~= "table" then
            dia.emptySlots = (tonumber(dia.emptySlots) or 0) + 1
        end
    end
    if readErr ~= nil or type(item) ~= "table" then return nil end
    local icon = tostring(item.icon or item.iconPath or item.path or "")
    local rawGradeIcon = item.gradeIcon or item.grade_icon
    local gradeIconPath = type(rawGradeIcon) == "string" and rawGradeIcon or ""
    local name = tostring(item.name or item.itemName or "")
    if dia ~= nil then
        if icon ~= "" then
            dia.validIcons = (tonumber(dia.validIcons) or 0) + 1
            dia.iconField = item.icon ~= nil and "icon" or (item.iconPath ~= nil and "iconPath" or "path")
            dia.lastIcon = icon ~= "" and tostring(icon) or dia.lastIcon
        elseif name ~= "" then
            -- Tooltip 无已知图标字段时，仅捕获一次数据形态，让客户端证据给出真实字段名。
            dia.nameOnlyTooltips = (tonumber(dia.nameOnlyTooltips) or 0) + 1
            if dia.sampleItemKeys == nil then
                local keys = {}
                for key in pairs(item) do keys[#keys + 1] = tostring(key) end
                table.sort(keys)
                dia.sampleItemKeys = table.concat(keys, ",")
            end
        end
    end
    if icon == "" and name == "" then return nil end
    return { icon = icon, gradeIconPath = gradeIconPath, name = name }
end

local function SameEquipmentItem(left, right)
    if left == nil or right == nil then return left == right end
    if type(left) ~= "table" or type(right) ~= "table" then return false end
    return tostring(left.icon or "") == tostring(right.icon or "")
        and tostring(left.gradeIconPath or "") == tostring(right.gradeIconPath or "")
        and tostring(left.name or "") == tostring(right.name or "")
end

function F:EquipmentTick(onlyFast, forceGearScoreScope)
    local epoch, generation = self.eventEpoch, S.Generation
    if not RefreshIsCurrent(epoch, generation) then return true end
    -- 自己装备与装分分频，不改GetEquipped Authority；显式完整刷新仍可立即读装分。
    -- 无效装备读取仍清旧图，不把旧武器当作当前真相。周期/合并事件只执行有界快项。
    local now = S.NowMs and S.NowMs() or 0
    local scoresDue = onlyFast ~= true or self.lastGearScoreAt == nil or now - self.lastGearScoreAt >= 1000
    if scoresDue then self.lastGearScoreAt = now end
    -- TARGET_CHANGED 可额外读取一次新目标装分，不强刷 player，也不推进 lastGearScoreAt；周期仍按 1000ms 限频。
    forceGearScoreScope = (forceGearScoreScope == "player" or forceGearScoreScope == "target") and forceGearScoreScope or nil
    self.pvpMetrics.equipmentTicks = self.pvpMetrics.equipmentTicks + 1
    self.pvpMetrics.lastEquipmentAt = now
    local dia = F.EquipmentDiagnostics
    if dia ~= nil then
        dia.laneTicks = (tonumber(dia.laneTicks) or 0) + 1
        dia.lastTickAt = now
    end
    local changed = false
    for _, scope in ipairs({ "player", "target" }) do
        if ScopeHeadEnabled(scope) then
            local previousLane = self.laneData[scope]
            local lane = previousLane or {}
            local scopeChanged = false
            -- RU GetEquippedItemTooltipInfo 会返回自身装备，目标缓存必须清掉。GetEquippedItemInfo/GetEquippedItemTooltipText 也不允许作为替代。
            if scope ~= "player" then
                for _, key in ipairs({ "mainHand", "offHand", "ranged", "wings" }) do
                    if lane[key] ~= nil then lane[key], scopeChanged = nil, true end
                end
            end
            -- gearScore 按 player/target token 直接读取并解析千分位；class 保留 PLAYER gate，图标仍只读 player。
            if UpdateGearScore(lane, scope, scoresDue or forceGearScoreScope == scope, epoch, generation) then scopeChanged = true end
            if not RefreshIsCurrent(epoch, generation) then return true end
            -- 武器/滑翔翼图标仅限 player。品质覆盖与图标来自同一 tooltip，不增加 Native 读取；也必须比较品质，不能因基础图标未变漏掉品质变化。
            if scope == "player" then
                for _, key in ipairs({ "mainHand", "offHand", "ranged", "wings" }) do
                    if ComponentEnabled(key, scope) then
                        local slotId = EQUIPMENT_SLOTS[key]()
                        local item = ReadEquippedIcon(slotId, scope)
                        if not RefreshIsCurrent(epoch, generation) then return true end
                        if not SameEquipmentItem(lane[key], item) then lane[key], scopeChanged = item, true end
                    end
                end
            end
            -- 原生读取中切换目标会更换目标 lane，禁止把旧表重新挂回。
            if self.laneData[scope] == previousLane then
                self.laneData[scope] = lane
                changed = scopeChanged or changed
            end
        end
    end
    BumpLane("equipment")
    if changed == true then Publish("v3.buff_display.plates.updated", "equipment") end
    return true
end

function F:CastTick(onlyScope)
    if (tonumber(self.consumerCount) or 0) <= 0 then return true end
    local casting = Casting()
    local changed = false
    for _, scope in ipairs(HUD_SCOPES) do
        if (onlyScope == nil or scope == onlyScope) and ScopeHeadEnabled(scope) and ComponentEnabled("castBar", scope) then
            local lane = self.laneData[scope] or {}
            local cast = type(casting) == "table" and type(casting.Get) == "function" and casting:Get(scope) or nil
            local old = lane.cast
            local same = (old == nil and cast == nil) or (type(old) == "table" and type(cast) == "table"
                and old.spellName == cast.spellName and old.totalMs == cast.totalMs
                and math.abs((old.currMs or 0) - (cast.currMs or 0)) < 50)
            if same ~= true then lane.cast, changed = cast, true end
            self.laneData[scope] = lane
        end
    end
    BumpLane("cast")
    if changed then Publish("v3.buff_display.plates.updated", "cast", onlyScope) end
    return true
end

-- 通道协调：组件门槛与 Demand。

local function LaneNeeds(laneKey, settings)
    local positionActive = HeadScopeActive()
    if laneKey == "aura" then
        -- 管理留存与HUD开关独立，否则隐藏Buff组件会让短状态无机会进入留存列表。
        if ManagementRetaining() then return true end
        -- 目标类型组件消费同一个 Aura 租约；隐藏 Buff 行不能意外停掉类型识别。
        if positionActive and ScopeHeadEnabled("target")
            and (ComponentEnabled("mainHand", "target") or ComponentEnabled("offHand", "target")) then return true end
        return (settings.showBuffs ~= false or settings.showDebuffs ~= false)
            and (ComponentEnabled("buffs") or ComponentEnabled("debuffs") or (tonumber(F.consumerCount) or 0) > 0)
    end
    if laneKey == "position" then return positionActive end
    if laneKey == "distance" then return positionActive and ComponentEnabled("distance") end
    if laneKey == "metadata" then return positionActive and ComponentEnabled("class") end
    if laneKey == "equipment" then
        return positionActive and (ComponentEnabled("gearScore") or ComponentEnabled("mainHand")
            or ComponentEnabled("offHand") or ComponentEnabled("ranged") or ComponentEnabled("wings"))
    end
    if laneKey == "cast" then return positionActive and ComponentEnabled("castBar") end
    return false
end

local function HasTrackedCooldowns()
    local tracked = type(Settings().trackedCooldowns) == "table" and Settings().trackedCooldowns or {}
    return (type(tracked.skill) == "table" and #tracked.skill > 0)
        or (type(tracked.mate) == "table" and #tracked.mate > 0)
end

local function CooldownRuntimeNeeded()
    -- trackedCooldowns 只能存 Skill ID；CooldownObservationV3 直接读取 GetCooldown/GetMateCooldown，不等待 Buff 或战斗事件。
    -- 施放成功事件仅用于发现自身 Skill ID。合法 Consumer 与追踪项存在时保持有界探测，HUD 隐藏只停展示。
    -- Feature 禁用或最后 Consumer 释放才回收任务/临时缓存；target 不能使用本机 LocalNative。
    if HasTrackedCooldowns() then return true end
    if ComponentEnabled("cooldowns", "player") then return true end
    return F.cooldownManagementActive == true
end

function F:_AcquireCooldowns()
    local service = Cooldowns()
    if type(service) ~= "table" or type(service.AcquireConsumer) ~= "function" then return false, "共享 Cooldown 服务不可用" end
    local tracked = type(Settings().trackedCooldowns) == "table" and Settings().trackedCooldowns or {}
    -- 自己 CD HUD 开启或 CD 管理页可见即发现本机施放的 Skill ID；目标 HUD 不消费本机 CD。
    -- 关闭 HUD 后只有显式手动追踪继续读 Native，不为不可见自动预览持有 CombatBus。
    local automatic = F.cooldownManagementActive == true
        or (Settings().headEnabled ~= false and ScopeHeadEnabled("player") and ComponentEnabled("cooldowns", "player"))
    local localIds,seen={},{}
    for _,kind in ipairs({"skill","mate"}) do for _,id in ipairs(tracked[kind] or {}) do if not seen[id] then seen[id]=true;localIds[#localIds+1]=id end end end
    local ok, err = service:AcquireConsumer("buff_display:cooldowns", {
        localIds=localIds, automatic = automatic, purpose = "buff_display",
    })
    if ok ~= true then return false, err end
    self.cooldownHeld = true
    -- UI 重开时 Native 冷却可能已在运行；Acquire/update 立即同步服务独立快照，不能等待下一个 100ms revision 边沿。
    self:CooldownTick("cooldown_acquire")
    return true
end

function F:_ReleaseCooldowns()
    if self.cooldownHeld ~= true then return true end
    local service = Cooldowns()
    if type(service) ~= "table" or type(service.ReleaseConsumer) ~= "function" then return false, "共享 Cooldown 服务释放不可用" end
    local ok, err = service:ReleaseConsumer("buff_display:cooldowns")
    if ok ~= true then return false, err end
    self.cooldownHeld = false
    self.laneData.player = self.laneData.player or {}
    self.laneData.player.cooldownRows = {}
    return true
end

function F:GetCooldownStatusProjection()
    local service=Cooldowns()
    if type(service)=="table" and type(service.GetDiscoveryState)=="function" then return service:GetDiscoveryState() end
    return {enabled=false,subscribed=false,discovered=0,active=0}
end

function F:CooldownTick(reason)
    local service = Cooldowns()
    self.laneData.player = self.laneData.player or {}
    local rows = type(service) == "table" and type(service.GetActiveRows) == "function" and select(1, service:GetActiveRows()) or {}
    -- 本机事实与追踪选择分离；按 settings revision 缓存的索引过滤，不逐帧扫描保存名单。
    -- 服务仍可提供自动发现列表，但 HUD 仅显示显式选择，取消后再次施放也不会自己加回来。
    local selected,seen = {},{}
    for _, row in ipairs(rows) do
        if (self:IsTrackedCooldownId(row.id,"skill") or self:IsTrackedCooldownId(row.id,"mate")) and not seen[row.id] then
            seen[row.id]=true
            -- 统一收藏仍保留 Native 的真实来源/坐骑类型供 HUD 与诊断取证，不把目标当成本机。
            if row.source=="mate" then row.kind="mate" end
            selected[#selected+1] = row
        end
    end
    self.laneData.player.cooldownRows = selected
    -- 只留常数规模的最后正读数，导出晚于冷却结束仍能确认曾进入 HUD 队列。
    -- 不写 Store、不打印逐帧日志；完整当前条目在用户显式诊断时从缓存限量复制。
    local evidence=self.cooldownHudEvidence
    evidence.ticks=evidence.ticks+1
    if #selected>0 then
        evidence.nonemptyTicks=evidence.nonemptyTicks+1
        evidence.lastActiveAt=S.NowMs and S.NowMs() or 0
        evidence.lastActiveCount=#selected
        local row=selected[1];local last=evidence.lastActive
        last.id,last.kind,last.remainingMs,last.iconPath=row.id,row.kind,row.remainingMs,row.iconPath
    end
    self.laneData.target = self.laneData.target or {}
    self.laneData.target.cooldownRows = {}
    -- CD 拥有独立投影 revision；禁止为了唤醒 Presentation 增加 Aura revision，避免诊断误将冷却变化归因于 Buff 观察。
    self.cooldownRevision = (tonumber(self.cooldownRevision) or 0) + 1
    Publish("v3.buff_display.plates.updated", tostring(reason or "cooldown"))
    Publish("v3.buff_display.updated", "cooldown")
    return true
end

function F:GetCooldownHudDiagnostics()
    local service=Cooldowns()
    local active=type(service)=="table" and type(service.GetActiveRows)=="function" and service:GetActiveRows() or {}
    local native,nativeCount={},0
    if type(service)=="table" and type(service.GetNativeEvidence)=="function" then native,nativeCount=service:GetNativeEvidence(32,true) end
    nativeCount=tonumber(nativeCount) or #native
    local tracked=Settings().trackedCooldowns or {}
    local selected=(self.laneData.player or {}).cooldownRows or {}
    local samples={}
    for i=1,math.min(16,#active) do
        local row=active[i]
        samples[#samples+1]={id=row.id,kind=row.kind,source=row.source,remainingMs=row.remainingMs,iconPath=row.iconPath,
            selected=self:IsTrackedCooldownId(row.id,"skill") or self:IsTrackedCooldownId(row.id,"mate"),trackedOwn=self:IsTrackedCooldownId(row.id,"skill"),
            trackedMate=self:IsTrackedCooldownId(row.id,"mate"),authority=row.authority,stale=row.stale==true}
    end
    local evidence=self.cooldownHudEvidence
    return {contractVersion=1,enabled=self.enabled==true,runtimeHeld=self.cooldownHeld==true,
        headEnabled=Settings().headEnabled~=false,headPlayer=ScopeHeadEnabled("player"),componentEnabled=ComponentEnabled("cooldowns","player"),
        savedOwn=#(tracked.skill or {}),savedMate=#(tracked.mate or {}),serviceActive=#active,selectedActive=#selected,
        projected=#(self:GetPlatesProjection("player").cooldowns or {}),activeRows=samples,activeSampleTruncated=#active>#samples,
        nativeEvidence=native,nativeSampleCount=#native,nativeEvidenceCount=nativeCount,nativeSampleTruncated=nativeCount>#native,
        revision=self.cooldownRevision,ticks=evidence.ticks,nonemptyTicks=evidence.nonemptyTicks,
        lastActiveAt=evidence.lastActiveAt,lastActiveCount=evidence.lastActiveCount,lastActive=S.Utils.DeepCopy(evidence.lastActive)}
end

function F:ReconcileLanes()
    if self.enabled ~= true or (tonumber(self.consumerCount) or 0) <= 0 then
        for laneKey in pairs(self.lanes) do SetLaneActive(laneKey, false, nil) end
        local cooldownOk, cooldownErr = self:_ReleaseCooldowns()
        local releaseOk, releaseErr = self:_ReleaseCasting()
        self.laneData = { player = {}, target = {} }
        if cooldownOk ~= true then return false, cooldownErr end
        return releaseOk, releaseErr
    end
    local settings = Settings()
    local cooldownNeeded = CooldownRuntimeNeeded()
    if cooldownNeeded then
        local cooldownOk, cooldownErr = self:_AcquireCooldowns()
        if cooldownOk ~= true then return false, cooldownErr end
    else
        local cooldownOk, cooldownErr = self:_ReleaseCooldowns()
        if cooldownOk ~= true then return false, cooldownErr end
    end
    local castNeeded = LaneNeeds("cast", settings)
    if castNeeded then
        local castOk, castErr = self:_AcquireCasting()
        if castOk ~= true then return false, castErr end
    else
        local castOk, castErr = self:_ReleaseCasting()
        if castOk ~= true then return false, castErr end
    end
    SetLaneActive("aura", LaneNeeds("aura", settings), function() return F:Refresh("aura_lane") end, true)
    SetLaneActive("position", LaneNeeds("position", settings), function() return F:PositionTick() end, true)
    SetLaneActive("distance", LaneNeeds("distance", settings), function() return F:DistanceTick() end, true)
    SetLaneActive("metadata", LaneNeeds("metadata", settings), function() return F:MetadataTick() end, true)
    SetLaneActive("equipment", LaneNeeds("equipment", settings), function() return F:EquipmentTick(true) end, true)
    SetLaneActive("cast", castNeeded, function() return F:CastTick() end, true)
    return true
end

-- 投影读取接口。

function F:GetProjection(scope, limit)
    scope = tostring(scope or "player")
    if scope == "all" then
        local rows = {}
        for _, name in ipairs({ "player", "target" }) do
            for _, row in ipairs(self.projections[name] or {}) do
                local copy = {}
                for key, value in pairs(row) do copy[key] = value end
                copy.scope, copy.scopeText = name, name == "player" and "自己" or "目标"
                rows[#rows + 1] = copy
            end
        end
        limit = math.max(1, math.floor(tonumber(limit) or #rows))
        while #rows > limit do rows[#rows] = nil end
        return rows, self.revision, { player = self.coverage.player, target = self.coverage.target }
    end
    return self.projections[scope] or {}, self.revision, self.coverage[scope] or { available = false, complete = false, reliable = false }
end

function F:GetSettingsProjection()
    local current = SettingsRevision()
    if settingsCache ~= nil and settingsCacheRevision == current then return S.Utils.DeepCopy(settingsCache) end
    local snapshot = CopySettings()
    settingsCache, settingsCacheRevision = snapshot, current
    return S.Utils.DeepCopy(snapshot)
end

function F:GetHeadPolicyProjection()
    local settings = Settings()
    return {
        headEnabled = settings.headEnabled ~= false,
        headShowAll = settings.headShowAll == true,
        headPlayer = settings.headPlayer ~= false,
        headTarget = settings.headTarget ~= false,
        headShowStacks = settings.headShowStacks ~= false,
        headShowTime = settings.headShowTime ~= false,
    }
end

function F:GetScopeSettingsProjection(scope)
    scope = tostring(scope or "player") == "target" and "target" or "player"
    -- 缓存只含六通道策略和视觉 profile，不复制大追踪表；内部只读，Presentation 取得副本。
    EnsureScopeSettingsCache()
    return S.Utils.DeepCopy(scopeSettingsCache[scope] or {})
end

-- 供渲染器使用的头顶投影：启用组件与有界行。
function F:GetPlatesProjection(scope, settingsProjection, mode)
    scope = tostring(scope or "player")
    local laneData = self.laneData[scope] or {}
    -- Renderer已取得本次独立scope布局时复用它，
    -- 避免同一内容重建复制两份profile。旧调用不传第二参仍取得独立快照；不缓存单位事实。
    local settings = type(settingsProjection)=="table" and settingsProjection or self:GetScopeSettingsProjection(scope)
    local plates = self.ProjectPlates(laneData, settings, self.trackedIndex, scope, mode)
    local maxRevision = tonumber(self.cooldownRevision) or 0
    for _, lane in pairs(self.lanes) do maxRevision = math.max(maxRevision, tonumber(lane.revision) or 0) end
    return plates, maxRevision
end

-- 原生UIParent屏幕坐标，不除以UI缩放；第五返回为只读失败原因，前四参保持兼容。
function F:GetDynamicPlatesProjection(scope)
    local result=self.ProjectDynamicPlates(self.laneData[tostring(scope or "player")] or {})
    local placement=ScopeLayout(scope).placement or {}
    if result.distance==nil and (placement.distanceFixed==true or (placement.slots==nil and placement.mode=='fixed'))then result.distance={value='--m',unknown=true}end
    return result
end

function F:GetPlatesAnchor(scope)
    scope = tostring(scope or "player")
    local lane = self.laneData[scope] or {}
    return lane.x, lane.y, lane.depth, lane.source, lane.projectErr
end

-- 保留旧消费者接口，仅返回追踪的 BUFF 行。
function F:GetTrackedHeadProjection(scope)
    scope = tostring(scope or "player")
    if scope ~= "player" and scope ~= "target" then return {} end
    local settings = self:GetScopeSettingsProjection(scope)
    local buffs = type(settings.components) == "table" and settings.components.buffs or nil
    buffs = type(buffs) == "table" and buffs or {}
    local perRow = math.max(1, math.min(16, math.floor(tonumber(buffs.maxPerRow) or 8)))
    local maxRows = math.max(1, math.min(4, math.floor(tonumber(buffs.maxRows) or 2)))
    local maxIcons = math.min(64, perRow * maxRows)
    local out = {}
    for _, row in ipairs((self.laneData[scope] or {}).buffRows or {}) do
        if row.tracked == true then
            local copy = {}
            for key, value in pairs(row) do copy[key] = value end
            out[#out + 1] = copy
            if #out >= maxIcons then break end
        end
    end
    return out, self.revision, S.Utils.DeepCopy(self.coverage[scope] or {})
end

-- 浮动追踪管理器展示完整追踪列表，每个Buff/Debuff ID一行；实时投影补名称/图标/scope，已消失且未冻结ID保留已消失占位，玩家仍可取消追踪。
function F:GetTrackedList()
    -- 包括非实时条目的管理投影由统一目录负责；这里不再每次热刷重建全部 ID。
    if type(self.GetManagementProjection)=="function" then return self:GetManagementProjection({view="tracked",cacheOwner="widget"}) end
    return {}, self.revision
end

-- 光环消费租约，保持原有契约。

function F:_AcquireAura()
    if self.auraHeld == true then return true end
    local aura = Aura()
    if type(aura) ~= "table" or type(aura.AcquireConsumer) ~= "function" then return false, "共享 Aura 服务不可用" end
    local ok, err = aura:AcquireConsumer("buff_display:aura", { purpose = "buff_display" })
    if ok ~= true then return false, err end
    self.auraHeld = true
    return true
end

function F:_ReleaseAura()
    if self.auraHeld ~= true then return true end
    local aura = Aura()
    if type(aura) ~= "table" or type(aura.ReleaseConsumer) ~= "function" then return false, "共享 Aura 服务释放不可用" end
    local ok, err = aura:ReleaseConsumer("buff_display:aura")
    if ok ~= true then return false, err end
    self.auraHeld = false
    return true
end

function F:_AcquireCasting()
    if self.castingHeld == true then return true end
    local casting = Casting()
    if type(casting) ~= "table" or type(casting.AcquireConsumer) ~= "function" then return false, "共享 Casting 服务不可用" end
    local ok, err = casting:AcquireConsumer("buff_display:casting", { player = true, target = true, intervalMs = LaneInterval("cast"), purpose = "buff_display" })
    if ok ~= true then return false, err end
    self.castingHeld = true
    return true
end

function F:_ReleaseCasting()
    if self.castingHeld ~= true then return true end
    local casting = Casting()
    if type(casting) ~= "table" or type(casting.ReleaseConsumer) ~= "function" then return false, "共享 Casting 服务释放不可用" end
    local ok, err = casting:ReleaseConsumer("buff_display:casting")
    if ok ~= true then return false, err end
    self.castingHeld = false
    return true
end

-- 光环任务契约兼容包装；周期任务由光环通道承担。
function F:_StartTask()
    return SetLaneActive("aura", true, function() return F:Refresh("scheduled") end, true)
end
function F:_StopTask()
    return SetLaneActive("aura", false, nil)
end

function F:_QueueEventRefresh(reason, delayMs)
    if self.enabled ~= true or (tonumber(self.consumerCount) or 0) <= 0 then return true end
    if S.Scheduler == nil then return false, "状态显示事件调度器不可用" end
    -- 旧单reason任务每个事件先删后建，BUFF洪流可永久推迟武器事件，
    -- 并用最后一个reason覆盖其它类型。现在保存三个位的并集与最早期限；后来事件只能合并
    -- 或提前目标切换，绝不向后延时。Authority是本Feature的待处理失效，不是第二份装备缓存。
    local now = S.NowMs and S.NowMs() or 0
    local pending = self.pendingEdges
    reason = tostring(reason or "event")
    if reason == "equipment_changed" then pending.equipment, pending.aura = true, true
    elseif reason == "target_changed" then
        pending.target = true
    else pending.aura = true end
    if self.pendingSince == nil then self.pendingSince = now end
    self.pvpMetrics.queued = self.pvpMetrics.queued + 1
    local delay = reason == "target_changed" and 1 or math.max(1, math.min(50, tonumber(delayMs) or 50))
    local due = now + delay
    local exists = S.Scheduler.tasks and S.Scheduler.tasks[self.eventTaskName] ~= nil
    if exists and self.pendingDue ~= nil and self.pendingDue <= due then
        self.pvpMetrics.merged = self.pvpMetrics.merged + 1
        return true
    end
    if exists then S.Scheduler:RemoveTask(self.eventTaskName) end
    self.pendingDue = due
    local epoch, generation = self.eventEpoch, S.Generation
    local add = S.Scheduler.AddHighFrequencyOneShot or S.Scheduler.AddOneShot
    if type(add) ~= "function" then return false, "状态显示事件合并任务不可用" end
    local ok = add(S.Scheduler, self.eventTaskName, delay, function()
        if not RefreshIsCurrent(epoch, generation) then return true end
        local edges, since = F.pendingEdges, F.pendingSince
        F.pendingEdges, F.pendingSince, F.pendingDue = {}, nil, nil
        local targetRevision = F.pvpMetrics.targetInvalidations
        local at = S.NowMs and S.NowMs() or 0
        F.pvpMetrics.drained = F.pvpMetrics.drained + 1
        F.pvpMetrics.maxQueueAgeMs = math.max(F.pvpMetrics.maxQueueAgeMs, at - (since or at))
        -- 切目标下一帧复查新目标的晚到状态；留存已经在事件边读过自身。
        -- 合并进来的独立状态或换装事件仍保留双侧补采。
        if edges.aura or edges.target then
            F:Refresh("event_batch", true, not edges.aura)
        end
        -- 刷新会同步通知监听者。释放、重开或再次切换目标后，由新任务处理对应事实。
        if not RefreshIsCurrent(epoch, generation) then return true end
        local settings = Settings()
        local targetDue = edges.target and F.pvpMetrics.targetInvalidations == targetRevision
        if edges.equipment and LaneNeeds("equipment", settings) then
            F:EquipmentTick(true, targetDue and "target" or nil)
        elseif targetDue then
            RefreshTargetGearScore()
        end
        if targetDue and TargetRefreshIsCurrent(epoch, generation, targetRevision) then
            targetKindCache.kind, targetKindCache.at = nil, 0
            if LaneNeeds("distance", settings) then F:DistanceTick() end
            if not TargetRefreshIsCurrent(epoch, generation, targetRevision) then return true end
            if LaneNeeds("metadata", settings) then F:MetadataTick("target") end
            if not TargetRefreshIsCurrent(epoch, generation, targetRevision) then return true end
            if LaneNeeds("cast", settings) then F:CastTick("target") end
        end
        return true
    end, self, "P1", 2)
    if ok == true and type(S.Scheduler.SetTaskModule) == "function" then S.Scheduler:SetTaskModule(self.eventTaskName, self.Id, true) end
    return ok == true, ok == true and nil or "状态显示事件合并任务创建失败"
end

function F:_StartEvents()
    if self.eventSubscribed == true then return true end
    if S.Events == nil or type(S.Events.SubscribeOptional) ~= "function" then return true end
    local any = false
    if S.Events:SubscribeOptional("BUFF_UPDATE", self, function()
        F.eventEdges = (tonumber(F.eventEdges) or 0) + 1
        -- 留存期间在事件边立即读已暴露的事实，不能延迟120ms直到短状态消失。
        -- forceRefresh 仅绕过共享Aura本次缓存，不遍历静态库；无消费者/关闭时不读Native。
        if ManagementRetaining() and F.enabled and (F.consumerCount or 0)>0 then
            return F:Refresh("capture_buff_update",true)
        end
        return F:_QueueEventRefresh("buff_update", 120)
    end) == true then any = true end
    if S.Events:SubscribeOptional("DEBUFF_UPDATE", self, function()
        F.eventEdges = (tonumber(F.eventEdges) or 0) + 1
        -- 留存期间在事件边立即读已暴露的事实，不能延迟120ms直到短状态消失。
        -- forceRefresh 仅绕过共享Aura本次缓存，不遍历静态库；无消费者/关闭时不读Native。
        if ManagementRetaining() and F.enabled and (F.consumerCount or 0)>0 then
            return F:Refresh("capture_debuff_update",true)
        end
        return F:_QueueEventRefresh("debuff_update", 120)
    end) == true then any = true end
    if S.Events:SubscribeOptional("TARGET_CHANGED", self, function()
        -- 事件边立即撤掉前一目标类型/职业，延迟采样尚未执行时不能短暂贴到新目标。
        -- 失效必须覆盖整份身份快照；只清职业/类型仍会把旧Buff、装分、读条贴到新目标。
        F.laneData.target, F.projections.target, F.coverage.target = {}, {}, {}
        auraHudState.target = nil
        F.targetInvalidated = true
        F.pvpMetrics.targetInvalidations = F.pvpMetrics.targetInvalidations + 1
        targetKindCache.kind, targetKindCache.at = nil, 0
        Publish("v3.buff_display.plates.updated", "target_identity_invalidated")
        -- 名字读取只发生一次事件边；先清旧 target lane，再绑定新目标备注，绝不等 50ms/1s 轮询。
        if type(F.RefreshTargetAliasIdentity) == "function" then F:RefreshTargetAliasIdentity("target_changed_alias") end
        F.eventEdges = (tonumber(F.eventEdges) or 0) + 1
        -- 留存期间在事件边立即读已暴露的事实，不能延迟120ms直到短状态消失。
        -- forceRefresh 仅绕过共享Aura本次缓存，不遍历静态库；无消费者/关闭时不读Native。
        if ManagementRetaining() and F.enabled and (F.consumerCount or 0)>0 then
            F:Refresh("capture_target_changed",true)
        end
        return F:_QueueEventRefresh("target_changed", 80)
    end) == true then any = true end
    -- PvP 武器/滑翔翼切换优先走事件；200ms 装备轮询为漏事件兜底。
    if S.Events:SubscribeOptional("UNIT_EQUIPMENT_CHANGED", self, function()
        F.eventEdges = (tonumber(F.eventEdges) or 0) + 1
        return F:_QueueEventRefresh("equipment_changed", 60)
    end) == true then any = true end
    -- 显示设置变化时重新计算通道门槛。内部监听共用一个 owner，先清理陈旧 Generation 监听，再同时注册设置与冷却桥接。
    if type(S.Events.SubscribeInternal) == "function" then
        S.Events:UnsubscribeInternalOwner(self)
        S.Events:SubscribeInternal("v3.buff_display.settings", self, function()
            self.trackedIndex = self:BuildTrackedIndex(Settings())
            return self:ReconcileLanes()
        end)
        -- 同一轮冷却变化全部写入后立即复制一次活动行，首读、到期均在本次回调中可见。
        S.Events:SubscribeInternal("v3.cooldown.snapshot.updated", self, function()
            if F.cooldownHeld == true and F.enabled == true and (tonumber(F.consumerCount) or 0) > 0 then return F:CooldownTick("cooldown_service") end
            return true
        end)
        any = true
    end
    self.eventSubscribed = any
    return true
end

function F:_StopEvents()
    -- 已退订的旧闭包不能写入重开后的Feature；清掉未执行失效，不保留第二个调度器。
    self.eventEpoch = self.eventEpoch + 1
    self.pendingEdges, self.pendingSince, self.pendingDue = {}, nil, nil
    auraHudState, auraHudSettingsRevision = {}, nil
    if S.Events ~= nil and type(S.Events.UnsubscribeOwner) == "function" then S.Events:UnsubscribeOwner(self) end
    if S.Events ~= nil and type(S.Events.UnsubscribeInternalOwner) == "function" then S.Events:UnsubscribeInternalOwner(self) end
    if S.Scheduler ~= nil and type(S.Scheduler.RemoveTask) == "function" then S.Scheduler:RemoveTask(self.eventTaskName) end
    self.eventSubscribed = false
    return true
end

function F:ReconcileDemand(before, after)
    local beforeCount, afterCount = tonumber(before and before.count) or 0, tonumber(after and after.count) or 0
    if beforeCount <= 0 and afterCount > 0 then
        local ok, err = self:_AcquireAura()
        if ok ~= true then return false, err end
        ok, err = self:_StartTask()
        if ok ~= true then self:_ReleaseAura(); return false, err end
        self:_StartEvents()
        -- Consumer 启动时可能游戏里已经有目标而不会再收到 TARGET_CHANGED；只补读一次名字/别名。
        if type(self.RefreshTargetAliasIdentity) == "function" then self:RefreshTargetAliasIdentity("consumer_start_alias") end
        local laneOk, laneErr = self:ReconcileLanes()
        if laneOk ~= true then
            self:_StopEvents()
            for laneKey in pairs(self.lanes) do SetLaneActive(laneKey, false, nil) end
            self:_ReleaseCooldowns()
            self:_ReleaseCasting()
            self:_ReleaseAura()
            return false, laneErr
        end
    elseif beforeCount > 0 and afterCount <= 0 then
        self:_StopEvents()
        for laneKey in pairs(self.lanes) do SetLaneActive(laneKey, false, nil) end
        local cooldownOk, cooldownErr = self:_ReleaseCooldowns()
        local castOk, castErr = self:_ReleaseCasting()
        local auraOk, auraErr = self:_ReleaseAura()
        if cooldownOk ~= true then return false, cooldownErr end
        if castOk ~= true then return false, castErr end
        if auraOk ~= true then return false, auraErr end
        self.projections = { player = {}, target = {} }
        self.coverage = { player = {}, target = {} }
        self.laneData = { player = {}, target = {} }
        if type(self.ClearFrozenRows)=="function" then self:ClearFrozenRows() end
        if type(self.SetManagementListFrozen)=="function" then self:SetManagementListFrozen(false) end -- 最后一个事实消费者退出后，丢弃会话列表快照。
    end
    return true
end

if S.Demand == nil or type(S.Demand.Create) ~= "function" then error("Demand unavailable for BuffDisplay") end
local demand, demandErr = S.Demand:Create({
    id = "feature:" .. F.Id, owner = F, projectionOwner = F,
    projectionConsumersField = "consumers", projectionCountField = "consumerCount",
    reconcile = function(_, before, after) return F:ReconcileDemand(before, after) end,
    quiesce = function()
        F:_StopEvents()
        for laneKey in pairs(F.lanes) do SetLaneActive(laneKey, false, nil) end
        F:_ReleaseCooldowns()
        F:_ReleaseCasting()
        F:_ReleaseAura()
        F.laneData = { player = {}, target = {} }
        if type(F.ClearFrozenRows)=="function" then F:ClearFrozenRows() end
        if type(F.SetManagementListFrozen)=="function" then F:SetManagementListFrozen(false) end
        return true
    end,
})
if demand == nil then error(demandErr) end
F.Demand = demand

function F:Initialize()
    local ok, err = self:EnsureStoreLoaded()
    if ok ~= true then return false, err end
    -- 别名是可选 Presentation 数据域：损坏/写保护不能拖垮整个状态显示，只记录并禁用该子能力。
    if type(self.EnsureTargetAliasStoreLoaded) == "function" then
        local aliasOk, aliasErr = self:EnsureTargetAliasStoreLoaded()
        if aliasOk ~= true and S.DiagnosticsManager ~= nil and type(S.DiagnosticsManager.Warn) == "function" then
            S.DiagnosticsManager:Warn("buff_display_v3", "TARGET_ALIAS_STORE_UNAVAILABLE", "目标自定义名字存档不可用，状态显示本体继续运行", { error = tostring(aliasErr or "unknown") })
        end
    end
    local aura = Aura()
    if not CanReadAura(aura) then
        return false, "AuraObservationV3 unavailable"
    end
    local classification = Classification()
    if type(classification) ~= "table" or type(classification.ClassifyEntry) ~= "function" then
        return false, "StatusClassificationV3 unavailable"
    end
    local projection = Projection()
    if type(projection) ~= "table" or type(projection.ProjectUnit) ~= "function" then
        return false, "ScreenProjectionV3 unavailable"
    end
    if type(self.ProjectStatusMap) ~= "function" or type(self.ProjectPlates) ~= "function" then
        return false, "状态显示投影模块未完整加载"
    end
    self.trackedIndex = self:BuildTrackedIndex(Settings())
    return true
end

function F:AcquireConsumer(token)
    if self.enabled ~= true then return false, "状态显示功能未启用" end
    return self.Demand:Acquire(token, {}, "buff_display_consumer")
end
function F:ReleaseConsumer(token) return self.Demand:Release(token, "buff_display_consumer") end
function F:Enable() self.enabled = true; return true end
function F:Disable(reason)
    if self.enabled ~= true then return true end
    local ok, err = self.Demand:Clear(reason or "feature_disable")
    if ok ~= true then return false, err end
    self.enabled = false
    if type(self.SetManagementListFrozen)=="function" then self:SetManagementListFrozen(false) end -- 无 Consumer 的关闭路径也必须清掉列表冻结。
    return true
end
function F:GetHealth()
    local aura = Aura()
    local ah = type(aura) == "table" and type(aura.GetHealth) == "function" and aura:GetHealth() or {}
    local activeLanes = {}
    for laneKey, lane in pairs(self.lanes) do if lane.active == true then activeLanes[#activeLanes + 1] = laneKey end end
    table.sort(activeLanes)
    -- 公开有界诊断，不把目录/冻结行写入 Store；未接入 Native 的 CD 不报告为可用。
    return { schemaVersion=self.SchemaVersion, management=type(self.GetManagementHealth)=="function" and self:GetManagementHealth() or nil,
        ok = self.enabled == true, consumers = self.consumerCount, auraHeld = self.auraHeld == true, castingHeld = self.castingHeld == true, cooldownHeld = self.cooldownHeld == true,
        revision = self.revision, player = self.coverage.player, target = self.coverage.target,
        eventSubscribed = self.eventSubscribed == true, eventEdges = tonumber(self.eventEdges) or 0,
        eventRefreshPending = S.Scheduler ~= nil and S.Scheduler.tasks and S.Scheduler.tasks[self.eventTaskName] ~= nil,
        observationContractVersion = 2,
        pvp = { patch=self.PvpPatch, queued=self.pvpMetrics.queued, merged=self.pvpMetrics.merged,
            drained=self.pvpMetrics.drained, maxQueueAgeMs=self.pvpMetrics.maxQueueAgeMs,
            pendingAgeMs=self.pendingSince and math.max(0,(S.NowMs and S.NowMs() or 0)-self.pendingSince) or 0,
            positionTicks=self.pvpMetrics.positionTicks, equipmentTicks=self.pvpMetrics.equipmentTicks,
            lastEquipmentAt=self.pvpMetrics.lastEquipmentAt, lastAuraAt=self.pvpMetrics.lastAuraAt,
            targetInvalidations=self.pvpMetrics.targetInvalidations, equipmentBackstopMs=200, eventWindowMs=50 },
        equipmentDiagnostics = S.Utils ~= nil and type(S.Utils.DeepCopy) == "function" and S.Utils.DeepCopy(F.EquipmentDiagnostics) or F.EquipmentDiagnostics,
        -- 仅在用户显式取健康快照时读取
        -- 当前 layout gate 与 lane 缓存，不新增 Native 调用，也不进入 200ms equipment 热路径。
        -- 这样若实机仍缺远程图标，可以立即区分“用户关闭 ranged”与“槽18读取为空”。
        equipmentState = {
            mainHandEnabled = ComponentEnabled("mainHand", "player"),
            offHandEnabled = ComponentEnabled("offHand", "player"),
            rangedEnabled = ComponentEnabled("ranged", "player"),
            wingsEnabled = ComponentEnabled("wings", "player"),
            mainHandPresent = type(self.laneData.player and self.laneData.player.mainHand) == "table",
            offHandPresent = type(self.laneData.player and self.laneData.player.offHand) == "table",
            rangedPresent = type(self.laneData.player and self.laneData.player.ranged) == "table",
            wingsPresent = type(self.laneData.player and self.laneData.player.wings) == "table",
        },
        -- 这里只暴露已经加载的别名 Store 与 lane 缓存，
        -- 不读取 UnitName、不遍历别名表、不触发持久化，因此模块诊断不会把冷路径变成 Native/Store 热路径。
        targetAlias = {
            storeLoaded = self.TargetAliasStoreLoaded == true,
            enabled = type(self.TargetAliasState) ~= "table" or self.TargetAliasState.enabled ~= false,
            count = type(self.TargetAliasState) == "table" and #(self.TargetAliasState.entries or {}) or 0,
            currentName = self.laneData.target and self.laneData.target.targetName or nil,
            currentAlias = self.laneData.target and self.laneData.target.targetAlias or nil,
            error = self.TargetAliasStoreError,
        },
        activeLanes = activeLanes,
        -- 显式诊断只读已加载布局；便于区分隐藏偏好、总开关与当前无数据，不触发 Native。
        hudVisibility = { contractVersion=self.ScopedHudVisibilityContractVersion,
            headEnabled=Settings().headEnabled~=false,headPlayer=Settings().headPlayer~=false,headTarget=Settings().headTarget~=false,
            player=self:GetHudVisibilityProjection("player"),target=self:GetHudVisibilityProjection("target") },
        auraConsumers = tonumber(ah.consumers) or 0, taskActive = S.Scheduler ~= nil and S.Scheduler.tasks and S.Scheduler.tasks[self.taskName] ~= nil }
end

function F:GetWidgetVisible() return self.State and self.State.widgetVisible == true end
function F:GetWidgetWindowState()
    local value = self.State and self.State.widgetWindow or nil
    local floating = S.RSUI and S.RSUI.FloatingSurface or nil
    local policy = { defaultWidth = 430, defaultHeight = 300, minWidth = 180, minHeight = 100,
        defaultOverallOpacity = 0.94, defaultBackgroundOpacity = 1.0, defaultTextOpacity = 1.0 }
    if type(floating) == "table" and type(floating.NormalizeState) == "function" then
        return S.Utils.DeepCopy(floating:NormalizeState(value, policy))
    end
    return S.Utils.DeepCopy(value)
end
function F:SetWidgetWindowState(value, reason)
    if type(value) ~= "table" or type(self.State) ~= "table" then return false, "buff display widget window state unavailable" end
    -- FloatingSurface 在 setState() 后第二个回调中持久化；这里预检保证该回调不是冷 Store 的首次操作，避免先修改后加载造成状态丢失。
    if S.Persistence ~= nil and type(S.Persistence.PrepareWrite) == "function" then
        -- 窗口动作只准备 SettingsStoreId；旧主 Store 的大追踪数组存在 RU 截断实证。fallback 仅兼容部分覆盖旧文件。
        local prepared, prepareErr = S.Persistence:PrepareWrite(self.SettingsStoreId or self.StoreId)
        if prepared ~= true then return false, prepareErr or "状态显示悬浮窗配置尚未安全读取" end
    end
    local floating = S.RSUI and S.RSUI.FloatingSurface or nil
    local policy = { defaultWidth = 430, defaultHeight = 300, minWidth = 180, minHeight = 100,
        defaultOverallOpacity = 0.94, defaultBackgroundOpacity = 1.0, defaultTextOpacity = 1.0 }
    self.State.widgetWindow = type(floating) == "table" and type(floating.NormalizeState) == "function"
        and floating:NormalizeState(value, policy) or S.Utils.DeepCopy(value)
    return true
end
function F:SetWidgetVisible(value, reason)
    if self.State == nil then return false, "状态显示设置不可用" end
    local ok, err = self:MutateStore(function()
        self.State.widgetVisible = value == true
        return true
    end, 250, "widget_" .. tostring(reason or "visibility"))
    if ok ~= true then return false, err or "状态显示显隐保存失败" end
    return true
end

-- 导入/导出：解析纯追踪 ID 文本，允许逗号、分号和空白分隔；非法条目不影响其余有效条目。
function F:ParseTrackedText(text)
    text = tostring(text or "")
    local ids, seen, errors, duplicates = {}, {}, {}, 0
    for _, raw in ipairs(SplitLines(text)) do
        local comment = string.find(raw, "#", 1, true)
        local line = comment ~= nil and string.sub(raw, 1, comment - 1) or raw
        for token in line:gmatch("[^,%s;]+") do
            local id = tonumber(token)
            if id == nil or id ~= math.floor(id) or id <= 0 then
                errors[#errors + 1] = "无效 ID：" .. tostring(token)
            elseif seen[id] == true then
                duplicates = duplicates + 1
            else
                seen[id] = true
                ids[#ids + 1] = id
            end
        end
    end
    table.sort(ids)
    return { ids = ids, errors = errors, duplicates = duplicates }
end

-- 快速导入追踪 ID：category 为 buff/debuff/auto；merge 保留已有 ID，overwrite 替换对应分类。
function F:ImportTrackedIds(text, category, mode)
    local parsed = self:ParseTrackedText(text)
    if type(parsed) ~= "table" then return false, "追踪 ID 解析失败" end
    if #parsed.ids == 0 then
        local suffix = #parsed.errors > 0 and ("；非法 " .. tostring(#parsed.errors) .. " 项") or ""
        return false, "没有可导入的 Buff ID" .. suffix
    end
    category = (category == "buff" or category == "debuff" or category == "auto") and category or "auto"
    -- 快速导入只改 scoped tracking，须写 inactive player/target/meta 并回读，再提交 manifest。
    -- 显式分类使同 scope Auto 退让；旧无 scope 输入仍应用双方。失败恢复内存并保留旧 manifest，不能改存主 Store。
    local marked, markErr = self:MutateTrackingStore(function()
        local settings = self.State.settings
        for _, scope in ipairs({ "player", "target" }) do
            local scoped = settings.tracked[scope]
            local existing = mode == "overwrite" and {} or S.Utils.DeepCopy(scoped[category] or {})
            local seen = {}; for _, id in ipairs(existing) do seen[id] = true end
            for _, id in ipairs(parsed.ids) do
                if seen[id] ~= true then
                    if #existing >= 1024 then return false, "该追踪通道最多 1024 个状态" end
                    seen[id] = true; existing[#existing + 1] = id
                end
                if category ~= "auto" then
                    -- schema8 规则：显式 Buff/Debuff 比 Auto 强；全局快速导入仍保持旧语义“双方”。
                    local auto = {}; for _, old in ipairs(scoped.auto or {}) do if old ~= id then auto[#auto + 1] = old end end
                    scoped.auto = auto
                end
            end
            table.sort(existing); scoped[category] = existing
        end
        return true
    end, "import_tracked")
    if marked ~= true then return false, markErr or "追踪 ID 导入保存失败" end
    local settings = self.State.settings
    self.trackedIndex = self:BuildTrackedIndex(settings)
    self:SyncTrackedProjectionFlags()
    Publish("v3.buff_display.settings", "tracked")
    local details = { "有效 " .. tostring(#parsed.ids) }
    if (tonumber(parsed.duplicates) or 0) > 0 then details[#details + 1] = "重复 " .. tostring(parsed.duplicates) end
    if #parsed.errors > 0 then details[#details + 1] = "非法 " .. tostring(#parsed.errors) end
    return true, "导入完成：" .. table.concat(details, " · ")
end

-- 完整导出包含 schema 版本、tracked、components、classification 和 policy。
function F:ExportAll()
    local settings = Settings()
    return {
        format = "replicatedsuite.buff_display",
        schemaVersion = self.SchemaVersion or 5,
        tracked = S.Utils.DeepCopy(settings.tracked or { buff = {}, debuff = {} }),
        components = S.Utils.DeepCopy(settings.components or {}),
        -- components 保留旧 player 导出形状；hud 补齐 player 与 target 的完整视觉快照。只读副本，不动运行缓存。
        hud = type(self.GetHudCalibrationSnapshot) == "function" and self:GetHudCalibrationSnapshot() or nil,
        classification = S.Utils.DeepCopy(settings.classification or {}),
        settings = {
            showBuffs = settings.showBuffs ~= false, showDebuffs = settings.showDebuffs ~= false,
            showHidden = settings.showHidden == true, freezeEnabled = settings.freezeEnabled == true,
            playerRows = settings.playerRows, targetRows = settings.targetRows,
            refreshMs = settings.refreshMs, headEnabled = settings.headEnabled ~= false,
            headShowAll = settings.headShowAll == true,
            headPlayer = settings.headPlayer ~= false, headTarget = settings.headTarget ~= false,
            headRefreshMs = settings.headRefreshMs,
            headShowStacks = settings.headShowStacks ~= false, headShowTime = settings.headShowTime ~= false,
        },
    }
end

-- 多行编辑框使用逐行序列化。
function F:SerializeExport(data)
    data = type(data) == "table" and data or {}
    local lines = {
        "# ReplicatedSuite 状态显示导出",
        "VERSION=" .. tostring(data.schemaVersion or self.SchemaVersion or 5),
        "FORMAT=" .. tostring(data.format or "replicatedsuite.buff_display"),
    }
    for _, category in ipairs({ "buff", "debuff" }) do
        local ids = type(data.tracked) == "table" and type(data.tracked[category]) == "table" and data.tracked[category] or {}
        if #ids > 0 then lines[#lines + 1] = string.upper(category) .. "=" .. table.concat(ids, ",") end
    end
    local classification = type(data.classification) == "table" and data.classification or {}
    for id, category in pairs(classification) do lines[#lines + 1] = "CLASSIFICATION=" .. tostring(id) .. ":" .. tostring(category) end
    for _, key in ipairs(COMPONENT_KEYS) do
        local component = type(data.components) == "table" and data.components[key] or nil
        if type(component) == "table" then
            lines[#lines + 1] = "COMPONENT=" .. key .. ":enabled:" .. (component.enabled ~= false and "1" or "0")
            lines[#lines + 1] = "COMPONENT=" .. key .. ":x:" .. tostring(component.x or 0)
            lines[#lines + 1] = "COMPONENT=" .. key .. ":y:" .. tostring(component.y or 0)
            lines[#lines + 1] = "COMPONENT=" .. key .. ":size:" .. tostring(component.size or 0)
            lines[#lines + 1] = "COMPONENT=" .. key .. ":fontSize:" .. tostring(component.fontSize or 0)
            lines[#lines + 1] = "COMPONENT=" .. key .. ":alpha:" .. tostring(component.alpha or 1)
            -- 组件专用几何也必须序列化；完整导出/导入应保留 UI 暴露的行容量、间距、施法条宽度和文字设置。
            if key == "buffs" or key == "debuffs" or key == "cooldowns" then
                lines[#lines + 1] = "COMPONENT=" .. key .. ":spacing:" .. tostring(component.spacing or 2)
                lines[#lines + 1] = "COMPONENT=" .. key .. ":maxPerRow:" .. tostring(component.maxPerRow or 8)
                lines[#lines + 1] = "COMPONENT=" .. key .. ":maxRows:" .. tostring(component.maxRows or 2)
            elseif key == "castBar" then
                lines[#lines + 1] = "COMPONENT=" .. key .. ":width:" .. tostring(component.width or 120)
                lines[#lines + 1] = "COMPONENT=" .. key .. ":showText:" .. (component.showText ~= false and "1" or "0")
            end
        end
    end
    -- HUD 配置扩展追加到旧行格式；旧版忽略未知记录并仍读 COMPONENT/SETTING，新版保留 player 的 plate/info/scale 和完整 target 配置。
    local hud = type(data.hud) == "table" and data.hud or {}
    local function AppendBool(value) return value == true and "1" or "0" end
    local function AppendHudProfile(scope, profile, includeComponents)
        if type(profile) ~= "table" then return end
        lines[#lines + 1] = "HUDSCALE=" .. scope .. ":" .. tostring(profile.plateScale or 1)
        local plate = type(profile.plate) == "table" and profile.plate or {}
        for _, field in ipairs({ "enabled", "width", "height", "x", "y", "opacity", "showName" }) do
            if plate[field] ~= nil then
                local value = (field == "enabled" or field == "showName") and AppendBool(plate[field]) or tostring(plate[field])
                lines[#lines + 1] = "HUDPLATE=" .. scope .. ":" .. field .. ":" .. value
            end
        end
        local info = type(profile.info) == "table" and profile.info or {}
        for _, field in ipairs({ "enabled", "x", "y", "fontSize", "showClass", "showGear", "showDistance" }) do
            if info[field] ~= nil then
                local isBool = field == "enabled" or field == "showClass" or field == "showGear" or field == "showDistance"
                lines[#lines + 1] = "HUDINFO=" .. scope .. ":" .. field .. ":" .. (isBool and AppendBool(info[field]) or tostring(info[field]))
            end
        end
        if includeComponents == true then
            local profileComponents = type(profile.components) == "table" and profile.components or {}
            for _, key in ipairs(COMPONENT_KEYS) do
                local component = profileComponents[key]
                if type(component) == "table" then
                    for _, field in ipairs({ "enabled", "x", "y", "size", "fontSize", "alpha", "spacing", "maxPerRow", "maxRows", "width", "showText" }) do
                        if component[field] ~= nil then
                            local value = (field == "enabled" or field == "showText") and AppendBool(component[field]) or tostring(component[field])
                            lines[#lines + 1] = "HUDCOMPONENT=" .. scope .. ":" .. key .. ":" .. field .. ":" .. value
                        end
                    end
                end
            end
        end
    end
    AppendHudProfile("player", hud.player, false)
    AppendHudProfile("target", hud.target, true)

    local policy = type(data.settings) == "table" and data.settings or {}
    for _, key in ipairs({ "refreshMs", "headRefreshMs", "playerRows", "targetRows", "showBuffs", "showDebuffs", "showHidden", "freezeEnabled", "headEnabled", "headShowAll", "headPlayer", "headTarget", "headShowStacks", "headShowTime" }) do
        if policy[key] ~= nil then lines[#lines + 1] = "SETTING=" .. key .. ":" .. tostring(policy[key]) end
    end
    return table.concat(lines, "\n")
end

-- 解析完整导出文本，返回 { data = table, errors = {line:n msg}, warnings = {...} }。
function F:ParseImportText(text)
    text = tostring(text or "")
    local data = { tracked = { buff = {}, debuff = {} }, components = {}, hud = {}, classification = {}, settings = {}, schemaVersion = 5 }
    local errors, warnings = {}, {}
    local seenTracked = {}
    for index, raw in ipairs(SplitLines(text)) do
        local line = raw:gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" and line:sub(1, 1) ~= "#" then
            local eq = string.find(line, "=", 1, true)
            if eq == nil then errors[#errors + 1] = "第 " .. tostring(index) .. " 行缺少 =： " .. tostring(raw); else
                local key, value = string.sub(line, 1, eq - 1), string.sub(line, eq + 1)
                key = key:gsub("%s+", ""):upper()
                value = value:gsub("%s+", "")
                if key == "VERSION" then
                    local version = tonumber(value)
                    if version ~= nil then data.schemaVersion = math.floor(version) end
                elseif key == "BUFF" or key == "DEBUFF" then
                    local bucket = key == "DEBUFF" and "debuff" or "buff"
                    for token in value:gmatch("[^,;]+") do
                        token = token:gsub("%s+", "")
                        local id = tonumber(token)
                        if id ~= nil and id == math.floor(id) and id > 0 then
                            if seenTracked[id] ~= true then
                                seenTracked[id] = true
                                if #data.tracked[bucket] < 1024 then data.tracked[bucket][#data.tracked[bucket] + 1] = id
                                else warnings[#warnings + 1] = "第 " .. tostring(index) .. " 行：单类最多 1024 个，已截断" end
                            end
                        else
                            errors[#errors + 1] = "第 " .. tostring(index) .. " 行：无效 ID " .. tostring(token)
                        end
                    end
                elseif key == "CLASSIFICATION" then
                    local colon = string.find(value, ":", 1, true)
                    if colon == nil then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：分类格式应为 id:buff|debuff" else
                        local id = tonumber(string.sub(value, 1, colon - 1))
                        local category = string.sub(value, colon + 1):lower()
                        if id ~= nil and id > 0 and (category == "buff" or category == "debuff") then
                            data.classification[id] = category
                        else
                            errors[#errors + 1] = "第 " .. tostring(index) .. " 行：无效分类 " .. tostring(value)
                        end
                    end
                elseif key == "COMPONENT" then
                    local parts = {}
                    for part in value:gmatch("[^:]+") do parts[#parts + 1] = part end
                    if #parts < 3 then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：组件格式应为 key:field:value" else
                        local componentKey, field, rawValue = parts[1], parts[2], parts[3]
                        local known = false
                        for _, ck in ipairs(COMPONENT_KEYS) do if ck == componentKey then known = true break end end
                        if not known then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：未知组件 " .. tostring(componentKey) else
                            local component = data.components[componentKey] or {}
                            if field == "enabled" or field == "showText" then component[field] = rawValue == "1" or rawValue == "true"
                            elseif field == "x" or field == "y" or field == "size" or field == "fontSize"
                                or field == "spacing" or field == "maxPerRow" or field == "maxRows" or field == "width" then
                                local n = tonumber(rawValue)
                                if n == nil then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：无效数值 " .. tostring(rawValue)
                                else component[field] = math.floor(n) end
                            elseif field == "alpha" then
                                local n = tonumber(rawValue)
                                if n == nil then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：无效透明度 " .. tostring(rawValue)
                                else component[field] = n end
                            else errors[#errors + 1] = "第 " .. tostring(index) .. " 行：未知组件字段 " .. tostring(field) end
                            data.components[componentKey] = component
                        end
                    end
                elseif key == "HUDSCALE" then
                    local scope, rawValue = value:match("^([^:]+):(.+)$")
                    if scope ~= "player" and scope ~= "target" then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：HUD scope 必须是 player/target"
                    else
                        local n = tonumber(rawValue)
                        if n == nil then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：HUD 缩放无效"
                        else data.hud[scope] = data.hud[scope] or {}; data.hud[scope].plateScale = n end
                    end
                elseif key == "HUDPLATE" or key == "HUDINFO" then
                    local parts = {}; for part in value:gmatch("[^:]+") do parts[#parts + 1] = part end
                    if #parts < 3 then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：HUD profile 格式无效" else
                        local scope, field, rawValue = parts[1], parts[2], parts[3]
                        if scope ~= "player" and scope ~= "target" then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：HUD scope 必须是 player/target" else
                            local isPlate = key == "HUDPLATE"
                            local boolFields = isPlate and { enabled=true, showName=true } or { enabled=true, showClass=true, showGear=true, showDistance=true }
                            local numberFields = isPlate and { width=true, height=true, x=true, y=true, opacity=true } or { x=true, y=true, fontSize=true }
                            if boolFields[field] ~= true and numberFields[field] ~= true then
                                errors[#errors + 1] = "第 " .. tostring(index) .. " 行：未知 HUD 字段 " .. tostring(field)
                            else
                                local target = isPlate and "plate" or "info"
                                data.hud[scope] = data.hud[scope] or {}; data.hud[scope][target] = data.hud[scope][target] or {}
                                if boolFields[field] == true then data.hud[scope][target][field] = rawValue == "1" or rawValue == "true"
                                else
                                    local n = tonumber(rawValue)
                                    if n == nil then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：HUD 数值无效 " .. tostring(rawValue)
                                    else data.hud[scope][target][field] = n end
                                end
                            end
                        end
                    end
                elseif key == "HUDCOMPONENT" then
                    local parts = {}; for part in value:gmatch("[^:]+") do parts[#parts + 1] = part end
                    if #parts < 4 then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：HUDCOMPONENT 格式应为 scope:key:field:value" else
                        local scope, componentKey, field, rawValue = parts[1], parts[2], parts[3], parts[4]
                        local known = false; for _, ck in ipairs(COMPONENT_KEYS) do if ck == componentKey then known = true break end end
                        if (scope ~= "player" and scope ~= "target") or known ~= true then
                            errors[#errors + 1] = "第 " .. tostring(index) .. " 行：HUDCOMPONENT scope/组件无效"
                        else
                            local boolField = field == "enabled" or field == "showText"
                            local numberField = field == "x" or field == "y" or field == "size" or field == "fontSize" or field == "alpha"
                                or field == "spacing" or field == "maxPerRow" or field == "maxRows" or field == "width"
                            if not boolField and not numberField then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：未知 HUD 组件字段 " .. tostring(field) else
                                data.hud[scope] = data.hud[scope] or {}; data.hud[scope].components = data.hud[scope].components or {}
                                local component = data.hud[scope].components[componentKey] or {}
                                if boolField then component[field] = rawValue == "1" or rawValue == "true" else
                                    local n = tonumber(rawValue)
                                    if n == nil then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：HUD 组件数值无效 " .. tostring(rawValue) else component[field] = n end
                                end
                                data.hud[scope].components[componentKey] = component
                            end
                        end
                    end
                elseif key == "SETTING" then
                    local colon = string.find(value, ":", 1, true)
                    if colon == nil then errors[#errors + 1] = "第 " .. tostring(index) .. " 行：设置格式应为 key:value" else
                        data.settings[string.sub(value, 1, colon - 1)] = string.sub(value, colon + 1)
                    end
                else
                    warnings[#warnings + 1] = "第 " .. tostring(index) .. " 行：忽略未知条目 " .. tostring(key)
                end
            end
        end
    end
    table.sort(data.tracked.buff)
    table.sort(data.tracked.debuff)
    return { data = data, errors = errors, warnings = warnings }
end

-- 应用解析的完整导出：merge 仅补缺失追踪 ID，并应用显式提供的组件/分类；overwrite 全量替换追踪列表；提供的 policy 字段始终覆盖。
function F:ImportAll(data, mode)
    -- 容量/非法输入/跨桶冲突先整体拒绝，预览绝不调用 Native。
    -- Legacy HUD 字段仍走下方原有 ApplyRaw 链；所有选择与双 HUD 只提交一个 durable 事务。
    local prepared, prepareErr = self:PrepareTrackingImport(data, mode)
    if prepared == nil then return false, prepareErr end
    local nextClassification = nil
    -- ImportAll 跨 settings/layout/tracking，先写小 Store，最后以 tracking manifest 提交。
    -- 失败恢复内存并尽力回滚已写小 Store，不能把旧主 Store 当补偿路径。
    local marked, markErr = self:MutateCompositeStores(function()
        local settings = self.State.settings
        settings.tracked = S.Utils.DeepCopy(prepared.tracked)
        settings.trackedCooldowns = S.Utils.DeepCopy(prepared.trackedCooldowns)
        settings.classification = S.Utils.DeepCopy(prepared.classification)
        nextClassification = S.Utils.DeepCopy(prepared.classification)
        if type(data.components) == "table" then
            for _, key in ipairs({ "buffs", "debuffs", "distance", "class", "gearScore", "mainHand", "offHand", "ranged", "wings", "castBar", "cooldowns" }) do
                local component = data.components[key]
                if type(component) == "table" and next(component) ~= nil then
                    for field, value in pairs(component) do
                        -- 导入处于同一持久化事务内，组件写入在提交前只留于 Domain；禁止逐字段发布事件让消费者看到未提交预览。
                        local ok, err = self:ApplySettingRaw("components." .. key .. "." .. tostring(field), value)
                        if ok ~= true then return false, err end
                    end
                end
            end
        end
        -- 双 HUD 配置也必须在同一持久化事务内应用。上方旧 COMPONENT= 字段已更新 State，这里的基线快照先包含它们，再叠加配置专用 plate/info。
        if type(data.hud) == "table" and next(data.hud) ~= nil and type(self.ApplyHudCalibrationSnapshotRaw) == "function" then
            local currentHud = self:GetHudCalibrationSnapshot()
            local function OverlayProfile(base, patch)
                base = S.Utils.DeepCopy(type(base) == "table" and base or {})
                patch = type(patch) == "table" and patch or {}
                if patch.plateScale ~= nil then base.plateScale = patch.plateScale end
                for _, section in ipairs({ "plate", "info" }) do
                    if type(patch[section]) == "table" then
                        base[section] = type(base[section]) == "table" and base[section] or {}
                        for field, item in pairs(patch[section]) do base[section][field] = item end
                    end
                end
                if type(patch.components) == "table" then
                    base.components = type(base.components) == "table" and base.components or {}
                    for componentKey, componentPatch in pairs(patch.components) do
                        base.components[componentKey] = type(base.components[componentKey]) == "table" and base.components[componentKey] or {}
                        for field, item in pairs(type(componentPatch) == "table" and componentPatch or {}) do base.components[componentKey][field] = item end
                    end
                end
                return base
            end
            currentHud.player = OverlayProfile(currentHud.player, data.hud.player)
            currentHud.target = OverlayProfile(currentHud.target, data.hud.target)
            local hudOk, hudErr = self:ApplyHudCalibrationSnapshotRaw(currentHud)
            if hudOk ~= true then return false, hudErr or "HUD profile 导入失败" end
        end
        local policy = type(data.settings) == "table" and data.settings or {}
        for key, value in pairs(policy) do
            if key == "headIconSize" then
                local n = math.max(8, math.min(64, math.floor(tonumber(value) or 24)))
                local okA, errA = self:ApplySettingRaw("components.buffs.size", n); if okA ~= true then return false, errA end
                local okB, errB = self:ApplySettingRaw("components.debuffs.size", n); if okB ~= true then return false, errB end
            elseif key == "headMaxIcons" then
                local n = math.max(1, math.min(16, math.floor(tonumber(value) or 8)))
                local okA, errA = self:ApplySettingRaw("components.buffs.maxPerRow", n); if okA ~= true then return false, errA end
                local okB, errB = self:ApplySettingRaw("components.debuffs.maxPerRow", n); if okB ~= true then return false, errB end
            else
                local normalized = value
                if key == "showBuffs" or key == "showDebuffs" or key == "showHidden"
                    or key == "freezeEnabled" or key == "headEnabled" or key == "headShowAll"
                    or key == "headPlayer" or key == "headTarget" or key == "headShowStacks"
                    or key == "headShowTime" then
                    local raw = tostring(value):lower()
                    normalized = raw == "1" or raw == "true"
                end
                local ok, err = self:ApplySettingRaw(key, normalized)
                if ok ~= true and tostring(err or ""):find("unknown buff display setting", 1, true) == nil then return false, err end
            end
        end
        return true
    end, "import_all")
    if marked ~= true then return false, markErr or "完整导入保存失败" end

    local classification = Classification()
    if nextClassification ~= nil and classification ~= nil and type(classification.ApplyOverrides) == "function" then
        classification:ApplyOverrides(nextClassification)
    end
    local settings = self.State.settings
    self.trackedIndex = self:BuildTrackedIndex(settings)
    self:SyncTrackedProjectionFlags()
    self:ReconcileLanes()
    Publish("v3.buff_display.settings", "import")
    return true, "完整导入成功"
end

F.Commands = {
    Refresh = function(_, reason) return F:Refresh(reason or "buff_display_command") end,
    -- 真实字段一次性探测：输出玩家首个 Buff 的原始 UnitBuff、UnitBuffTooltip、尾部返回值与 GetBuffTooltip 形态。只读、绕过缓存，通过当前 RU 客户端事实确认名称字段，禁止猜别名。
    ProbeAuraFields = function()
        if X2Unit == nil then return false, "X2Unit 不可用" end
        local function ShapeOf(value, limit)
            local t = type(value)
            if t == "table" then
                local keys = {}
                for k, v in pairs(value) do keys[#keys + 1] = tostring(k) .. ":" .. type(v) end
                table.sort(keys)
                return "{" .. table.concat(keys, ",") .. "}"
            end
            local s = tostring(value)
            if #s > (limit or 48) then s = string.sub(s, 1, limit or 48) .. "…" end
            return t .. "(" .. s .. ")"
        end
        local lines = {}
        local function SafeN(fn, ...)
            local rets = { pcall(fn, ...) }
            if rets[1] ~= true then return nil end
            return rets[2], rets[3], rets[4]
        end
        local okCount, count = pcall(function() return X2Unit:UnitBuffCount("player") end)
        lines[#lines + 1] = "BuffCount=" .. (okCount == true and tostring(count) or "ERR")
        if okCount ~= true or tonumber(count) == nil or tonumber(count) < 1 then
            return false, "自己身上没有可探测的 Buff，请先给自己上一个增益再点。"
        end
        local retA, retB, retC = SafeN(function(...) return X2Unit:UnitBuff(...) end, "player", 1)
        lines[#lines + 1] = "UnitBuff[1]=" .. ShapeOf(retA)
        if retB ~= nil or retC ~= nil then
            lines[#lines + 1] = "UnitBuff额外返回=" .. ShapeOf(retB) .. " , " .. ShapeOf(retC)
        end
        if type(X2Unit.UnitBuffTooltip) == "function" then
            local tA, tB = SafeN(function(...) return X2Unit:UnitBuffTooltip(...) end, "player", 1)
            lines[#lines + 1] = "Tooltip[1]=" .. ShapeOf(tA)
            if tB ~= nil then lines[#lines + 1] = "Tooltip额外=" .. ShapeOf(tB) end
        else
            lines[#lines + 1] = "Tooltip=函数不存在"
        end
        local id = nil
        if type(retA) == "table" then
            id = tonumber(retA.effectId or retA.effect_id or retA.buff_id or retA.buffId or retA.buffID or retA.id or retA.buffType)
        end
        if id ~= nil and X2Ability ~= nil and type(X2Ability.GetBuffTooltip) == "function" then
            local gA, gB = SafeN(function(...) return X2Ability:GetBuffTooltip(...) end, id, 0)
            lines[#lines + 1] = "GetBuffTooltip(" .. id .. ",0)=" .. ShapeOf(gA, 80)
            if gB ~= nil then lines[#lines + 1] = "GetBuff额外=" .. ShapeOf(gB) end
        else
            lines[#lines + 1] = "GetBuffTooltip=不可探测(id或函数缺失)"
        end
        for _, line in ipairs(lines) do
            if S.SafeChat ~= nil then S.SafeChat("[状态诊断] " .. line, "info", "buff_display") end
        end
        return true, table.concat(lines, " | ")
    end,
    -- 显式一次性对比 false/true tooltip 并读取一次 GetEquippedItemType，只记录证据，不改通道、缓存或存档。
    -- 聊天报告可复制，供诊断编辑器不可用时取证。
    ProbeEquipmentFields = function()
        local equipment = Global("X2Equipment")
        local api = Api()
        if equipment == nil or type(api) ~= "table" or type(api.CallCapability) ~= "function" then
            return false, "X2Equipment/API 不可用"
        end
        local slot = EQUIPMENT_SLOTS.ranged()
        if type(slot) ~= "number" then return false, "远程武器槽位常量不可用" end
        local function Short(value, max)
            local t = type(value)
            if t ~= "table" then
                local x = tostring(value)
                if #x > (max or 36) then x = x:sub(1, max or 36) .. "…" end
                return t .. "(" .. x .. ")"
            end
            local function Cut(v, n)
                v = tostring(v or "")
                return #v > n and (v:sub(1, n) .. "…") or v
            end
            local name = tostring(value.name or value.itemName or "")
            local iconField = value.icon ~= nil and "icon" or (value.iconPath ~= nil and "iconPath" or (value.path ~= nil and "path" or "-"))
            local keys = {}
            for k in pairs(value) do if #keys < 5 then keys[#keys + 1] = tostring(k) end end
            table.sort(keys)
            return "T(n=" .. (name ~= "" and Cut(name, 16) or "-") .. ",if=" .. iconField
                .. ",k=" .. Cut(table.concat(keys, "/"), 42) .. ")"
        end
        local okType, itemType, typeErr = api:CallCapability("X2Equipment:GetEquippedItemType", equipment, "GetEquippedItemType", slot)
        local okFalse, falseTooltip, falseErr = api:CallCapability("X2Equipment:GetEquippedItemTooltipInfo", equipment,
            "GetEquippedItemTooltipInfo", slot, false) -- targetEquippedItem=false：生产/自身路径证据。
        local okTrue, trueTooltip, trueErr = api:CallCapability("X2Equipment:GetEquippedItemTooltipInfo", equipment,
            "GetEquippedItemTooltipInfo", slot, true) -- targetEquippedItem=true：仅作对比证据，禁止作为 HUD 权威。
        local lane = F.laneData and F.laneData.player and F.laneData.player.ranged or nil
        local enabled = ComponentEnabled("ranged", "player")
        local function Result(ok, value, err)
            if ok == true then return Short(value) end
            return "ERR(" .. tostring(err or "unknown") .. ")"
        end
        local text = "装备探测|rangedEnabled=" .. tostring(enabled == true)
            .. "|slot=" .. tostring(slot)
            .. "|lane=" .. (type(lane) == "table" and "present" or "empty")
            .. "|type=" .. Result(okType, itemType, typeErr)
            .. "|falseTooltip=" .. Result(okFalse, falseTooltip, falseErr)
            .. "|trueTooltip=" .. Result(okTrue, trueTooltip, trueErr)
        F.EquipmentDiagnostics.lastExplicitProbe = { text = text, slot = slot, rangedEnabled = enabled == true,
            lanePresent = type(lane) == "table", capturedAt = type(S.NowMs) == "function" and S.NowMs() or 0 }
        if S.SafeChat ~= nil then S.SafeChat("[状态诊断] " .. text, "info", "buff_display") end
        return true, text
    end,
    GetCurrentTargetAlias = function()
        return type(F.GetCurrentTargetAliasEditorSnapshot) == "function" and F:GetCurrentTargetAliasEditorSnapshot()
            or { available=false, targetAvailable=false, error="目标自定义名字接口不可用" }
    end,
    SaveCurrentTargetAlias = function(_, alias)
        if type(F.SaveCurrentTargetAlias) ~= "function" then return false, "目标自定义名字接口不可用" end
        return F:SaveCurrentTargetAlias(alias)
    end,
    RemoveCurrentTargetAlias = function()
        if type(F.RemoveCurrentTargetAlias) ~= "function" then return false, "目标自定义名字接口不可用" end
        return F:RemoveCurrentTargetAlias()
    end,
    SetTargetAliasDisplayEnabled = function(_, value)
        if type(F.SetCurrentTargetAliasDisplayEnabled) ~= "function" then return false, "目标自定义名字接口不可用" end
        return F:SetCurrentTargetAliasDisplayEnabled(value)
    end,
    GetDefaultTargetAliasHudConfig = function()
        return type(F.GetDefaultTargetAliasHudConfig) == "function" and F:GetDefaultTargetAliasHudConfig()
            or { enabled=true, x=0, y=-94, fontSize=12, alpha=1.0 }
    end,
    PersistTargetAliasHudCalibration = function(_, value, reason)
        if type(F.PersistTargetAliasHudCalibration) ~= "function" then return false, "目标自定义名字 HUD 校准接口不可用" end
        return F:PersistTargetAliasHudCalibration(value, reason)
    end,
    ResetLayoutSettings = function()
        if type(F.PersistResetLayoutSettings) ~= "function" then return false, "布局重置持久化入口不可用" end
        -- Reset 与“保存并退出”共用 HUD Layout 小 Store Authority。
        -- 禁止再次通过主 v3.buff_display durable-save，否则用户只改 HUD 也会重写 786 条追踪 ID。
        local marked, markErr = F:PersistResetLayoutSettings("reset_layout_settings")
        if marked ~= true then
            F:ReconcileLanes()
            F:RefreshScope("player")
            F:RefreshScope("target")
            return false, markErr or "布局重置保存失败"
        end
        F:ReconcileLanes()
        F:RefreshScope("player")
        F:RefreshScope("target")
        Publish("v3.buff_display.settings", "layout_reset")
        return true
    end,
    -- 保留兼容命令名，语义限定为布局重置，禁止旧 UI/调用方删除追踪和分类设置。
    ResetAllSettings = function()
        return F.Commands:ResetLayoutSettings()
    end,
    SetSetting = function(_, key, value)
        -- 兼容旧按钮命令，但不再写 freezeEnabled 到永久 Store。
        if key=="freezeEnabled" then
            if value==true then return F:CaptureManagementFreeze() end
            return F:ClearFrozenRows()
        end
        local ok,err=F:SetSettingValue(key,value)
        if ok==true then F:ReconcileLanes() end
        return ok,err
    end,
    -- 逐行基础开关和全通道取消只重新标记已采集的投影；
    -- 用户设置不是 Aura 变化，不在点击/失败/功能关闭时额外 Native 扫描。HUD 既有 lane 使用新 index。
    SetTrackedScope = function(_, id, scope, enabled)
        local ok, err = F:SetTrackedScope(id, scope, enabled)
        if ok == true then F.trackedIndex = F:BuildTrackedIndex(Settings()); F:SyncTrackedProjectionFlags() end
        return ok, err
    end,
    RemoveTrackedEffect = function(_, id)
        local ok, err = F:SetTrackedId(id, "auto", false)
        if ok == true then F.trackedIndex = F:BuildTrackedIndex(Settings()); F:SyncTrackedProjectionFlags() end
        return ok, err
    end,
    SetTrackedChannel = function(_, id, scope, category, enabled)
        -- 返回六通道 tracking 事务自己的 ok/err；不能混入旧 SetSetting 的 key/value 写入。刷新顺序保持在提交之后。
        local ok, err = F:SetTrackedChannel(id, scope, category, enabled)
        if ok == true then
            F.trackedIndex = F:BuildTrackedIndex(Settings())
            F:SyncTrackedProjectionFlags()
            F:RefreshScope("player")
            F:RefreshScope("target")
        end
        return ok, err
    end,
    SetTrackedId = function(_, id, category, enabled)
        local ok, err = F:SetTrackedId(id, category, enabled)
        if ok == true then
            -- 取消追踪只更新选择，不删除冻结的事实；用户可在同一快照再次追踪。
            F.trackedIndex = F:BuildTrackedIndex(Settings())
            F:SyncTrackedProjectionFlags()
            -- 重新刷新的是实时事实；冻结行保留，管理装饰层只更新其追踪标记。
            F:RefreshScope("player")
            F:RefreshScope("target")
        end
        return ok, err
    end,
    ClearAllTracking = function()
        local ok, err = F:ClearTrackedIds(nil, nil, true)
        if ok == true then
            -- 只更新已有事实上的选择标记；settings 事件负责重建 Demand，不为取消追踪重扫 Native。
            F.trackedIndex = F:BuildTrackedIndex(Settings())
            F:SyncTrackedProjectionFlags()
        end
        return ok, err
    end,
    ClearTrackedIds = function(_, category)
        local ok, err = F:ClearTrackedIds(category)
        if ok == true then
            F.trackedIndex = F:BuildTrackedIndex(Settings())
            F:SyncTrackedProjectionFlags()
            F:RefreshScope("player")
            F:RefreshScope("target")
        end
        return ok, err
    end,
    SetComponentField = function(_, componentKey, field, value)
        return F:SetComponentField(componentKey, field, value)
    end,
    GetLayoutSettingsSnapshot = function()
        return type(F.GetLayoutSettingsSnapshot) == "function" and F:GetLayoutSettingsSnapshot() or {}
    end,
    GetDefaultLayoutSettingsSnapshot = function()
        return type(F.GetDefaultLayoutSettingsSnapshot) == "function" and F:GetDefaultLayoutSettingsSnapshot() or {}
    end,
    GetHudCalibrationSnapshot = function()
        return type(F.GetHudCalibrationSnapshot) == "function" and F:GetHudCalibrationSnapshot() or { player={}, target={} }
    end,
    GetHudVisibilityProjection = function(_,scope) return F:GetHudVisibilityProjection(scope) end,
    SetHudVisibility = function(_,scope,key,value) return F:SetHudVisibility(scope,key,value) end,
    GetDefaultHudCalibrationSnapshot = function()
        return type(F.GetDefaultHudCalibrationSnapshot) == "function" and F:GetDefaultHudCalibrationSnapshot() or { player={}, target={} }
    end,
    PersistHudCalibrationSnapshot = function(_, snapshot, reason)
        if type(F.PersistHudCalibrationSnapshot) ~= "function" then return false, "HUD 校准持久化入口不可用" end
        return F:PersistHudCalibrationSnapshot(snapshot, reason)
    end,
    CanPersistLayoutSettings = function()
        if type(F.CanPersistLayoutSettings) ~= "function" then return false, "HUD 布局持久化入口不可用" end
        return F:CanPersistLayoutSettings()
    end,
    PersistLayoutSettingsSnapshot = function(_, snapshot, reason)
        if type(F.PersistLayoutSettingsSnapshot) ~= "function" then return false, "HUD 布局持久化入口不可用" end
        return F:PersistLayoutSettingsSnapshot(snapshot, reason)
    end,
    SetClassification = function(_, id, category)
        local ok, err = F:SetClassification(id, category)
        if ok == true then
            local classification = Classification()
            if classification ~= nil and type(classification.SetOverride) == "function" then classification:SetOverride(id, category) end
        end
        return ok, err
    end,
    ClearClassification = function(_, id)
        local ok, err = F:ClearClassification(id)
        if ok == true then
            local classification = Classification()
            if classification ~= nil and type(classification.ClearOverride) == "function" then classification:ClearOverride(id) end
        end
        return ok, err
    end,
    ApplySettingFromBinding = function(_, key, value) return F:ApplySettingFromBinding(key, value) end,
    MarkStoreDirty = function(_, delayMs, reason) return F:MarkStoreDirty(delayMs, reason) end,
    GetSettings = function() return F:GetSettings() end,
    GetWidgetVisible = function() return F:GetWidgetVisible() end,
    SetWidgetVisible = function(_, value, reason) return F:SetWidgetVisible(value, reason) end,
    SetWidgetWindowState = function(_, value, reason) return F:SetWidgetWindowState(value, reason) end,
    ParseTrackedText = function(_, text) return F:ParseTrackedText(text) end,
    ImportTrackedIds = function(_, text, category, mode) return F:ImportTrackedIds(text, category, mode) end,
    ExportAll = function() return F:ExportAll() end,
    SerializeExport = function(_, data) return F:SerializeExport(data) end,
    ParseImportText = function(_, text) return F:ParseImportText(text) end,
    ImportAll = function(_, data, mode) return F:ImportAll(data, mode) end,
}

local ok, err = Runtime:RegisterImplementation(F.Id, F)
if ok ~= true then error(err) end

-- 向 Core 注册实时诊断 provider，按用途取值，每次现读 Feature，不缓存第二份事实。
local providers = S.FeatureHealthProviders
if type(providers) == "table" then
    providers:Register("buff_display_health", function()
        local feature = S.Features and S.Features.BuffDisplay or nil
        return type(feature) == "table" and type(feature.GetHealth) == "function" and feature:GetHealth() or nil
    end)
    providers:Register("buff_hud_calibration", function()
        local feature = S.Features and S.Features.BuffDisplay or nil
        return type(feature) == "table" and type(feature.GetHudCalibrationSnapshot) == "function"
            and feature:GetHudCalibrationSnapshot() or nil
    end)
    -- 向 Foundation 提供契约版本诊断投影，避免 Core 直接依赖具体 Feature。
    providers:Register("buff_display_contract_versions", function()
        local feature = S.Features and S.Features.BuffDisplay or nil
        if type(feature) ~= "table" then return nil end
        local function N(value) return tonumber(value) or 0 end
        return {
            buffHeadMarker = N(feature.BuffHeadMarkerContractVersion),
            gearScoreApi = N(feature.GearScoreApiContractVersion),
            hudCalibration = N(feature.HudCalibrationContractVersion),
            hudLayoutPageMeasure = N(feature.HudLayoutPageMeasureContractVersion),
            hudLayoutStore = N(feature.HudLayoutStoreContractVersion),
            hudLayoutStoreIdMatches = tostring(feature.HudLayoutStoreId or "") == "v3.buff_display.layout",
            layoutAuthority = N(feature.LayoutAuthorityContractVersion),
            layoutPersistenceBoundary = N(feature.LayoutPersistenceBoundaryContractVersion),
            managementProjection = N(feature.ManagementProjectionContractVersion),
            schema5DualHudMigration = N(feature.Schema5DualHudMigrationContractVersion),
            schema6TrackingMigration = N(feature.Schema6TrackingMigrationContractVersion),
            schema7GearScoreFormatMigration = N(feature.Schema7GearScoreFormatMigrationContractVersion),
            schema8KnownTransport4IncidentRecovery = N(feature.Schema8KnownTransport4IncidentRecoveryContractVersion),
            schema8TrackingScopeMigration = N(feature.Schema8TrackingScopeMigrationContractVersion),
            schema8Transport4RecoveryProbe = N(feature.Schema8Transport4RecoveryProbeContractVersion),
            schema8Transport5DistanceXOmissionRecovery = N(feature.Schema8Transport5DistanceXOmissionRecoveryContractVersion),
            schema8Transport5Recovery = N(feature.Schema8Transport5RecoveryContractVersion),
            schema8Transport5ScopedPrefixRecovery = N(feature.Schema8Transport5ScopedPrefixRecoveryContractVersion),
            targetDefaultTemplate = N(feature.TargetDefaultTemplateContractVersion),
            transferFormat = N(feature.TransferFormatVersion),
        }
    end)
end
