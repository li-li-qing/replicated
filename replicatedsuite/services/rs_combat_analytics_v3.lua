-- Replicated Suite · 战斗分析与指标登记
-- 作者：Replicated
-- QQ群：1104129461
-- 共用一个 self/all 战斗消费者，将借用的只读事实分发给有界指标；可选 Native 补充失败不影响事实流。
if ReplicatedSuite == nil or ReplicatedSuite.BootError ~= nil then return end
local S = ReplicatedSuite
S.Services = S.Services or {}

local A = {
    Id = "v3.combat_analytics",
    version = 4,
    collectionScope = "self", busScope = nil, statisticsConsumers = {},
    metrics = {}, metricOrder = {},
    activeMetrics = {}, activeMetricOrder = {},
    factPlans = {}, nativePlans = {},
    consumers = {}, consumerCount = 0,
    busSubscribed = false,
    nativeSubscribed = {}, nativeCoverage = {},
    factsReceived = 0, metricDispatches = 0, metricErrors = 0, metricMutations = 0, nativeFacts = 0,
    projectionRevision = 0, publishScheduled = false, publishTask = "v3_combat_analytics_publish",
}
A.presentationBoundary = "service_only"
S.Services.CombatAnalyticsV3 = A

local FACT_CATEGORIES = { "damage", "heal", "death", "aura", "miss", "other" }
local function Trace(err) return type(S.SafeTraceback) == "function" and S.SafeTraceback(err) or tostring(err) end
local function RunMetricReset(metric, reason, resetKind)
    if type(metric) ~= "table" or type(metric.Reset) ~= "function" then return false, "metric reset unavailable" end
    local ok, result, err = xpcall(function() return metric.Reset(metric, reason or "reset", resetKind) end, Trace)
    if ok ~= true then return false, result end
    if result == false then return false, err or "metric reset rejected" end
    return true
end
local function Emit(level, code, message, context)
    local diag = S.DiagnosticsManager
    if type(diag) == "table" and type(diag.RateLimited) == "function" then diag:RateLimited(level, "combat_analytics", code, 3000, message, context)
    elseif type(diag) == "table" and type(diag.Emit) == "function" then diag:Emit(level, "combat_analytics", code, message, context) end
end
local function NormalizeId(value)
    return tostring(value or ""):lower():gsub("[^%w_%.%-]", "_"):gsub("_+", "_"):gsub("^_+", ""):gsub("_+$", "")
end
local function NormalizeCategorySet(values)
    if type(values) ~= "table" then return nil end
    local set = {}
    for _, value in ipairs(values) do
        local key = tostring(value or ""):lower()
        if key ~= "" then set[key] = true end
    end
    return next(set) ~= nil and set or nil
end
local function NormalizeOptions(options)
    local ids, seen = {}, {}
    for _, value in ipairs(type(options) == "table" and type(options.metrics) == "table" and options.metrics or {}) do
        local id = NormalizeId(value)
        if id ~= "" and seen[id] ~= true then seen[id] = true; ids[#ids + 1] = id end
    end
    table.sort(ids)
    return { metrics = ids }
end
local function BuildActiveSet(snapshot)
    local set = {}
    for _, options in pairs(type(snapshot) == "table" and type(snapshot.consumers) == "table" and snapshot.consumers or {}) do
        for _, id in ipairs(type(options) == "table" and type(options.metrics) == "table" and options.metrics or {}) do set[id] = true end
    end
    return set
end
local function SortedActive(runtime, set)
    local rows = {}
    for _, id in ipairs(runtime.metricOrder) do if set[id] == true and runtime.metrics[id] ~= nil then rows[#rows + 1] = id end end
    return rows
end
local function ActiveNativeEvents(runtime, activeSet)
    local set = {}
    for id in pairs(activeSet) do
        local metric = runtime.metrics[id]
        for _, eventName in ipairs(type(metric) == "table" and type(metric.nativeEvents) == "table" and metric.nativeEvents or {}) do
            eventName = tostring(eventName or "")
            if eventName ~= "" then set[eventName] = true end
        end
    end
    return set
end

function A:RegisterMetric(spec)
    spec = type(spec) == "table" and spec or {}
    local id = NormalizeId(spec.id)
    if id == "" then return false, "metric id required" end
    if self.metrics[id] ~= nil then return false, "metric already registered: " .. id end
    local row = {
        id = id, title = tostring(spec.title or id), description = tostring(spec.description or ""),
        category = tostring(spec.category or "general"), order = tonumber(spec.order) or 100, hidden = spec.hidden == true,
        suspended = spec.suspended == true,
        nativeEvents = type(spec.nativeEvents) == "table" and spec.nativeEvents or {}, factCategories = NormalizeCategorySet(spec.factCategories),
        OnFact = type(spec.OnFact) == "function" and spec.OnFact or nil,
        OnDamageEvidence = type(spec.OnDamageEvidence) == "function" and spec.OnDamageEvidence or nil,
        OnNativeFact = type(spec.OnNativeFact) == "function" and spec.OnNativeFact or nil,
        GetProjection = type(spec.GetProjection) == "function" and spec.GetProjection or nil,
        Reset = type(spec.Reset) == "function" and spec.Reset or nil,
        GetHealth = type(spec.GetHealth) == "function" and spec.GetHealth or nil,
        GetDiagnosticDetail = type(spec.GetDiagnosticDetail) == "function" and spec.GetDiagnosticDetail or nil,
        state = type(spec.state) == "table" and spec.state or {}, owner = spec.owner,
    }
    self.metrics[id] = row
    self.metricOrder[#self.metricOrder + 1] = id
    table.sort(self.metricOrder, function(a, b)
        local l, r = self.metrics[a], self.metrics[b]
        if l.order ~= r.order then return l.order < r.order end
        return a < b
    end)
    return true, row
end
function A:UnregisterMetric(id)
    id = NormalizeId(id)
    if self.activeMetrics[id] == true then return false, "active metric cannot unregister" end
    if self.metrics[id] == nil then return false, "metric missing" end
    self.metrics[id] = nil
    local rows = {}; for _, existing in ipairs(self.metricOrder) do if existing ~= id then rows[#rows + 1] = existing end end
    self.metricOrder = rows
    return true
end
function A:GetMetric(id) return self.metrics[NormalizeId(id)] end
function A:ListMetrics(includeHidden)
    local rows = {}
    for _, id in ipairs(self.metricOrder) do
        local metric = self.metrics[id]
        if metric ~= nil and (includeHidden == true or (metric.hidden ~= true and metric.suspended ~= true)) then
            rows[#rows + 1] = { id=id, title=metric.title, description=metric.description, category=metric.category, order=metric.order, active=self.activeMetrics[id] == true }
        end
    end
    return rows
end

function A:_SchedulePublish(reason)
    if self.publishScheduled == true then return true end
    local scheduler = S.Scheduler
    if type(scheduler) ~= "table" or type(scheduler.AddOneShot) ~= "function" then
        self.projectionRevision = self.projectionRevision + 1
        if S.Events and type(S.Events.Publish) == "function" then S.Events:Publish("v3.combat_analytics.updated", tostring(reason or "fact"), self.projectionRevision) end
        return true
    end
    self.publishScheduled = true
    if type(scheduler.SetTaskModule) == "function" then scheduler:SetTaskModule(self.publishTask, "combat_analytics", true) end
    local ok = scheduler:AddOneShot(self.publishTask, 350, function()
        A.publishScheduled = false
        A.projectionRevision = A.projectionRevision + 1
        if S.Events and type(S.Events.Publish) == "function" then S.Events:Publish("v3.combat_analytics.updated", tostring(reason or "fact"), A.projectionRevision) end
        return true
    end, self, "P3", 1)
    if ok ~= true then self.publishScheduled = false end
    return ok == true
end
function A:NotifyMetricChanged(reason)
    return self:_SchedulePublish(reason or "metric_changed")
end

-- 固定位置的紧凑数组复用容量，避免每条事件重建 37 项字符串键快照。
local function CaptureCombatFact(v, fact)
    v[1], v[2], v[3], v[4] = fact.schemaVersion, fact.sequence, fact.receivedAt, fact.transport
    v[5], v[6], v[7], v[8] = fact.kind, fact.category, fact.environmental, fact.amount
    v[9], v[10], v[11], v[12] = fact.sourceName, fact.targetName, fact.sourceId, fact.targetId
    v[13], v[14], v[15], v[16] = fact.sourceKind, fact.targetKind, fact.abilityName, fact.boundRole
    v[17], v[18], v[19], v[20] = fact.boundConfidence, fact.rawUnitId, fact.rawEventType, fact.rawAbilityId
    v[21], v[22], v[23], v[24] = fact.rawDamageType, fact.rawEffectType, fact.rawIsActive, fact.rawMore1
    v[25], v[26], v[27], v[28] = fact.rawMore2, fact.rawMore3, fact.rawMore4, fact.rawMore5
    v[29], v[30], v[31], v[32] = fact.subjectName, fact.rawNotice2, fact.rawNotice3, fact.rawNotice4
    v[33], v[34], v[35], v[36] = fact.rawNotice5, fact.auraType, fact.auraId, fact.auraName
    v[37] = fact.auraEvidence
end
local function RestoreCombatFact(fact, v)
    fact.schemaVersion, fact.sequence, fact.receivedAt, fact.transport = v[1], v[2], v[3], v[4]
    fact.kind, fact.category, fact.environmental, fact.amount = v[5], v[6], v[7], v[8]
    fact.sourceName, fact.targetName, fact.sourceId, fact.targetId = v[9], v[10], v[11], v[12]
    fact.sourceKind, fact.targetKind, fact.abilityName = v[13], v[14], v[15]
    fact.boundRole, fact.boundConfidence = v[16], v[17]
    fact.rawUnitId, fact.rawEventType, fact.rawAbilityId = v[18], v[19], v[20]
    fact.rawDamageType, fact.rawEffectType, fact.rawIsActive = v[21], v[22], v[23]
    fact.rawMore1, fact.rawMore2, fact.rawMore3, fact.rawMore4, fact.rawMore5 = v[24], v[25], v[26], v[27], v[28]
    fact.subjectName, fact.rawNotice2, fact.rawNotice3, fact.rawNotice4, fact.rawNotice5 = v[29], v[30], v[31], v[32], v[33]
    fact.auraType, fact.auraId, fact.auraName, fact.auraEvidence = v[34], v[35], v[36], v[37]
end
local function CombatFactChanged(fact, v)
    return fact.schemaVersion ~= v[1] or fact.sequence ~= v[2] or fact.receivedAt ~= v[3] or fact.transport ~= v[4]
        or fact.kind ~= v[5] or fact.category ~= v[6] or fact.environmental ~= v[7] or fact.amount ~= v[8]
        or fact.sourceName ~= v[9] or fact.targetName ~= v[10] or fact.sourceId ~= v[11] or fact.targetId ~= v[12]
        or fact.sourceKind ~= v[13] or fact.targetKind ~= v[14] or fact.abilityName ~= v[15]
        or fact.boundRole ~= v[16] or fact.boundConfidence ~= v[17]
        or fact.rawUnitId ~= v[18] or fact.rawEventType ~= v[19] or fact.rawAbilityId ~= v[20]
        or fact.rawDamageType ~= v[21] or fact.rawEffectType ~= v[22] or fact.rawIsActive ~= v[23]
        or fact.rawMore1 ~= v[24] or fact.rawMore2 ~= v[25] or fact.rawMore3 ~= v[26] or fact.rawMore4 ~= v[27] or fact.rawMore5 ~= v[28]
        or fact.subjectName ~= v[29] or fact.rawNotice2 ~= v[30] or fact.rawNotice3 ~= v[31] or fact.rawNotice4 ~= v[32] or fact.rawNotice5 ~= v[33]
        or fact.auraType ~= v[34] or fact.auraId ~= v[35] or fact.auraName ~= v[36] or fact.auraEvidence ~= v[37]
end

-- 团战热路复用最多 8 层私有工作区，保护快照和 xpcall 闭包不再逐事件/逐指标分配。
-- 每层独立避免指标同步重入覆盖外层事实；更深层仍用临时帧，不能无限扩大常驻缓存。
local factFrames, factDepth, FACT_FRAME_LIMIT, FACT_FIELD_COUNT = {}, 0, 8, 37
local function AcquireFactFrame(fact)
    factDepth = factDepth + 1
    local frame = factFrames[factDepth]
    if frame == nil then
        frame = { snapshot = {} }
        for index = 1, FACT_FIELD_COUNT do frame.snapshot[index] = false end -- 只在创建工作区时保留数组容量。
        frame.invoke = function() return frame.metric.OnFact(frame.metric, frame.fact, A) end
        if factDepth <= FACT_FRAME_LIMIT then factFrames[factDepth] = frame end
    end
    frame.fact = fact
    CaptureCombatFact(frame.snapshot, fact) -- 完整覆盖 nil 可选字段，不能把上一条事实带到下一条。
    return frame
end
local function ReleaseFactFrame(frame)
    -- 借用事实和原生尾参可能含对象；结束后清引用，只保留固定表容量，不延长对象生命周期。
    frame.fact, frame.metric = nil, nil
    for index = 1, FACT_FIELD_COUNT do frame.snapshot[index] = nil end
    factDepth = factDepth - 1
end
-- death 类入口保留 32 槽标量环和本代过滤计数，不扩大伤害账本或订阅。
local deathIngress={rows={},next=1,count=0,evicted=0,counters={}}
local function IngressScalar(value)
    local kind=type(value)
    if kind=="nil" or kind=="number" or kind=="boolean" then return value end
    if kind~="string" then return "<"..kind..">" end
    if #value<=512 then return value end
    local finish=512;while finish>0 and (value:byte(finish+1) or 0)>=128 and (value:byte(finish+1) or 0)<192 do finish=finish-1 end
    return value:sub(1,finish).."<clipped>"
end
-- 原生荣誉目前只确认首参金额；保留本代最近32条原始标量，排查未来BUFF/助攻参数，不据未知字段推断归属。
local honorIngress={rows={},next=1,count=0,evicted=0}
local function CaptureHonorIngress(args,count,at)
    local row={at=at,argCount=count}
    for i=1,math.min(count,6) do
        local value=args[i]
        row["arg"..i]=type(value)=="number" and (value~=value or value==math.huge or value==-math.huge) and "<non_finite>" or IngressScalar(value)
    end
    honorIngress.rows[honorIngress.next]=row;honorIngress.next=honorIngress.next%32+1
    if honorIngress.count<32 then honorIngress.count=honorIngress.count+1 else honorIngress.evicted=honorIngress.evicted+1 end
end
function A:GetHonorIngressDiagnostics()
    local rows={};local first=honorIngress.count==32 and honorIngress.next or 1
    for offset=0,honorIngress.count-1 do
        local row={};for key,value in pairs(honorIngress.rows[(first+offset-1)%32+1]) do row[key]=value end;rows[#rows+1]=row
    end
    return {events=rows,limit=32,evicted=honorIngress.evicted,coverage="原生荣誉入参证据；未知尾参不作为击杀/助攻判定。"}
end
local function RecordDeathIngress(runtime,fact,reason)
    if fact.category~="death" then return end -- 团战伤害热路禁止生成逐事件诊断行。
    deathIngress.counters[reason]=(deathIngress.counters[reason] or 0)+1
    deathIngress.rows[deathIngress.next]={at=IngressScalar(fact.receivedAt),sequence=IngressScalar(fact.sequence),
        kind=IngressScalar(fact.kind),rawEventType=IngressScalar(fact.rawEventType),reason=reason,scope=runtime:GetCollectionScope(),
        killer=IngressScalar(fact.sourceName),victim=IngressScalar((fact.targetName and fact.targetName~="" and fact.targetName) or fact.subjectName),
        transport=IngressScalar(fact.transport),killMetricActive=runtime.activeMetrics.kills==true}
    deathIngress.next=deathIngress.next%32+1
    if deathIngress.count<32 then deathIngress.count=deathIngress.count+1 else deathIngress.evicted=deathIngress.evicted+1 end
end
function A:GetDeathIngressDiagnostics()
    -- 导出取得脱离现场的副本；停用/清空实时统计不删除排障现场，不做惰性加载或写存档。
    local rows,counters={},{};local first=deathIngress.count==32 and deathIngress.next or 1
    for offset=0,deathIngress.count-1 do
        local copy={};for key,value in pairs(deathIngress.rows[(first+offset-1)%32+1]) do copy[key]=value end
        rows[#rows+1]=copy
    end
    for key,value in pairs(deathIngress.counters) do counters[key]=value end
    return {events=rows,counters=counters,evicted=deathIngress.evicted,limit=32,
        coverage="死亡类事实在指标分发前的接收/范围过滤；accepted 只表示通过过滤，不表示已计击杀。"}
end
function A:_DispatchFact(fact)
    if type(fact) ~= "table" then return false end
    -- 无活动指标的类别直接退出，避免状态/施法等事件分配 borrowed fact 保护快照。
    local plan = self.factPlans[tostring(fact.category or "other"):lower()] or self.factPlans.other
    if type(plan) ~= "table" or #plan == 0 then RecordDeathIngress(self,fact,"no_active_metrics");return false end
    -- 在指标分发之前过滤；其它模块的全场 Consumer 不扩大本统计的处理范围。
    if self:GetCollectionScope() == "self" and self:IsRelevantSelfFact(fact) ~= true then RecordDeathIngress(self,fact,"self_scope_filtered");return false end
    RecordDeathIngress(self,fact,"accepted") -- 只证明进入指标链，最终归属仍以 kills 的 decision 为准。
    self.factsReceived = self.factsReceived + 1
    -- 复用的完整标量快照仍保护同级指标互不污染；上层 CombatEventBus 保留完整消费者隔离。
    local frame = AcquireFactFrame(fact)
    local v = frame.snapshot
    local changed = false
    for _, id in ipairs(plan) do
        local metric = self.metrics[id]
        if metric and type(metric.OnFact) == "function" then
            frame.metric = metric
            local ok, result = xpcall(frame.invoke, Trace)
            self.metricDispatches = self.metricDispatches + 1
            if CombatFactChanged(fact, v) then
                self.metricMutations = self.metricMutations + 1
                RestoreCombatFact(fact, v)
                Emit("error", "COMBAT_METRIC_MUTATED_FACT", "战斗分析指标修改了 borrowed CombatFact，已恢复", { metric=id })
            end
            if ok ~= true then self.metricErrors = self.metricErrors + 1; Emit("error", "COMBAT_METRIC_FAILED", "战斗分析指标处理失败", { metric=id, error=tostring(result) })
            elseif result == true then changed = true end
        end
    end
    ReleaseFactFrame(frame)
    if changed then self:_SchedulePublish("combat_fact") end
    return changed
end

local function DetectSkillId(args, argCount)
    local catalog = S.Data and S.Data.CombatAbilityCatalog or nil
    if type(catalog) ~= "table" then return nil end
    for index = 1, math.min(tonumber(argCount) or 0, 12) do
        local raw = args[index]
        local value = tonumber(raw)
        if value ~= nil and catalog.BySkillId[value] ~= nil then return value end
        if type(raw) == "table" then
            for _, key in ipairs({ "skillId", "skill_id", "skillType", "skill_type" }) do
                value = tonumber(raw[key]); if value ~= nil and catalog.BySkillId[value] ~= nil then return value end
            end
        end
    end
    return nil
end
local function DetectCasterToken(eventName, args, argCount)
    local index = eventName == "SPELLCAST_START" and 3 or 1
    if index > (tonumber(argCount) or 0) then return nil end
    return type(args[index]) == "string" and args[index] or nil
end
local function PlayerName()
    if X2Unit ~= nil and type(X2Unit.UnitName) == "function" then
        local ok, value = pcall(function() return X2Unit:UnitName("player") end)
        if ok and value ~= nil then return tostring(value) end
    end
    return ""
end
function A:_OnNativeEvent(eventName, ...)
    if #(self.nativePlans[eventName] or {})==0 then return false end
    local args, count = { ... }, select("#", ...)
    -- HPW 给的是本人的战争荣誉增量，不含施法者 token；不能套用施法事件的参数布局。
    local honor=eventName=="PLAYER_HONOR_POINT_CHANGED_IN_HPW"
    local caster = honor and "player" or DetectCasterToken(eventName, args, count)
    if caster ~= "player" then return false end
    self.nativeFacts = self.nativeFacts + 1
    local skillId = not honor and DetectSkillId(args, count) or nil
    local catalog = S.Data and S.Data.CombatAbilityCatalog or nil
    local skill = type(catalog) == "table" and catalog:GetSkill(skillId) or nil
    local fact = {
        schemaVersion=1, native=true, eventName=tostring(eventName or ""),
        kind=eventName == "SPELLCAST_START" and "cast_start" or (eventName == "SPELLCAST_STOP" and "cast_stop" or (eventName == "SPELLCAST_SUCCEEDED" and "cast_succeeded" or "native_event")),
        receivedAt=math.max(0, tonumber(S.NowMs and S.NowMs()) or 0), sourceName=honor and tostring(S.Services.UnitIdentityV3 and S.Services.UnitIdentityV3.player and S.Services.UnitIdentityV3.player.name or "") or PlayerName(), casterToken=caster,
        abilityId=skillId, abilityName=skill and tostring(skill.name or "") or "", rawArgCount=count,
        confidence=skillId ~= nil and "self_native_catalog_match" or "self_native_event_only",
    }
    if honor then
        CaptureHonorIngress(args,count,fact.receivedAt)
        fact.kind="war_honor_delta"
        local delta=args[1]
        fact.amount=type(delta)=="number" and delta==delta and delta~=math.huge and delta~=-math.huge and delta or nil
        fact.confidence="native_war_honor_delta"
    end
    local amount=fact.amount
    local sv,sn,se,sk,sr,ss,sc,si,sa,sg = fact.schemaVersion,fact.native,fact.eventName,fact.kind,fact.receivedAt,fact.sourceName,fact.casterToken,fact.abilityId,fact.abilityName,fact.confidence
    local changed = false
    for _, id in ipairs(self.nativePlans[eventName] or {}) do
        local metric = self.metrics[id]
        if metric and type(metric.OnNativeFact) == "function" then
            local ok, result = xpcall(function() return metric.OnNativeFact(metric, fact, A) end, Trace)
            if fact.schemaVersion~=sv or fact.native~=sn or fact.eventName~=se or fact.kind~=sk or fact.receivedAt~=sr or fact.sourceName~=ss or fact.casterToken~=sc or fact.abilityId~=si or fact.abilityName~=sa or fact.confidence~=sg or fact.amount~=amount then
                self.metricMutations = self.metricMutations + 1
                fact.schemaVersion,fact.native,fact.eventName,fact.kind,fact.receivedAt,fact.sourceName,fact.casterToken,fact.abilityId,fact.abilityName,fact.confidence=sv,sn,se,sk,sr,ss,sc,si,sa,sg
                fact.amount=amount
                Emit("error", "COMBAT_METRIC_MUTATED_NATIVE_FACT", "战斗分析指标修改了共享 NativeFact，已恢复", { metric=id,event=eventName })
            end
            if ok ~= true then self.metricErrors=self.metricErrors+1; Emit("error","COMBAT_METRIC_NATIVE_FAILED","战斗分析指标处理原生增强事件失败",{metric=id,event=eventName,error=tostring(result)})
            elseif result == true then changed = true end
        end
    end
    if changed then self:_SchedulePublish("native_fact") end
    return changed
end

function A:_SubscribeBus()
    if self.busSubscribed == true and self.busScope == self.collectionScope then return true end
    local bus = S.Services and S.Services.CombatEventBusV3 or nil
    if type(bus) ~= "table" or type(bus.Subscribe) ~= "function" then return false, "CombatEventBus unavailable" end
    local ok, err = bus:Subscribe(self, function(_, fact) A:_DispatchFact(fact) end, { scope=self.collectionScope })
    if ok ~= true then return false, err end
    self.busSubscribed = true
    self.busScope = self.collectionScope
    self:_SetBusFactInterest(bus)
    return true
end
function A:_UnsubscribeBus()
    if self.busSubscribed ~= true then return true end
    local bus = S.Services and S.Services.CombatEventBusV3 or nil
    if type(bus) ~= "table" or type(bus.Unsubscribe) ~= "function" then return false, "CombatEventBus release unavailable" end
    local ok, err = bus:Unsubscribe(self)
    if ok ~= true then return false, err end
    self.busSubscribed = false
    self.busScope = nil
    return true
end
function A:_ReconcileNative(activeSet)
    local needed = ActiveNativeEvents(self, activeSet)
    local events = S.Events
    if type(events) ~= "table" or type(events.SubscribeOptional) ~= "function" then
        for eventName in pairs(needed) do self.nativeCoverage[eventName] = "UNAVAILABLE" end
        return true
    end
    local existingNames = {}
    for eventName in pairs(self.nativeSubscribed) do existingNames[#existingNames+1] = eventName end
    for _, eventName in ipairs(existingNames) do
        if needed[eventName] ~= true then
            if type(events.Unsubscribe) == "function" then events:Unsubscribe(eventName, self) end
            self.nativeSubscribed[eventName] = nil; self.nativeCoverage[eventName] = "INACTIVE"
        end
    end
    for eventName in pairs(needed) do
        if self.nativeSubscribed[eventName] ~= true then
            local nativeEvent = eventName
            local ok = events:SubscribeOptional(nativeEvent, self, function(_, ...) A:_OnNativeEvent(nativeEvent, ...) end)
            if ok == true then self.nativeSubscribed[nativeEvent] = true; self.nativeCoverage[nativeEvent] = "FULL"
            else self.nativeCoverage[nativeEvent] = "UNAVAILABLE" end
        end
    end
    return true
end
function A:_CompilePlans(activeSet)
    local factPlans, nativePlans = {}, {}
    for _, category in ipairs(FACT_CATEGORIES) do factPlans[category] = {} end
    local order = SortedActive(self, activeSet)
    for _, id in ipairs(order) do
        local metric = self.metrics[id]
        if metric.factCategories == nil then
            for _, category in ipairs(FACT_CATEGORIES) do factPlans[category][#factPlans[category]+1] = id end
        else
            for category in pairs(metric.factCategories) do factPlans[category] = factPlans[category] or {}; factPlans[category][#factPlans[category]+1] = id end
        end
        if type(metric.OnNativeFact) == "function" then
            for _, eventName in ipairs(metric.nativeEvents or {}) do
                eventName=tostring(eventName or ""); if eventName~="" then nativePlans[eventName]=nativePlans[eventName] or {}; nativePlans[eventName][#nativePlans[eventName]+1]=id end
            end
        end
    end
    return order, factPlans, nativePlans
end
-- 只有伤害计划仅含一个支持标量证据的指标时才使用。死亡/荣誉以及金额统计仍走各自完整入口。
local function DispatchDamageEvidence(self,sourceName,sourceId,targetName,targetId,targetKind,amount,at)
    local metric=self.damageEvidenceMetric
    local fromSelf=self:IsSelfActor(sourceName,sourceId)
    if self:GetCollectionScope()=="self" and not fromSelf and not self:IsSelfActor(targetName,targetId) then return end
    self.factsReceived=self.factsReceived+1
    self.metricDispatches=self.metricDispatches+1
    local ok,changed=pcall(metric.OnDamageEvidence,metric,sourceName,targetName,targetKind,amount,at,fromSelf)
    if not ok then
        self.metricErrors=self.metricErrors+1
        Emit("error","COMBAT_METRIC_FAILED","战斗分析指标处理失败",{metric=metric.id,error=tostring(changed)})
    elseif changed==true then self:_SchedulePublish("combat_fact") end
end
function A:_SetBusFactInterest(bus)
    if type(bus.SetFactInterest) ~= "function" then return end
    local interest={}
    for category,plan in pairs(self.factPlans) do interest[category]=#plan>0 end
    bus:SetFactInterest(self,interest,self.damageEvidenceMetric and {observe=DispatchDamageEvidence})
end
function A:_ApplyActiveSet(activeSet, reason)
    local previous = self.activeMetrics
    for id in pairs(previous) do
        if activeSet[id] ~= true then
            local metric = self.metrics[id]
            if metric and type(metric.Reset) == "function" then
                local ok, err = RunMetricReset(metric, reason or "disabled", "inactive")
                if ok ~= true then
                    self.metricErrors=self.metricErrors+1
                    Emit("error","COMBAT_METRIC_RESET_FAILED","战斗指标释放状态失败",{metric=id,error=tostring(err)})
                    return false, "metric reset failed: " .. tostring(id) .. ": " .. tostring(err)
                end
            end
        end
    end
    local order, factPlans, nativePlans = self:_CompilePlans(activeSet)
    self.activeMetrics, self.activeMetricOrder, self.factPlans, self.nativePlans = activeSet, order, factPlans, nativePlans
    local damage=factPlans.damage
    local single=#damage==1 and self.metrics[damage[1]]
    self.damageEvidenceMetric=single and type(single.OnDamageEvidence)=="function" and single or nil
    local bus = S.Services.CombatEventBusV3
    if self.busSubscribed and bus then self:_SetBusFactInterest(bus) end
    self:_ReconcileNative(activeSet)
    return true
end
function A:_ReconcileDemand(_, before, after, context)
    local beforeCount, afterCount = tonumber(before and before.count) or 0, tonumber(after and after.count) or 0
    local activeSet = BuildActiveSet(after)
    for id in pairs(activeSet) do
        if self.metrics[id] == nil then return false, "unknown combat metric: " .. tostring(id) end
        if self.metrics[id].suspended then return false, "combat metric suspended: " .. tostring(id) end
    end
    if beforeCount <= 0 and afterCount > 0 then
        local ok, err = self:_SubscribeBus(); if ok ~= true then return false, err end
    end
    if beforeCount > 0 and afterCount <= 0 then
        -- 部分原生版本 Release 可失败；下游租约转换真正成功前不能擦除指标会话状态。
        local ok, err = self:_UnsubscribeBus(); if ok ~= true then return false, err end
    end
    local applied, applyErr = self:_ApplyActiveSet(activeSet, type(context)=="table" and context.reason or "demand")
    if applied ~= true then return false, applyErr end
    return true
end

if S.Demand == nil or type(S.Demand.Create) ~= "function" then error("Demand unavailable for CombatAnalyticsV3") end
local lease, leaseErr = S.Demand:Create({
    id="service.combat_analytics", owner=A, normalize=NormalizeOptions, projectionOwner=A,
    projectionConsumersField="consumers", projectionCountField="consumerCount",
    reconcile=function(leaseObj,before,after,context) return A:_ReconcileDemand(leaseObj,before,after,context) end,
    quiesce=function()
        A:_ReconcileNative({})
        local ok = A:_UnsubscribeBus()
        for _, id in ipairs(A.metricOrder) do
            local metric=A.metrics[id]
            if metric and type(metric.Reset)=="function" then
                local resetOk = RunMetricReset(metric,"quiesce","inactive")
                if resetOk ~= true then ok = false end
            end
        end
        A.activeMetrics,A.activeMetricOrder,A.factPlans,A.nativePlans={},{},{},{}
        A.damageEvidenceMetric=nil
        A.publishScheduled=false
        if S.Scheduler and type(S.Scheduler.RemoveTask)=="function" then S.Scheduler:RemoveTask(A.publishTask) end
        return ok
    end,
})
if lease == nil then error(leaseErr) end
A.Demand = lease
local function HasRequestedMetrics(options)
    local normalized = NormalizeOptions(options)
    return #normalized.metrics > 0, normalized
end
function A:HasConsumer(token)
    token = tostring(token or "")
    return token ~= "" and self.Demand:Has(token) == true
end
function A:AcquireConsumer(token, options, reason)
    token = tostring(token or "")
    if token == "" then return false, "consumer token required" end
    local hasMetrics, normalized = HasRequestedMetrics(options)
    if hasMetrics ~= true then return false, "combat analytics consumer requires at least one metric" end
    return self.Demand:Acquire(token, normalized, reason or "analytics_acquire")
end
function A:ReleaseConsumer(token, reason)
    token = tostring(token or "")
    if token == "" or self.Demand:Has(token) ~= true then return true end
    local ok,err=self.Demand:Release(token, reason or "analytics_release")
    if ok==true then self.statisticsConsumers[token]=nil end
    return ok,err
end
function A:UpdateConsumer(token, options, reason)
    token = tostring(token or "")
    if token == "" then return false, "consumer token required" end
    local hasMetrics, normalized = HasRequestedMetrics(options)
    if hasMetrics ~= true then
        if self.Demand:Has(token) == true then return self.Demand:Release(token, reason or "analytics_empty_release") end
        return true, false
    end
    return self.Demand:Acquire(token, normalized, reason or "analytics_update")
end
function A:GetMetricProjection(id, options)
    local metric=self.metrics[NormalizeId(id)]; if metric==nil then return nil,"metric missing" end
    if metric.suspended then return nil,"metric suspended" end
    local value={}
    if type(metric.GetProjection)=="function" then local ok,result=xpcall(function() return metric.GetProjection(metric,options or {},self) end,Trace); if ok~=true then return nil,result end; value=type(result)=="table" and result or {} end
    value.id,value.title,value.revision,value.active=metric.id,metric.title,self.projectionRevision,self.activeMetrics[metric.id]==true
    return value
end

-- Feature 提供指标偏好；共享服务协调唯一事实流，不读取业务存档。
function A:SetStatisticsPolicy(provider) self.statisticsPolicy = provider; return true end
function A:GetCollectionScope() return self.collectionScope == "all" and "all" or "self" end
function A:IsSelfActor(name, id)
    local identity = S.Services and S.Services.UnitIdentityV3
    if not identity then return false end
    if type(identity.IsPlayerName) == "function" and identity:IsPlayerName(name) then return true end
    return id ~= nil and type(identity.player) == "table" and identity.player.id ~= nil and tostring(id) == tostring(identity.player.id)
end
function A:IsRelevantSelfFact(fact)
    local target = (fact.targetName and fact.targetName ~= "" and fact.targetName) or fact.subjectName
    if self:IsSelfActor(fact.sourceName, fact.sourceId) or self:IsSelfActor(target, fact.targetId) then return true end
    -- 自己打过的目标死亡通知用于等待直接击杀事实，不能为此打开全场桥。
    local kills = self.metrics.kills
    local victim = tostring((fact.targetName and fact.targetName ~= "" and fact.targetName) or fact.subjectName or "")
    return fact.category == "death" and kills ~= nil and kills.state.targets ~= nil and kills.state.targets[victim] ~= nil
end
function A:ApplyCollectionScope(scope)
    if scope ~= "self" and scope ~= "all" then return false, "invalid collection scope" end
    local previous = self.collectionScope
    self.collectionScope = scope
    if self.busSubscribed then
        local ok, err = self:_SubscribeBus()
        if ok ~= true then self.collectionScope = previous; return false, err end
    end
    return true
end
function A:AcquireStatisticsConsumer(token, reason)
    if type(self.statisticsPolicy) ~= "function" then return false, "statistics policy unavailable" end
    local options, err = self.statisticsPolicy()
    if type(options) ~= "table" then return false, err end
    local ok, scopeErr = self:ApplyCollectionScope(options.scope)
    if ok ~= true then return false, scopeErr end
    local identity = S.Services and S.Services.UnitIdentityV3
    if identity and type(identity.RefreshPlayerIdentity) == "function" then identity:RefreshPlayerIdentity(false) end
    ok, err = self:UpdateConsumer(token, options, reason or "statistics_acquire")
    if ok == true then self.statisticsConsumers[token] = true end
    return ok, err
end
function A:RefreshStatisticsConsumers(reason)
    for token in pairs(self.statisticsConsumers) do
        if self:HasConsumer(token) then
            local ok, err = self:AcquireStatisticsConsumer(token, reason)
            if ok ~= true then return false, err end
        else self.statisticsConsumers[token] = nil end
    end
    return true
end

-- 有界角色下钻投影仅复制标量角色字段、有界详情 map 及 opener 队列。metric.state 保持 Analytics 私有，
-- Presentation 不直接读取。只在显式 UI 选择或刷新执行，不在战斗事实回调执行。
function A:GetMetricActorDetail(id, actorKey, options)
    local metric = self.metrics[NormalizeId(id)]
    if metric == nil then return nil, "metric missing" end
    actorKey = tostring(actorKey or "")
    if actorKey == "" then return nil, "actor key required" end
    options = type(options) == "table" and options or {}
    local maxSections = math.max(1, math.min(12, math.floor(tonumber(options.maxSections) or 8)))
    local maxRows = math.max(1, math.min(64, math.floor(tonumber(options.limit) or 24)))
    local state = type(metric.state) == "table" and metric.state or nil
    local actor = state and type(state.actors) == "table" and state.actors[actorKey] or nil
    if type(actor) ~= "table" then return nil, "actor missing" end

    local scalars = {}
    for key, value in pairs(actor) do
        if type(value) == "number" or type(value) == "string" or type(value) == "boolean" then
            scalars[tostring(key)] = value
        end
    end

    local sections = {}
    for sectionId, map in pairs(type(actor.details) == "table" and actor.details or {}) do
        if type(map) == "table" then
            local rows = {}
            for name, value in pairs(map) do
                if type(value) == "number" or tonumber(value) ~= nil then
                    rows[#rows + 1] = { key = tostring(name), name = tostring(name), value = tonumber(value) or 0 }
                end
            end
            table.sort(rows, function(a, b)
                if a.value ~= b.value then return a.value > b.value end
                return a.name < b.name
            end)
            local totalRows = #rows
            while #rows > maxRows do rows[#rows] = nil end
            if #rows > 0 then sections[#sections + 1] = { id = tostring(sectionId), rows = rows, totalRows = totalRows, truncated = totalRows > #rows } end
        end
    end
    table.sort(sections, function(a, b) return a.id < b.id end)
    while #sections > maxSections do sections[#sections] = nil end

    local opener = {}
    local queue = actor.opener
    if type(queue) == "table" and type(queue.rows) == "table" then
        local head = math.max(1, math.floor(tonumber(queue.head) or 1))
        local tail = math.max(0, math.floor(tonumber(queue.tail) or 0))
        for index = head, tail do
            local row = queue.rows[index]
            if type(row) == "table" then
                opener[#opener + 1] = { at = tonumber(row.at) or 0, skill = tostring(row.skill or ""), confidence = tostring(row.confidence or ""), exact = row.exact == true }
                if #opener >= 12 then break end
            end
        end
    end

    return {
        metricId = metric.id, title = metric.title, revision = self.projectionRevision,
        actor = { key = actorKey, name = tostring(actor.name or actorKey), stableId = actor.stableId },
        scalars = scalars, sections = sections, opener = opener,
    }
end
function A:ResetMetric(id, reason, suppressPublish)
    local metric=self.metrics[NormalizeId(id)]; if metric==nil or type(metric.Reset)~="function" then return false,"metric reset unavailable" end
    local ok,err=RunMetricReset(metric,reason or "user"); if ok~=true then return false,err end
    if suppressPublish~=true then self:_SchedulePublish("reset:"..metric.id) end
    return true
end
function A:ResetMetrics(ids, reason)
    if type(ids) ~= "table" then return false, "metric ids required" end
    local ordered, seen = {}, {}
    for _, value in ipairs(ids) do
        local id = NormalizeId(value)
        if id ~= "" and seen[id] ~= true then
            local metric = self.metrics[id]
            if metric == nil or type(metric.Reset) ~= "function" then return false, "metric reset unavailable: " .. tostring(id) end
            seen[id] = true; ordered[#ordered + 1] = id
        end
    end
    if #ordered <= 0 then return true end
    for _, id in ipairs(ordered) do
        local metric = self.metrics[id]
        local ok, err = RunMetricReset(metric, reason or "user")
        if ok ~= true then return false, err end
    end
    self:_SchedulePublish("reset_metrics")
    return true
end
function A:ResetAll(reason)
    return self:ResetMetrics(self.metricOrder, reason or "user")
end
function A:GetHealth()
    local metricHealth={}
    for _,id in ipairs(self.metricOrder) do local metric=self.metrics[id]; if metric and type(metric.GetHealth)=="function" then local ok,v=xpcall(function() return metric.GetHealth(metric,A) end,Trace); metricHealth[id]=ok and v or {ok=false,error=tostring(v)} end end
    local emptyConsumers = 0
    for _, options in pairs(self.consumers or {}) do
        if type(options) ~= "table" or type(options.metrics) ~= "table" or #options.metrics <= 0 then emptyConsumers = emptyConsumers + 1 end
    end
    local bus=S.Services and S.Services.CombatEventBusV3 or nil; local bh=type(bus)=="table" and type(bus.GetHealth)=="function" and bus:GetHealth() or {}
    return { version=self.version, collectionScope=self:GetCollectionScope(), consumers=tonumber(self.consumerCount) or 0, emptyConsumers=emptyConsumers, registeredMetrics=#self.metricOrder, activeMetrics=#self.activeMetricOrder,
        damageDispatchMetrics=#(self.factPlans.damage or {}), auraDispatchMetrics=#(self.factPlans.aura or {}), busSubscribed=self.busSubscribed==true,
        busCoverage=self.busSubscribed and self:GetCollectionScope()=="self" and "SELF_ONLY" or tostring(bh.coverageState or "INACTIVE"), factsReceived=self.factsReceived, metricDispatches=self.metricDispatches,
        metricErrors=self.metricErrors, metricMutations=self.metricMutations, nativeFacts=self.nativeFacts, nativeCoverage=self.nativeCoverage, metrics=metricHealth }
end
