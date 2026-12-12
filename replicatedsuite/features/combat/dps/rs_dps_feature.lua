-- Replicated Suite · 伤害与治疗统计功能入口
-- 作者：Replicated
-- QQ群：1104129461
-- 消费共享 self/all 战斗统计流；Native COMBAT_MSG 处理归 bus，不持久化运行中总量。逐事件 PVP/PVE 分类和累加归 rs_dps_domain.lua，关系事实归 CombatRelationV3；本文件仅拥有生命周期、设置、命令与投影边界。
if ReplicatedSuite == nil or ReplicatedSuite.BootError ~= nil then return end
local S = ReplicatedSuite
local Runtime = S.FeatureRuntime
S.Features = S.Features or {}
S.Features.DPS = S.Features.DPS or {}
local F = S.Features.DPS
if type(Runtime) ~= "table" then return end

F.Id = "combat_stats"
F.combatOverviewToken,F.combatOverview=nil,nil
F.enabled = F.enabled == true
F.consumers = {}
F.consumerCount = 0
F.busSubscribed = false -- 不直接拥有 bus；该字段仅用于兼容健康诊断。
F.analyticsHeld = F.analyticsHeld == true
F.analyticsMetricRegistered = F.analyticsMetricRegistered == true
F.relationHeld = false
F.relationEventsSubscribed = false
F.projectionPublishScheduled = false
F.projectionPublishToken = "v3.dps.projection_publish"
F.pendingReplayScheduled = false
F.pendingReplayToken = "v3.dps.pending_replay"

local function Bus() return S.Services and S.Services.CombatEventBusV3 or nil end
local function Analytics() return S.Services and S.Services.CombatAnalyticsV3 or nil end
local function Relation() return S.Services and S.Services.CombatRelationV3 or nil end
local function Domain() return F.Domain end
local trackingPolicyChanging = false

local DAMAGE_TEST_DEADLINE = "v3.dps.damage_test_deadline"
local damageTest

local function PublishDamageTest(reason)
    if S.Events then S.Events:Publish("v3.dps.damage_test", reason) end
end

local function FinishDamageTest(reason, deferPublish)
    local round = damageTest
    if round == nil or round.endedAt ~= nil then return false, "当前没有正在记录的测试" end
    local now = S.NowMs()
    if round.deadline and now >= round.deadline then
        now, reason = round.deadline, "deadline"
    end
    round.endedAt, round.reason = now, reason
    if round.deadline then S.Scheduler:RemoveTask(DAMAGE_TEST_DEADLINE) end
    if not deferPublish then PublishDamageTest(reason) end
    return true
end

local function ScheduleDamageTestDeadline(round)
    local scheduler = S.Scheduler
    local function Expire()
        if damageTest ~= round or round.endedAt ~= nil then return true end
        local remaining = round.deadline - S.NowMs()
        if remaining <= 0 then return FinishDamageTest("deadline") end
        if scheduler:AddOneShot(DAMAGE_TEST_DEADLINE, remaining, Expire, F, "P1", 1) then return true end
        return FinishDamageTest("timer_unavailable")
    end
    return scheduler:AddOneShot(DAMAGE_TEST_DEADLINE, round.deadline - S.NowMs(), Expire, F, "P1", 1)
end

function F:StartDamageTest(seconds)
    if damageTest and damageTest.endedAt == nil then return false, "本轮测试已开启" end
    if self.enabled ~= true or self.analyticsHeld ~= true then return false, "伤害统计尚未就绪" end
    if not self:IsTrackingCategoryEnabled("damage") then return false, "请先开启追踪伤害" end
    if type(seconds) ~= "number" or seconds < 0 or seconds > 60 or seconds % 5 ~= 0 then
        return false, "请选择自由计时或 5～60 秒的计时档位"
    end
    if seconds > 0 then
        local scheduler = S.Scheduler
        if not scheduler or not scheduler.AddOneShot or not scheduler.RemoveTask then return false, "计时器不可用" end
    end
    damageTest = { armedAt = S.NowMs(), durationMs = seconds * 1000, damage = 0 }
    PublishDamageTest("waiting")
    return true
end

function F:GetDamageTest()
    local canStart = self.enabled == true and self.analyticsHeld == true and self:IsTrackingCategoryEnabled("damage")
    local round = damageTest
    if round == nil then return { status = "idle", active = false, canStart = canStart, damage = 0, dps = 0, elapsedMs = 0 } end
    local active = round.endedAt == nil
    local now = round.endedAt or S.NowMs()
    if round.deadline then now = math.min(now, round.deadline) end
    local elapsed = round.startedAt and math.max(0, now - round.startedAt) or 0
    return {
        status = active and (round.startedAt and "running" or "waiting") or "finished",
        active = active, canStart = canStart,
        reason = round.reason, damage = round.damage, elapsedMs = elapsed,
        remainingMs = active and round.durationMs > 0 and math.max(0, round.durationMs - elapsed) or nil,
        dps = elapsed > 0 and round.damage * 1000 / elapsed or 0,
    }
end

-- 采集使用原事件的接收时间和本人身份，与 PVP/PVE 分类及补证重放分开。
local function CaptureDamageTest(fact)
    local round = damageTest
    if round == nil or round.endedAt ~= nil or fact.category ~= "damage" or fact.environmental == true then return end
    local at, amount = tonumber(fact.receivedAt), tonumber(fact.amount)
    if at == nil or at < (round.startedAt or round.armedAt) or (round.deadline and at >= round.deadline) then return end
    local identity = S.Services and S.Services.UnitIdentityV3
    if amount and amount > 0 and amount < math.huge and identity and identity:IsPlayerEndpoint(fact.sourceName, fact.sourceId) then
        round.damage = round.damage + amount
        if round.startedAt == nil then
            round.startedAt = at
            if round.durationMs > 0 then
                round.deadline = at + round.durationMs
                if not ScheduleDamageTestDeadline(round) then FinishDamageTest("timer_unavailable", true) end
            end
            -- 复用下一次统计投影刷新，避免在原生伤害回调内同步重绘悬浮窗。
            return true
        end
    end
end

-- held 只是 DPS 的重试凭证；下游 Demand 才拥有消费者意图。只有本 token 明确不存在且
-- 下游没有待静默故障且事务已结算，才能承认 Core 已代为撤销；查询缺失、nil、异常均不构成释放证据。
local function DependencyCleanupState(service, token)
    if type(service) ~= "table" then return nil end
    local lease = service.Demand or service.demand
    if type(lease) == "table" and lease.needsQuiesce == true then return "pending" end
    -- 提交前已临时投影 Has=false，回滚仍可恢复 token；静默回调也尚未确认资源释放，忙中不能提前清 held。
    if type(lease) == "table" and (lease.transitioning == true or lease.quiescing == true) then return "busy" end
    local queryOwner, query = service, service.HasConsumer
    if type(query) ~= "function" and type(lease) == "table" then queryOwner, query = lease, lease.Has end
    if type(query) ~= "function" then return nil end
    local ok, held = pcall(query, queryOwner, token)
    return ok == true and held == false and "absent" or nil
end

-- 只释放传入的 DPS token，绝不清空共享服务。失败后再读一次 Authority，兼容已撤销
-- 意图才返回失败的幂等边界；仍待 quiesce 的空租约不能被 ReleaseConsumer 的空 token 成功掩盖。
local function ReleaseDependency(service, token, reason, label)
    local state = DependencyCleanupState(service, token)
    if state == "pending" then return false, label .. " requires quiesce" end
    if state == "busy" then return false, label .. " transition in progress" end -- 不让下游空 token 幂等成功吞掉未结算事务。
    if state == "absent" then return true end
    if type(service) ~= "table" or type(service.ReleaseConsumer) ~= "function" then return false, label .. " release unavailable" end
    local ok, err = service:ReleaseConsumer(token, reason)
    if ok ~= true and DependencyCleanupState(service, token) ~= "absent" then return false, err end
    return true
end

local PVP_REFRESH_MS = 50
local PVE_PROJECTION_REFRESH_MS = 400
local PVE_PENDING_REPLAY_MS = 160

local function IsPvpMode()
    return type(F.State)=="table" and string.upper(tostring(F.State.mode or ""))=="PVP"
end

local function ProjectionPublishDelayMs()
    return IsPvpMode() and PVP_REFRESH_MS or PVE_PROJECTION_REFRESH_MS
end

local function PendingReplayDelayMs()
    return IsPvpMode() and PVP_REFRESH_MS or PVE_PENDING_REPLAY_MS
end

function F:_EnsureAnalyticsMetric()
    if self.analyticsMetricRegistered == true then return true end
    local analytics = Analytics()
    if type(analytics) ~= "table" or type(analytics.RegisterMetric) ~= "function" then return false, "combat analytics unavailable" end
    if analytics:GetMetric("dps_core") ~= nil then self.analyticsMetricRegistered = true; return true end
    local ok, err = analytics:RegisterMetric({
        id = "dps_core", title = "DPS Core", category = "core", order = 5, hidden = true,
        factCategories = { "damage", "heal" }, owner = self,
        OnFact = function(_, fact)
            local testChanged = CaptureDamageTest(fact)
            local d = Domain()
            local consumed, meta = false, nil
            if type(d) == "table" and type(d.OnCombatFact) == "function" then consumed, meta = d:OnCombatFact(fact) end
            if consumed == true and type(meta) == "table" and meta.replaySuggested == true then F:SchedulePendingReplay("fact_evidence") end
            if consumed == true or testChanged then F:ScheduleProjectionPublish() end
            return consumed == true
        end,
        Reset = function(_, reason, resetKind)
            -- 采集开关的租约先试切换、存档后接受；此时清理会让保存失败后的回滚永久丢失 pending。
            if trackingPolicyChanging and resetKind == "inactive" then return true end
            -- 新范围必须从空实时排行开始，不能把全员旧行带进自身模式。
            -- 暂停 / 释放指标仍只结束战斗段；永久个人历史由独立 Store 保留。
            if reason == "collection_scope_changed" then return F:ClearStats(reason) end
            local d = Domain()
            if type(d) == "table" and type(d.ResetTransient) == "function" then d:ResetTransient("dps_metric_inactive") end
            return true
        end,
        GetHealth = function()
            local d = Domain()
            return type(d) == "table" and type(d.GetHealth) == "function" and d:GetHealth() or { ok = false }
        end,
    })
    if ok ~= true then return false, err end
    self.analyticsMetricRegistered = true
    return true
end

function F:Initialize()
    local ok, err = self:EnsureStoreLoaded()
    if ok ~= true then return false, err end
    if type(Domain()) ~= "table" then return false, "dps domain unavailable" end
    if type(Analytics()) ~= "table" then return false, "combat analytics unavailable" end
    if type(Relation()) ~= "table" then return false, "combat relation unavailable" end
    return self:_EnsureAnalyticsMetric()
end

function F:_AcquireAnalytics()
    if self.analyticsHeld == true then return true end
    local ok, err = self:_EnsureAnalyticsMetric()
    if ok ~= true then return false, err end
    local analytics = Analytics()
    ok, err = analytics:AcquireStatisticsConsumer("dps_core", "dps_enable")
    if ok ~= true then return false, err end
    self.analyticsHeld = true
    return true
end

function F:_ReleaseAnalytics()
    if self.analyticsHeld ~= true then return true end
    local analytics = Analytics()
    -- 释放失败保留本 Owner 凭证，明确已被 Core 撤销时允许下一轮关闭对齐局部标志。
    local ok, err = ReleaseDependency(analytics, "dps_core", "dps_disable", "combat analytics")
    if ok ~= true then return false, err end
    self.analyticsHeld = false
    return true
end

function F:_AcquireRelation(scope)
    local settings = self.State and self.State.settings
    local kindOnly = scope == "self" and settings ~= nil and settings.trackDamage == false and settings.trackHealing == false
    if self.relationHeld and self.relationKindOnly == kindOnly then return true end
    local relation = Relation()
    if type(relation) ~= "table" or type(relation.AcquireConsumer) ~= "function" then return false, "combat relation unavailable" end
    local ok, err = relation:AcquireConsumer("dps", { purpose = "dps", kindOnly = kindOnly })
    if ok ~= true then return false, err end
    self.relationHeld = true
    self.relationKindOnly = kindOnly
    return true
end

function F:_ReleaseRelation()
    if self.relationHeld ~= true then return true end
    local relation = Relation()
    -- 关系服务的真实 Demand:Has 与 Analytics 公共查询承担相同的本 token 确认证据。
    local ok, err = ReleaseDependency(relation, "dps", "dps_disable", "combat relation")
    if ok ~= true then return false, err end
    self.relationHeld = false
    return true
end

function F:_SubscribeRelationEvents()
    if self.relationEventsSubscribed == true then return true end
    if S.Events == nil or type(S.Events.SubscribeInternal) ~= "function" then return false, "internal event bus unavailable" end
    local subscribed = S.Events:SubscribeInternal("v3.combat_relation.updated", self, function(_, reason)
        if F.enabled == true then F:SchedulePendingReplay("relation:" .. tostring(reason or "updated")) end
    end)
    if subscribed ~= true then return false, "combat relation update subscribe failed" end
    self.relationEventsSubscribed = true
    return true
end

function F:_UnsubscribeRelationEvents()
    if self.relationEventsSubscribed ~= true then return true end
    if S.Events ~= nil and type(S.Events.UnsubscribeInternal) == "function" then S.Events:UnsubscribeInternal("v3.combat_relation.updated", self) end
    self.relationEventsSubscribed = false
    return true
end

function F:ReconcileDemand(before, after, context)
    local beforeCount = tonumber(before and before.count) or 0
    local afterCount = tonumber(after and after.count) or 0
    local rollback = type(context) == "table" and context.rollback == true
    if beforeCount <= 0 and afterCount > 0 then
        if rollback ~= true then
            local d = Domain()
            if type(d) == "table" and type(d.ResetTransient) == "function" then d:ResetTransient("dps_enable") end
        end
        local relationOk, relationErr = self:_AcquireRelation(Analytics():GetCollectionScope())
        if relationOk ~= true then return false, relationErr end
        local relationSubOk, relationSubErr = self:_SubscribeRelationEvents()
        if relationSubOk ~= true then return false, relationSubErr end
        local analyticsOk, analyticsErr = self:_AcquireAnalytics()
        if analyticsOk ~= true then return false, analyticsErr end
        -- 首次统计租约装入角色已保存的采集范围。
        return self:_AcquireRelation(Analytics():GetCollectionScope())
    elseif beforeCount > 0 and afterCount <= 0 then
        local analyticsOk, analyticsErr = self:_ReleaseAnalytics()
        if analyticsOk ~= true then return false, analyticsErr end
        self:_UnsubscribeRelationEvents()
        local relationOk, relationErr = self:_ReleaseRelation()
        if relationOk ~= true then return false, relationErr end
        self:CancelPendingReplay()
    end
    return true
end

if S.Demand == nil or type(S.Demand.Create) ~= "function" then error("Demand unavailable for DPS") end
local lease, leaseErr = S.Demand:Create({
    id = "feature:" .. F.Id,
    owner = F,
    projectionOwner = F,
    projectionConsumersField = "consumers",
    projectionCountField = "consumerCount",
    reconcile = function(_, before, after, context) return F:ReconcileDemand(before, after, context) end,
    quiesce = function()
        local ok = true
        if F:_ReleaseAnalytics() ~= true then ok = false end
        F:_UnsubscribeRelationEvents()
        if F:_ReleaseRelation() ~= true then ok = false end
        -- 各 _Release 只在确认成功后清 held；强制路径失败也必须保留凭证供 needsQuiesce 重试。
        F.busSubscribed = false -- DPS 从不直接拥有 Bus，仅清理旧诊断兼容字段。
        F:CancelProjectionPublish()
        F:CancelPendingReplay()
        if damageTest and damageTest.endedAt == nil then FinishDamageTest("feature_disabled") end
        return ok
    end,
})
if lease == nil then error(leaseErr) end
F.Demand = lease

function F:Enable(reason)
    if self.enabled == true then return true end
    self.enabled = true
    local ok, err = self.Demand:Acquire("runtime", {}, reason or "feature_enable")
    if ok ~= true then self.enabled = false; return false, err end
    return true
end

function F:Disable(reason)
    if self.enabled ~= true then return true end
    local ok, err = self.Demand:Clear(reason or "feature_disable")
    if ok ~= true then return false, err end
    self.enabled = false
    self:CancelProjectionPublish()
    if damageTest and damageTest.endedAt == nil then FinishDamageTest("feature_disabled") end
    return true
end

-- 设置。
local function PublishSettingChanged(key)
    if S.Events ~= nil and type(S.Events.Publish) == "function" then S.Events:Publish("v3.dps.settings", tostring(key or "")) end
end

-- RSUI 持久 Binding 拥有写保护和 MarkDirty 事务；本路径只修改 Domain 设置并发布投影变化。
function F:ApplySettingFromBinding(key, value)
    key = tostring(key or "")
    local ok, err = self:ApplySettingRaw(key, value)
    if ok ~= true then return false, err end
    PublishSettingChanged(key)
    return true
end

-- Command/非 RSUI 调用没有 PersistentSettingBinding，Feature 必须自行排队持久化，写保护/失败时回滚标量；保证两个入口均事务性，正常 UI 不重复 MarkDirty。
function F:SetSettingValue(key, value)
    key = tostring(key or "")
    local dirtyOk, dirtyErr = self:MutateStore(function() return self:ApplySettingRaw(key, value) end, 300, "setting_" .. key)
    if dirtyOk ~= true then return false, dirtyErr or "DPS 设置保存排队失败" end
    PublishSettingChanged(key)
    return true
end

function F:SetMode(value) return self:SetSettingValue("mode", value) end
function F:SetSide(value) return self:SetSettingValue("side", value) end
function F:SetMetric(value) return self:SetSettingValue("metric", value) end
function F:SetDisplayRows(value) return self:SetSettingValue("displayRows", value) end
function F:SetAlwaysShowSelf(value) return self:SetSettingValue("alwaysShowSelf", value == true) end

-- 采集偏好与共享指标租约一起切换；保存或租约失败时恢复旧策略，不留下界面关闭而后台仍采集的状态。
function F:SetTrackingEnabled(category, enabled)
    local key = category == "damage" and "trackDamage" or (category == "healing" and "trackHealing" or nil)
    if key == nil then return false, "unknown tracking category" end
    local loaded, loadErr = self:EnsureStoreLoaded()
    if loaded ~= true then return false, loadErr end
    if self:GetSettings()[key] == (enabled == true) then return true end
    local analytics = Analytics()
    local function RefreshTracking(reason)
        if self.relationHeld then
            local ok, err = self:_AcquireRelation(analytics:GetCollectionScope())
            if not ok then return false, err end
        end
        return analytics:RefreshStatisticsConsumers(reason)
    end
    trackingPolicyChanging = true
    local ok, err = self:MutateStore(function()
        self:GetSettings()[key] = enabled == true
        return RefreshTracking("tracking:" .. category)
    end, 300, "dps_tracking_" .. category)
    if ok ~= true then
        local restored, restoreErr = RefreshTracking("tracking_rollback:" .. category)
        trackingPolicyChanging = false
        if restored ~= true then return false, tostring(err) .. "; tracking rollback: " .. tostring(restoreErr) end
        return false, err
    end
    trackingPolicyChanging = false
    if category == "damage" and enabled ~= true and damageTest and damageTest.endedAt == nil then
        FinishDamageTest("tracking_disabled")
    end
    -- 只截断已关闭类别，另一项仍可用后续证据纠正分类；已累计的排行和永久历史保留。
    local d = Domain()
    if d and not self:IsTrackingCategoryEnabled("damage") and not self:IsTrackingCategoryEnabled("heal") then
        d:ResetTransient("tracking_disabled")
    elseif enabled ~= true and d then
        d:DiscardPendingCategory(category == "healing" and "heal" or "damage")
    end
    if d and d.pendingCount <= 0 then self:CancelPendingReplay() end
    PublishSettingChanged(key)
    return true
end

function F:AddBossName(name)
    local ok, err = self:SetBossName(name)
    if ok == true and S.Events ~= nil and type(S.Events.Publish) == "function" then S.Events:Publish("v3.dps.settings", "bossNames") end
    return ok, err
end

function F:RemoveBossName(name)
    local ok, err = self:DeleteBossName(name)
    if ok == true and S.Events ~= nil and type(S.Events.Publish) == "function" then S.Events:Publish("v3.dps.settings", "bossNames") end
    return ok, err
end

-- Clear 仅清统计；战斗消费端由 Demand 租约拥有，调用后必须继续存在。
function F:ClearStats(reason)
    local d = Domain()
    if type(d) ~= "table" or type(d.ClearStats) ~= "function" then return false, "dps domain unavailable" end
    local ok = d:ClearStats(reason or "user_clear")
    if ok == true and S.Events ~= nil and type(S.Events.Publish) == "function" then
        S.Events:Publish("v3.dps.updated", "clear")
    end
    return ok
end

-- 节流发布投影，让实时统计显示刷新脱离 Native 战斗回调热路径。
function F:ScheduleProjectionPublish()
    if self.projectionPublishScheduled == true then return true end
    if S.Scheduler == nil or type(S.Scheduler.AddOneShot) ~= "function" then
        if S.Events ~= nil and type(S.Events.Publish) == "function" then S.Events:Publish("v3.dps.updated", "fact") end
        return true
    end
    self.projectionPublishScheduled = true
    local delayMs=ProjectionPublishDelayMs()
    local addOneShot=(IsPvpMode() and type(S.Scheduler.AddHighFrequencyOneShot)=="function")
        and S.Scheduler.AddHighFrequencyOneShot or S.Scheduler.AddOneShot
    local ok = addOneShot(S.Scheduler,self.projectionPublishToken,delayMs,function()
        F.projectionPublishScheduled = false
        if S.Events ~= nil and type(S.Events.Publish) == "function" then S.Events:Publish("v3.dps.updated", "fact") end
        return true
    end, self, "P2", 1)
    if ok ~= true then self.projectionPublishScheduled = false end
    return ok
end

function F:CancelProjectionPublish()
    self.projectionPublishScheduled = false
    if S.Scheduler ~= nil and type(S.Scheduler.RemoveTask) == "function" then S.Scheduler:RemoveTask(self.projectionPublishToken) end
    return true
end

function F:SchedulePendingReplay(reason)
    if not self:IsTrackingCategoryEnabled("damage") and not self:IsTrackingCategoryEnabled("heal") then return true end
    if self.pendingReplayScheduled == true then return true end
    local d = Domain()
    if type(d) ~= "table" or type(d.ReplayPending) ~= "function" then return false end
    if S.Scheduler == nil or type(S.Scheduler.AddOneShot) ~= "function" then return false, "scheduler unavailable" end
    self.pendingReplayScheduled = true
    local delayMs=PendingReplayDelayMs()
    local addOneShot=(IsPvpMode() and type(S.Scheduler.AddHighFrequencyOneShot)=="function")
        and S.Scheduler.AddHighFrequencyOneShot or S.Scheduler.AddOneShot
    local ok = addOneShot(S.Scheduler,self.pendingReplayToken,delayMs,function()
        F.pendingReplayScheduled = false
        local replayOk, _, _, _, changed = d:ReplayPending(reason or "evidence")
        if replayOk == true and changed ~= false then F:ScheduleProjectionPublish() end
        return replayOk
    end, self, "P1", 2)
    if ok ~= true then self.pendingReplayScheduled = false end
    return ok
end

function F:CancelPendingReplay()
    self.pendingReplayScheduled = false
    if S.Scheduler ~= nil and type(S.Scheduler.RemoveTask) == "function" then S.Scheduler:RemoveTask(self.pendingReplayToken) end
    return true
end

-- 共享 RSUI 窗口壳使用的窄 Presentation 读模型。
function F:GetWidgetWindowState()
    local value = self.State and self.State.widgetWindow or nil
    local floating = S.RSUI and S.RSUI.FloatingSurface or nil
    local policy = self.WidgetWindowPolicy or {}
    if type(floating) == "table" and type(floating.NormalizeState) == "function" then
        return S.Utils.DeepCopy(floating:NormalizeState(value, policy))
    end
    return S.Utils.DeepCopy(value)
end

function F:SetWidgetWindowState(value, reason)
    if type(value) ~= "table" or type(self.State) ~= "table" then return false, "dps widget window state unavailable" end
    local floating = S.RSUI and S.RSUI.FloatingSurface or nil
    local policy = self.WidgetWindowPolicy or {}
    self.State.widgetWindow = type(floating) == "table" and type(floating.NormalizeState) == "function"
        and floating:NormalizeState(value, policy) or S.Utils.DeepCopy(value)
    return true
end

function F:GetWidgetVisible()
    return type(self.State) == "table" and self.State.widgetVisible == true or false
end

function F:SetWidgetVisible(value, reason)
    return self:MutateStore(function()
        self.State.widgetVisible = value == true
        return true
    end, 250, "dps_widget_" .. tostring(reason or "visibility"), true)
end

function F:Refresh(reason) return true end

-- 投影与命令。
F.Commands = F.Commands or {}
function F.Commands:SetEnabled(enabled, reason)
    return S.FeatureRuntime:ApplyPreferenceTargets({combat_stats=enabled==true,combat_analytics=enabled==true}, reason or "dps_command")
end
function F.Commands:ApplySettingFromBinding(key, value) return F:ApplySettingFromBinding(key, value) end
function F.Commands:MarkStoreDirty(delayMs, reason) return F:MarkStoreDirty(delayMs, reason) end
function F.Commands:Clear(reason) return F:ClearStats(reason) end
function F.Commands:ClearOverview(reason)
    local a,d=Analytics(),Domain()
    if not a or type(a.ResetMetric)~="function" or not d or type(d.ClearStats)~="function" then return false,"战斗总览清空不可用" end
    local ok,err=a:ResetMetric("kills",reason or "user_clear_overview")
    if ok~=true then return false,err end
    return F:ClearStats(reason or "user_clear_overview")
end
function F.Commands:SetMode(mode) return F:SetMode(mode) end
function F.Commands:SetSide(side) return F:SetSide(side) end
function F.Commands:SetMetric(metric) return F:SetMetric(metric) end
function F.Commands:SetDisplayRows(rows) return F:SetDisplayRows(rows) end
function F.Commands:SetAlwaysShowSelf(value) return F:SetAlwaysShowSelf(value) end
function F.Commands:SetTrackingEnabled(category, value) return F:SetTrackingEnabled(category, value) end
function F.Commands:StartDamageTest(seconds) return F:StartDamageTest(seconds) end
function F.Commands:StopDamageTest() return FinishDamageTest("manual") end
function F.Commands:AddBossName(name) return F:AddBossName(name) end
function F.Commands:RemoveBossName(name) return F:RemoveBossName(name) end
function F.Commands:GetActorDetail(request) return F:GetActorDetail(request) end
function F.Commands:SetWidgetWindowState(value, reason) return F:SetWidgetWindowState(value, reason) end
function F.Commands:SetWidgetVisible(value, reason) return F:SetWidgetVisible(value, reason) end


function F:GetActorDetail(request)
    request=type(request)=="table" and request or {}
    local d = Domain()
    if type(d) ~= "table" or type(d.GetActorDetail) ~= "function" then
        return { actor = nil, abilities = {}, counterparts = {}, revision = 0 }
    end
    -- Domain 已复制 actor 与每一行标量，Feature 只装饰本次快照；重复 DeepCopy 会抵消详情缓存收益。
    local detail = d:GetActorDetail(request)
    -- 技能元数据仅为详情展示补充，禁止战斗热路径执行；共享服务有界惰性解析 X2Skill，并缓存成功/失败结果，降低重复详情刷新成本。
    local metadata = S.Services and S.Services.SkillMetadataV3 or nil
    for _, row in ipairs(type(detail.abilities) == "table" and detail.abilities or {}) do
        row.nativeAbilityName=row.name
        if type(metadata) == "table" and type(metadata.GetSkillInfo) == "function" then
            local info = metadata:GetSkillInfo(row.abilityId, row.name)
            if type(info) == "table" then
                row.skillId = info.skillId
                row.iconPath = tostring(info.iconPath or "ui/icon/icon_unknown_item.dds")
                if tostring(info.name or "") ~= "" then row.name = tostring(info.name) end
                row.metadataSource = info.source
            end
        else
            row.skillId = tonumber(row.abilityId)
            row.iconPath = "ui/icon/icon_unknown_item.dds"
        end
    end
    -- 明细只读组合两个 Authority 的投影；无新 Consumer/Getter/持久化写入。
    -- 伤害筛选影响金额，技能的玩家击杀始终覆盖当前统计期；缺技能单列，不借伤害技能猜归属。
    local analytics=Analytics()
    local scores=analytics and analytics:GetMetricProjection("kills",{actorKey=request.actorKey,
        actorName=(detail.actor and detail.actor.name) or request.actorName,killTargetSkillKey=request.killTargetSkillKey}) or {}
    detail.killSkills=scores.skills or {};detail.killRevision=scores.dataRevision or 0
    detail.honorAssistedKills=tonumber(scores.honorAssistedKills) or 0
    detail.skillKillsAvailable=scores.statsAvailable==true
    if not detail.actor and scores.actor then
        detail.actor={key=request.actorKey,name=scores.actor.name,damage=0,heal=0,taken=0,hits=0}
    end
    local byId,byName={},{}
    detail.abilities=detail.abilities or {}
    for _,row in ipairs(detail.abilities) do
        row.kills=0;row.killTargets={}
        local id=tonumber(row.skillId or row.abilityId)
        if id and id>0 then
            if byId[id]==nil then byId[id]=row else byId[id]=false end
        end
        local name=tostring(row.nativeAbilityName or row.name or "")
        if byName[name]==nil then byName[name]=row else byName[name]=false end
    end
    for _,skill in ipairs(detail.killSkills) do
        local row=skill.abilityId and byId[skill.abilityId] or nil
        if not skill.abilityId and skill.key~="__unknown_skill__" and skill.key~="__other_skills__" then row=byName[skill.name] end
        if not row then
            row={key="kill:"..skill.key,name=skill.name,abilityId=skill.abilityId,skillId=skill.abilityId,
                iconPath="ui/icon/icon_unknown_item.dds",amount=0,events=0,killOnly=true}
            detail.abilities[#detail.abilities+1]=row
        end
        row.kills=skill.kills;row.killTargets=skill.targets;row.killSkillKey=skill.key;row.killDetailOmitted=skill.omittedTargets
    end
    return detail
end

function F:GetProjection(request)
    request = type(request) == "table" and request or {}
    local runtime = S.FeatureRuntime and S.FeatureRuntime:GetSnapshot(self.Id) or nil
    local d = Domain()
    local bus = Bus()
    local scope = self.analyticsHeld == true and Analytics():GetCollectionScope() or "none"
    local coverage = "INACTIVE"
    if scope == "self" then
        coverage = "SELF_ONLY"
    elseif type(bus) == "table" then
        if request.liveHealth == true and type(bus.GetCoverageState) == "function" then
            coverage = tostring(bus:GetCoverageState() or coverage)
        elseif type(bus.GetHealth) == "function" then
            local busHealth = bus:GetHealth()
            coverage = type(busHealth) == "table" and tostring(busHealth.coverageState or coverage) or coverage
        end
    end
    local health
    if request.liveHealth == true and type(d) == "table" and type(d.GetLiveHealth) == "function" then
        health = d:GetLiveHealth()
    else
        health = S.Utils.DeepCopy(self:GetHealth())
    end
    local projection = type(d) == "table" and type(d.GetProjection) == "function" and d:GetProjection(request) or nil
    return {
        enabled = runtime ~= nil and runtime.enabled == true or false,
        settings = S.Utils.DeepCopy(self:GetSettings()),
        bossNames = self:GetBossNames(),
        coverageState = coverage,
        busScope = scope,
        projection = projection,
        health = health,
    }
end

function F:GetSettingsProjection()
    return S.Utils.DeepCopy(self:GetSettings() or {})
end

-- 总览是只读组合投影，不新建累计表或 Native Consumer。按精确名字/世界保守连接。
-- PVP/PVE 与模式未定的伤害、承伤相加；共享治疗只取一次，击杀/死亡来自同一采集期。
function F:GetCombatOverview(forRanking)
    local d,a=Domain(),Analytics()
    if not d or not a then return {rows={},revision="unavailable",statsAvailable=false,assistsAvailable=false} end
    local useCandidates=forRanking==true and type(d.GetOverviewCandidates)=="function"
    local canReuse=useCandidates or self.combatOverviewOrdered==true
    -- 先读现有指标版本和开关标量，缓存命中前不得构建/排序击杀列表；缺轻量契约的宿主仍走原投影路径。
    local metric=type(a.GetMetric)=="function" and a:GetMetric("kills") or nil
    local analyticsFeature=S.Features and S.Features.CombatAnalytics
    local countKey=analyticsFeature and type(analyticsFeature.GetStatisticsCountKey)=="function" and analyticsFeature:GetStatisticsCountKey() or "kills"
    if metric and metric.state and analyticsFeature and type(analyticsFeature.IsMetricPreferenceEnabled)=="function" then
        local quickToken=tostring(S.Generation)..":"..tostring(d.revision)..":"..tostring(tonumber(metric.state.revision) or 0)..":"..a:GetCollectionScope()..":"..tostring(analyticsFeature:IsMetricPreferenceEnabled("kills"))..":"..countKey
        if canReuse and self.combatOverviewToken==quickToken then return self.combatOverview end
    end
    local scores=a:GetMetricProjection("kills",{valueKey="kills",includeZero=true,limit=512}) or {}
    local token=tostring(S.Generation)..":"..tostring(d.revision)..":"..tostring(scores.dataRevision)..":"..a:GetCollectionScope()..":"..tostring(scores.statsAvailable)..":"..countKey
    if canReuse and self.combatOverviewToken==token then return self.combatOverview end
    local candidates=useCandidates and d:GetOverviewCandidates() or nil
    local names=candidates and {} or nil
    local hasNameTie=false
    local byKey,rows={},{}
    local function Touch(key,name,side)
        key=string.lower(tostring(key or ""));if key=="" then return nil end
        local row=byKey[key]
        if not row then
            row={key=key,name=tostring(name or key),damage=0,heal=0,taken=0,kills=0,deaths=0,
                assistsAvailable=false,statsAvailable=scores.statsAvailable==true,side=side or "unknown",modeSides={},modeValues={}}
            row.self=a:IsSelfActor(row.name);byKey[key]=row;rows[#rows+1]=row
            row.countAvailable=countKey=="kills"
            if names then
                if names[row.name] then hasNameTie=true end
                names[row.name]=true
            end
        elseif side and row.side~=side then row.side="unknown" end
        return row
    end
    local unresolved=candidates and candidates.unresolved
    for _,mode in ipairs({"PVP","PVE"}) do
        local sides
        if candidates then
            sides=candidates[mode]
        else
            local p=d:GetProjection({mode=mode,metric="damage",displayRows=512,includeZero=true,overview=true})
            sides=p.sides
            unresolved=unresolved or p.unresolved
        end
        for _,side in ipairs({"friendly","enemy","unknown"}) do
            for _,source in ipairs(sides[side].rows or {}) do
                local row=Touch(source.key,source.name,side)
                row.damage=row.damage+(tonumber(source.damage) or 0);row.taken=row.taken+(tonumber(source.taken) or 0)
                row.heal=math.max(row.heal,tonumber(source.heal) or 0)
                row.modeSides[mode]=side
                row.modeValues[mode]={damage=source.damage,taken=source.taken,heal=source.heal}
            end
        end
    end
    local relation=Relation()
    -- 模式未定不等于伤害未发生。共享待确认桶只合并一次，补证重放移走原金额后自然转入对应模式。
    for _,source in ipairs(unresolved and unresolved.rows or {}) do
        if (tonumber(source.damage) or 0)+(tonumber(source.taken) or 0)+(tonumber(source.heal) or 0)>0 then
            local existing=byKey[string.lower(tostring(source.key or ""))]
            local side=existing and existing.side
            if not side then
                local rel=a:IsSelfActor(source.name) and "SELF" or (relation and type(relation.GetRelationAt)=="function" and relation:GetRelationAt(source.name) or "UNKNOWN")
                side=(rel=="SELF" or rel=="FRIENDLY" or rel=="TEAM") and "friendly" or (rel=="OPPONENT" and "enemy" or "unknown")
            end
            local row=Touch(source.key,source.name,side)
            if row then
                row.damage=row.damage+(tonumber(source.damage) or 0);row.taken=row.taken+(tonumber(source.taken) or 0)
                row.heal=math.max(row.heal,tonumber(source.heal) or 0)
                row.modeValues.UNKNOWN={damage=source.damage,taken=source.taken,heal=source.heal}
            end
        end
    end
    for _,source in ipairs(scores.rows or {}) do
        local key=string.lower(tostring(source.key or ""));local side
        if not byKey[key] then
            local rel=a:IsSelfActor(source.name) and "SELF" or (relation and type(relation.GetRelationAt)=="function" and relation:GetRelationAt(source.name,source.lastAt) or "UNKNOWN")
            side=(rel=="SELF" or rel=="FRIENDLY" or rel=="TEAM") and "friendly" or (rel=="OPPONENT" and "enemy" or "unknown")
        end
        local row=Touch(source.key,source.name,side)
        if row then
            row.honorAssistedKills=tonumber(source.honorAssistedKills) or 0
            row.confirmedKills=math.max(0,(tonumber(source.kills) or 0)-row.honorAssistedKills);row.honorParticipations=source.honorParticipations
            row.kills=tonumber(source[countKey]) or 0;row.deaths=tonumber(source.deaths) or 0
            row.countAvailable=countKey=="kills" or (row.self and source[countKey]~=nil)
        end
    end
    -- 同显示名的独立角色会落在页面比较器的相等分支，使用原有输入次序保留并列行表现。
    if hasNameTie then return self:GetCombatOverview() end
    self.combatOverviewToken=token
    self.combatOverviewOrdered=not useCandidates
    self.combatOverview={rows=rows,revision=token,statsAvailable=scores.statsAvailable==true,assistsAvailable=false}
    return self.combatOverview
end

function F:GetHealth()
    local d = Domain()
    local domain = type(d) == "table" and type(d.GetHealth) == "function" and d:GetHealth() or nil
    local bus = Bus()
    local busHealth = type(bus) == "table" and type(bus.GetHealth) == "function" and bus:GetHealth() or nil
    local relation = Relation()
    local relationHealth = type(relation) == "table" and type(relation.GetHealth) == "function" and relation:GetHealth() or nil
    local roster = S.Services and S.Services.TeamRosterV3 or nil
    local rosterHealth = type(roster) == "table" and type(roster.GetHealth) == "function" and roster:GetHealth() or nil
    return {
        ok = self.enabled == true,
        consumers = self.consumerCount,
        busSubscribed = false,
        analyticsHeld = self.analyticsHeld == true,
        busScope = self.analyticsHeld == true and Analytics():GetCollectionScope() or "none",
        relationHeld = self.relationHeld == true,
        classificationPVP = domain and domain.classifiedPVP or 0,
        classificationPVE = domain and domain.classifiedPVE or 0,
        classificationUnknown = domain and domain.classifiedUnknown or 0,
        classificationHeal = domain and domain.classifiedHeal or 0,
        provisional = domain and domain.provisional or 0,
        pendingRows = domain and domain.pendingRows or 0,
        pendingLedgerSlots = domain and domain.pendingLedgerSlots or 0,
        replays = domain and domain.replays or 0,
        replayUpgrades = domain and domain.replayUpgrades or 0,
        replayReclassifications = domain and domain.replayReclassifications or 0,
        pendingEvicted = domain and domain.pendingEvicted or 0,
        unresolvedDamage = domain and domain.unresolvedDamage or 0,
        unresolvedHeal = domain and domain.unresolvedHeal or 0,
        sideUnknownHeal = domain and domain.sideUnknownHeal or 0,
        proxySourceHeals = domain and domain.proxySourceHeals or 0,
        proxySourceHealAmount = domain and domain.proxySourceHealAmount or 0,
        unresolvedTaken = domain and domain.unresolvedTaken or 0,
        droppedNoIdentity = domain and domain.droppedNoIdentity or 0,
        unknownRelations = domain and domain.unknownRelations or 0,
        events = domain and domain.events or 0,
        actors = domain and domain.actors or 0,
        busPrivateRows = busHealth and busHealth.privateRows or 0,
        busGlobalRows = busHealth and busHealth.globalRows or 0,
        busGlobalSelfFiltered = busHealth and busHealth.globalSelfFiltered or 0,
        busCrossHostDuplicates = busHealth and busHealth.globalCrossHostDuplicates or 0,
        busCrossHostPending = busHealth and busHealth.globalCrossHostPending or 0,
        busCrossHostEvicted = busHealth and busHealth.globalCrossHostEvicted or 0,
        busJournalDropped = busHealth and busHealth.journalDropped or 0,
        busFactMutationErrors = busHealth and busHealth.factMutationErrors or 0,
        relationUnits = relationHealth and relationHealth.units or 0,
        relationUnknown = relationHealth and relationHealth.unknown or 0,
        relationEvidenceApplied = relationHealth and relationHealth.evidenceApplied or 0,
        relationConflicts = relationHealth and relationHealth.conflicts or 0,
        teamMembers = rosterHealth and rosterHealth.members or 0,
        teamScans = rosterHealth and rosterHealth.scans or 0,
        teamScanFailures = rosterHealth and rosterHealth.scanFailures or 0,
        teamRetries = rosterHealth and rosterHealth.retries or 0,
        teamRetryStreak = rosterHealth and rosterHealth.retryStreak or 0,
    }
end

local ok, err = Runtime:RegisterImplementation(F.Id, F)
if ok ~= true then error(err) end

-- Core 通过实时 provider 读取健康与运行状态；契约验收在 rs_dps_acceptance.lua，不缓存 Feature 快照。
local providers = S.FeatureHealthProviders
if type(providers) == "table" then
    providers:Register("dps_health", function()
        local feature = S.Features and S.Features.DPS or nil
        return type(feature) == "table" and type(feature.GetHealth) == "function" and feature:GetHealth() or nil
    end)
    providers:Register("dps_runtime_snapshot", function()
        local feature = S.Features and S.Features.DPS or nil
        if type(feature) ~= "table" then return nil end
        return {
            enabled = feature.enabled == true,
            busSubscribed = feature.busSubscribed == true,
            domainVersion = type(feature.Domain) == "table" and (tonumber(feature.Domain.version) or 0) or 0,
        }
    end)
end
