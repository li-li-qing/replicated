-- Replicated Suite · 状态显示追踪管理
-- 作者：Replicated
-- QQ群：1104129461
-- 管理页使用 AuraObservationV3 事实和 StatusTrackingCatalogV3 目录，拥有会话留存、管理投影与追踪命令。
-- Session/筛选不入永久存档；五种视图和悬浮窗各留一份 revision 缓存，避免 live/tracked 互相驱逐后高频重建。
if ReplicatedSuite == nil or ReplicatedSuite.BootError ~= nil then return end
local S=ReplicatedSuite
local F=S.Features and S.Features.BuffDisplay
local Catalog=S.Data and S.Data.StatusTrackingCatalogV3
if type(F)~="table" or type(Catalog)~="table" then return end
F.ManagementProjectionContractVersion=2
F.RetentionContractVersion=1
-- 会话留存只保存“观察到过”的状态，不是暂停 Native/HUD；关闭/重载释放。
-- 每 scope 最多 1024 个身份，达到上限保留最早证据并明确 overflow，不静默淘汰。
local RETAIN_MAX=1024
local RETAIN_TOKEN="management:retained"
local function EmptyCapture(revision,active)
    return {active=active==true,revision=revision or 0,rows={player={},target={}},
        byId={player={},target={}},presentIds={player={},target={}},
        coverage={},count=0,overflow=false,rejectedObservations=0}
end
F.managementFreeze=EmptyCapture(0,false)
local function EmptyListFreeze(revision,active)
    local state=EmptyCapture(revision,active);state.nextOrder=0;return state
end
F.managementListFreeze=EmptyListFreeze(0,false)
local function Copy(value)
    if type(value)~="table" then return value end
    local out={};for key,item in pairs(value) do out[key]=Copy(item) end;return out
end
local function Publish(reason)
    if S.Events and type(S.Events.Publish)=="function" then S.Events:Publish("v3.buff_display.updated",reason) end
end
local function PublishSettings(reason)
    -- tracking.meta 耐久提交后发布设置更新，让已有 CooldownObservationV3 lease 换成新 ID 集合；仅在低频写成功后通知。
    if S.Events and type(S.Events.Publish)=="function" then S.Events:Publish("v3.buff_display.settings",reason or "tracked_cooldown") end
    Publish(reason or "tracked_cooldown")
end
local function Settings() return F.State.settings end

local PLACEMENT_SCOPES = {"player","target"}
local PLACEMENT_BUCKETS = {"buff","debuff","auto"}
local placementFacts, placementFactsRevision = {}, 0
local placementPlayerRows, placementTargetRows
local function CollectPlacementFacts(facts, rows, retained)
    for _, row in ipairs(rows or {}) do
        local category = row.category
        if (not retained or row.confidence ~= "user")
            and (category == "buff" or category == "debuff" or row.classificationSource == "native_lane_conflict") then
            local old = facts[row.id]
            facts[row.id] = old and old ~= category and "unknown" or category
        end
    end
end
local function PlacementFacts()
    local player, target = F.projections.player, F.projections.target
    if placementPlayerRows == player and placementTargetRows == target then return placementFacts, placementFactsRevision end
    placementPlayerRows, placementTargetRows = player, target
    local facts = {}
    CollectPlacementFacts(facts, player)
    CollectPlacementFacts(facts, target)
    -- 倒计时变化不使内置库和已追踪列表重建，只比较当前分类证据。
    for id, category in pairs(facts) do
        if placementFacts[id] ~= category then
            placementFacts, placementFactsRevision = facts, placementFactsRevision + 1
            return placementFacts, placementFactsRevision
        end
    end
    for id in pairs(placementFacts) do
        if facts[id] == nil then
            placementFacts, placementFactsRevision = facts, placementFactsRevision + 1
            break
        end
    end
    return placementFacts, placementFactsRevision
end

local function KnownPlacementCategory(id, facts, retainedCategory)
    local override = Settings().classification[id]
    local entry = Catalog.ByEffectId[id]
    local category = override or facts[id] or retainedCategory or (entry and entry.category)
    if category == "buff" or category == "debuff" then return category end
end

function F:GetTrackedPlacementState(id, scope, category, retainedCategory)
    local index = self:BuildTrackedIndex(Settings())
    local scoped = index[scope]
    id = tonumber(id)
    if not id or not scoped or (category ~= "buff" and category ~= "debuff") then return "unavailable" end
    local known = KnownPlacementCategory(id, PlacementFacts(), retainedCategory)
    if known and known ~= category then return "unavailable" end
    if not F.HasTrackedStatus(scoped, id) then return "untracked" end
    local resolved = F.ResolveTrackedStatusCategory(index, id, known)
    if resolved == "unknown" then return "pending" end
    return resolved == category and "tracked" or "untracked"
end

function F:IsTrackedPlacement(id, scope, category, retainedCategory)
    return self:GetTrackedPlacementState(id, scope, category, retainedCategory) == "tracked"
end

function F:SetTrackedPlacement(id, scope, category, enabled, retainedCategory)
    id = tonumber(id)
    if not id or id <= 0 or id ~= math.floor(id) or id > 2147483647 then return false, "状态 ID 无效" end
    if (scope ~= "player" and scope ~= "target") or (category ~= "buff" and category ~= "debuff") then return false, "状态放置通道无效" end
    local loaded, err = self:EnsureStoreLoaded()
    if not loaded then return false, err end
    enabled = enabled == true
    local known = KnownPlacementCategory(id, PlacementFacts(), retainedCategory)
    if known and known ~= category then
        if enabled then return false, "该状态已确认为 "..(known == "buff" and "Buff" or "Debuff") end
        return true
    end
    if self:IsTrackedPlacement(id, scope, category, retainedCategory) == enabled then return true end
    local index = self:BuildTrackedIndex(Settings())
    local other = scope == "player" and "target" or "player"
    local opposite = category == "buff" and "debuff" or "buff"
    local ok, detail = self:MutateTrackingStore(function()
        local function ReplaceScope(scopeKey, track)
            local scoped = Settings().tracked[scopeKey]
            for _, bucket in ipairs(PLACEMENT_BUCKETS) do
                local list = {}
                for _, old in ipairs(scoped[bucket]) do if old ~= id then list[#list + 1] = old end end
                scoped[bucket] = list
            end
            if track then
                local list = scoped[category]
                if #list >= 1024 then return false, "该追踪通道最多 1024 个状态" end
                list[#list + 1] = id
                table.sort(list)
            end
            return true
        end
        -- 未确认的 ID 可以切换类别，已有的另一追踪范围同时对齐，整个变更一次提交。
        if enabled and not known and F.HasTrackedStatus(index[other], id)
            and (index[other][opposite][id] or not index[other][category][id]) then
            local replaced, why = ReplaceScope(other, true)
            if not replaced then return false, why end
        end
        return ReplaceScope(scope, enabled)
    end, "tracked_placement_"..scope.."_"..category)
    if ok then
        if S.Events and type(S.Events.Publish) == "function" then S.Events:Publish("v3.buff_display.settings", "tracked_placement") end
        self:SyncTrackedProjectionFlags()
    end
    return ok, detail
end
function F:IsUnifiedCooldownTracked(id)
    return self:IsTrackedCooldownId(id,"skill") or self:IsTrackedCooldownId(id,"mate")
end
function F:SetUnifiedCooldownTracked(id,enabled)
    id=tonumber(id)
    if not id or id<=0 or id~=math.floor(id) or id>2147483647 then return false,"技能 ID 无效" end
    local loaded,err=self:EnsureStoreLoaded();if not loaded then return false,err end
    enabled=enabled==true
    if self:IsUnifiedCooldownTracked(id)==enabled then return true end
    local service=S.Services and S.Services.CooldownObservationV3
    if enabled and service and type(service.ValidateSkillId)=="function" then
        local valid,detail=service:ValidateSkillId(id,"skill");if not valid then return false,detail end
    end
    local ok,detail=self:MutateTrackingStore(function()
        for _,kind in ipairs({"skill","mate"}) do
            local list={};for _,old in ipairs(Settings().trackedCooldowns[kind]) do if old~=id then list[#list+1]=old end end
            if enabled and kind=="skill" then if #list>=256 then return false,"冷却追踪达到上限" end;list[#list+1]=id end
            table.sort(list);Settings().trackedCooldowns[kind]=list
        end
        return true
    end,"tracked_local_cooldown")
    if ok then PublishSettings("tracked_local_cooldown") end
    return ok,detail
end
local function Decorate(row, index, facts)
    local known = KnownPlacementCategory(row.id, facts, row.retainedCategory)
    local category = F.ResolveTrackedStatusCategory(index, row.id, known)
    local bucket = category == "unknown" and "auto" or category
    local label = category == "buff" and "Buff" or (category == "debuff" and "Debuff" or "自动")
    local channels, scopes, categories, labels = {}, {}, {}, {}
    for _, scope in ipairs(PLACEMENT_SCOPES) do
        if F.HasTrackedStatus(index[scope], row.id) then
            local text = (scope == "player" and "自身·" or "目标·")..label
            channels[#channels + 1] = {scope=scope, category=bucket, text=text}
            labels[#labels + 1] = text
            scopes[scope], categories[bucket] = true, true
        end
    end
    row.trackedChannels,row.trackedScopes,row.trackedCategories=channels,scopes,categories
    row.tracked=#channels>0
    row.trackedText=row.tracked and table.concat(labels," / ") or "未追踪"
    if #channels==1 then row.trackedBucket=bucket else row.trackedBucket=#channels>1 and "multi" or nil end
    row.category,row.effectType=category,category
    row.effectTypeText=category=="unknown" and "待分类" or label
    if row.scope=="player" then row.scopeText="自己"
    elseif row.scope=="target" then row.scopeText="目标"
    elseif scopes.player and scopes.target then row.scopeText="自己+目标"
    elseif scopes.player then row.scopeText="自己"
    elseif scopes.target then row.scopeText="目标"
    else row.scopeText="未追踪" end
    local meta=S.Services and S.Services.BuffMetadataV3
    if meta and type(meta.GetCached)=="function" then
        local info=meta:GetCached(row.id)
        if info then
            -- 展示名优先采用 BuffMetadataV3 的客户端本地化结果，静态 Catalog/SkillEffects 名称仅作 fallback 和搜索种子。
            -- 这里只 peek 缓存，不改 ID/分类/追踪，也不持久化 Native 名称；原延迟队列每批最多 8 项。
            if type(info.name)=="string" and info.name~="" then row.name=info.name end
            if (row.iconPath==nil or row.iconPath=="") and type(info.iconPath)=="string" then row.iconPath=info.iconPath end
        end
    end
    row.name=tostring(row.name or row.id);row.timeText=row.timeText or "--"
    return row
end
function F:GetManagementFreezeState()
    local frozen=self.managementFreeze
    return {active=frozen.active,capturedAt=frozen.capturedAt,targetIdentity=frozen.targetIdentity,
        revision=frozen.revision,coverage=Copy(frozen.coverage),count=frozen.count or 0,
        mode="retain_observed",overflow=frozen.overflow,rejectedObservations=frozen.rejectedObservations,
        capacityPerScope=RETAIN_MAX}
end
local function InvalidateManagement()
    F.managementCache=nil;F.managementCaches={}
end
function F:GetManagementListFreezeState()
    local state=self.managementListFreeze
    return {active=state.active,revision=state.revision,count=state.count,overflow=state.overflow,capacityPerScope=RETAIN_MAX}
end
local ObserveCapture
function F:SetManagementListFrozen(value)
    -- 冻结的是删除/重排：新状态继续追加，失效行留在原位便于追踪。
    -- 使用已取得的 Aura 事实和现有刷新通道，不暂停 HUD，不写永久 Store；解冻丢弃本次名单。
    local previous=self.managementListFreeze;local active=value==true
    if previous.active==active then return true end
    if active and self.enabled~=true then return false,"请先启用状态显示" end
    if active then
        local coverage=self.coverage or {}
        if not ((coverage.player and coverage.player.available==true) or (coverage.target and coverage.target.available==true)) then
            return false,"当前状态尚未取得，无法冻结列表"
        end
    end
    local state=EmptyListFreeze(previous.revision+1,active)
    if active then
        local initial={}
        for _,scope in ipairs({'player','target'})do
            ObserveCapture(state,scope,self.projections[scope],(self.coverage or {})[scope],S.NowMs and S.NowMs()or 0)
            for _,row in ipairs(state.rows[scope])do initial[#initial+1]=row end
        end
        -- 初次冻结沿用 ID 排序；以后无论新 ID 大小或追踪开关，都只追加到已有名单之后。
        table.sort(initial,function(a,b)if a.id~=b.id then return a.id<b.id end;return tostring(a.key)<tostring(b.key)end)
        for order,row in ipairs(initial)do row.listOrder=order end
    end
    self.managementListFreeze=state
    if self.enabled and (self.consumerCount or 0)>0 then self:ReconcileLanes()end
    InvalidateManagement();Publish(active and "management_list_frozen" or "management_list_unfrozen")
    return true
end
function F:ClearFrozenRows()
    if self.clearingManagementCapture then return true end
    local previous=self.managementFreeze
    self.managementFreeze=EmptyCapture((previous.revision or 0)+1,false)
    -- 留存是显式消费者，隐藏页面不停止；停止/Feature关闭/重载才释放。
    -- Demand在清空消费者的回调里也调用此函数，先置空会话并使用重入门，禁止递归Release。
    if self.Demand and self.Demand:Has(RETAIN_TOKEN) then
        self.clearingManagementCapture=true
        local released,err=self:ReleaseConsumer(RETAIN_TOKEN)
        self.clearingManagementCapture=false
        if released~=true then self.managementFreeze=previous;InvalidateManagement();return false,err end
    end
    InvalidateManagement()
    -- 此入口也用于 Demand 清理。只有仍有消费者时才重调原 aura 任务；绝不创建独立留存任务。
    if self.enabled and (self.consumerCount or 0)>0 then self:ReconcileLanes() end
    Publish("management_unfreeze")
    return true
end
function F:DropFrozenRows(_id)
    -- 取消追踪只改变用户选择，不删除已观察事实；清空记录是单独明确命令。
    return true
end
ObserveCapture=function(state,scope,rows,coverage,at)
    if not state.active or not state.rows[scope] then return false end
    local changed=false;local oldCoverage=state.coverage[scope] or {}
    state.coverage[scope]=Copy(coverage or {available=false,complete=false,reliable=false})
    -- 读失败不等于 Buff 消失：保留原事实，报告当前源不可读，不制造“已结束”的结论。
    if type(rows)=="table" then
        local seen={};local index=state.byId[scope]
        local presentIds=state.presentIds[scope]
        for _,raw in ipairs(rows) do
            local id=tonumber(raw.id)
            if id and id>0 then
                seen[id]=true;local row=index[id]
                if not row then
                    if #state.rows[scope]<RETAIN_MAX then
                        row=Copy(raw);row.scope=scope;row.frozen=true;row.present=true
                        row.firstSeenAt=at;row.lastSeenAt=at;row.timeText="已留存";row.capturedAt=at
                        if state.nextOrder~=nil then state.nextOrder=state.nextOrder+1;row.listOrder=state.nextOrder end
                        index[id]=row;state.rows[scope][#state.rows[scope]+1]=row;state.count=state.count+1;changed=true
                        presentIds[#presentIds+1]=id
                    else
                        if not state.overflow then changed=true end
                        state.overflow=true;state.rejectedObservations=math.min(2147483647,state.rejectedObservations+1)
                    end
                else
                    if row.present~=true then
                        row.present=true;presentIds[#presentIds+1]=id;changed=true
                    end
                    -- 时间/层数保留初次捕获值，lastSeenAt单独更新；不因倒计时每50ms重排整份历史。
                    -- 后续再观察到新图标/正确分类时补全；同scope+ID跨目标复用，避免无限目标身份缓存。
                    for _,key in ipairs({"name","iconPath","category","detectionSource","confidence","sourceMask"}) do
                        local value=raw[key]
                        if value~=nil and value~="" and row[key]~=value then row[key]=value;changed=true end
                    end
                    row.lastSeenAt=at
                end
            end
        end
        -- 扫描不完整/不可读时“未看见”不等于“已消失”，只保留观察到的证据。
        if coverage and coverage.complete==true and coverage.reliable==true then
            -- 只检查仍可能消失的状态。历史行留在 byId，重新出现时再加入当前名单。
            for i=#presentIds,1,-1 do
                local id=presentIds[i]
                if not seen[id] then
                    index[id].present=false
                    presentIds[i]=presentIds[#presentIds]
                    presentIds[#presentIds]=nil
                    changed=true
                end
            end
        end
    end
    if state.overflow then state.coverage[scope].complete=false end
    local currentCoverage=state.coverage[scope]
    if oldCoverage.available~=currentCoverage.available or oldCoverage.complete~=currentCoverage.complete
        or oldCoverage.reliable~=currentCoverage.reliable then changed=true end
    state.capturedAt=state.capturedAt or at
    if changed then state.revision=state.revision+1 end
    return changed
end
function F:ObserveManagementRows(scope,rows,coverage,at)
    -- 两种会话入口共用有界去重/留存规则，各自开关与缓存代际独立；实时 HUD 从不消费这些旧行。
    local listChanged=ObserveCapture(self.managementListFreeze,scope,rows,coverage,at)
    local captureChanged=ObserveCapture(self.managementFreeze,scope,rows,coverage,at)
    return listChanged or captureChanged
end
function F:CaptureManagementFreeze()
    local aura=S.Services and S.Services.AuraObservationV3
    if type(aura)~="table" or type(aura.GetSnapshot)~="function" then return false,"共享 Aura 服务不可用" end
    local token="buff_display:management_freeze"
    local held,err=aura:AcquireConsumer(token,{purpose="management_capture"})
    if held~=true then return false,err end
    local previous=self.managementFreeze
    if not previous.active then self.managementFreeze=EmptyCapture((previous.revision or 0)+1,true) end
    -- 先读入有界暂存，双方读取均失败时不破坏已有留存；临时 lease 始终释放。
    -- 后续状态由原 aura lane / 事件边继续调用 ObserveManagementRows，不依赖 UI 是否正显示本页。
    local captured={};local count=0
    local ok,captureErr=pcall(function()
        for _,scope in ipairs({"player","target"}) do
            local raw,readErr=aura:GetSnapshot(scope,{buff=true,debuff=true,hidden=true,limit=128,ttlMs=0,forceRefresh=true})
            if type(raw)=="table" then
                local map,meta=aura:GetStatusMap(raw,{buff=true,debuff=true,hidden=true})
                local rows,coverage=self.ProjectStatusMap(map,meta,{showBuffs=true,showDebuffs=true,
                    classification=Settings().classification},scope,384,self:BuildTrackedIndex(Settings()))
                coverage.buffCount=raw.buff and raw.buff.count or 0;coverage.debuffCount=raw.debuff and raw.debuff.count or 0
                coverage.hiddenCount=raw.hidden and raw.hidden.count or 0
                captured[scope]={rows=rows,coverage=coverage,at=raw.at};if coverage.available then count=count+1 end
            else captured[scope]={coverage={available=false,complete=false,reliable=false,error=tostring(readErr)}} end
        end
    end)
    local released,releaseErr=aura:ReleaseConsumer(token)
    if not ok or released==false or count==0 then
        self.managementFreeze=previous
        return false,tostring(not ok and captureErr or released==false and releaseErr or "自己/目标状态均不可读，保留原记录")
    end
    for _,scope in ipairs({"player","target"}) do local v=captured[scope];self:ObserveManagementRows(scope,v.rows,v.coverage,v.at) end
    InvalidateManagement()
    if self.enabled and self.Demand and not self.Demand:Has(RETAIN_TOKEN) then
        local acquired,acquireErr=self:AcquireConsumer(RETAIN_TOKEN)
        if acquired~=true then self.managementFreeze=previous;InvalidateManagement();return false,acquireErr end
    end
    if self.enabled and (self.consumerCount or 0)>0 then self:ReconcileLanes() end
    Publish("management_capture")
    return true,"持续留存中：已记录 "..tostring(self.managementFreeze.count).." 条。新出现的状态会加入，消失后仍保留；HUD 继续实时更新。"
end
function F:ResetManagementCapture()
    -- 明确清空当前会话历史但保持捕获开关；与再次点击启用幂等命令区分，防止误丢证据。
    local active=self.managementFreeze.active
    self.managementFreeze=EmptyCapture(self.managementFreeze.revision+1,active);InvalidateManagement()
    Publish("management_capture_reset")
    return true,active and "记录已清空，继续留存随后观察到的状态。" or "记录已清空。"
end

-- 渲染只提交 ID；可取消 one-shot 向 BuffMetadataV3 分批请求，每批最多 8 个、队列最多 64。页面隐藏/销毁即取消。
local META_TASK="v3_buff_management_metadata"
F.managementMetadata={active=false,queue={},pending={},queued=0,revision=0,batches=0,generation=0}
function F:SetManagementPageActive(active,token)
    -- 大页面和小窗各持有元数据消费者；隐藏任一不能停止另一方。
    -- 限定两种token，防止任意视图创建无限引用；仅最后释放才取消批处理，旧bool调用默认page。
    token=token=="widget" and "widget" or "page"
    local m=self.managementMetadata;m.consumers=m.consumers or {}
    if active==true then m.consumers[token]=true else m.consumers[token]=nil end
    local was=m.active;m.active=next(m.consumers)~=nil
    if was==m.active then return true end
    m.generation=m.generation+1;m.revision=m.revision+1;InvalidateManagement()
    if not m.active then
        if S.Scheduler and type(S.Scheduler.RemoveTask)=="function" then S.Scheduler:RemoveTask(META_TASK) end
        m.queue={};m.pending={};m.queued=0;m.scheduled=false
    end
    return true
end

F.cooldownManagementActive=F.cooldownManagementActive==true
function F:SetCooldownManagementActive(active)
    active=active==true
    if self.cooldownManagementActive==active then return true end
    self.cooldownManagementActive=active
    -- 只有技能 CD 视图可见才持管理页 Demand；事件仅发现自身 Skill ID，真实计时来自 GetCooldown/GetMateCooldown。
    -- 最后 Consumer 释放回收两任务及临时缓存，保留 Store 收藏。
    if self.enabled==true and (tonumber(self.consumerCount) or 0)>0 and type(self.ReconcileLanes)=="function" then return self:ReconcileLanes() end
    return true
end
function F:QueueManagementMetadata(id)
    local m=self.managementMetadata;local service=S.Services and S.Services.BuffMetadataV3
    id=tonumber(id)
    -- 有界计数区分绑定/生命周期问题与 Native 图标不可用；此渲染边沿不打印日志，也不读取 tooltip。
    m.requests=math.min(2147483647,(m.requests or 0)+1)
    if not m.active then m.inactiveSkips=math.min(2147483647,(m.inactiveSkips or 0)+1);return false end
    if not id or not service or type(service.GetInfo)~="function" then return false end
    if type(service.HasCached)=="function" and service:HasCached(id,true) then
        m.cacheSkips=math.min(2147483647,(m.cacheSkips or 0)+1);return true
    end
    local cached=type(service.GetCached)=="function" and service:GetCached(id) or nil
    if cached and type(cached.iconPath)=="string" and cached.iconPath~="" then return true end
    if m.pending[id] or m.queued>=64 then return true end
    m.queue[#m.queue+1]=id;m.pending[id]=true;m.queued=m.queued+1
    return self:_ScheduleManagementMetadata()
end
function F:_ScheduleManagementMetadata()
    local m=self.managementMetadata
    if m.scheduled or not m.active or m.queued==0 then return true end
    if not S.Scheduler or type(S.Scheduler.AddOneShot)~="function" then return false end
    local generation=m.generation
    local ok=S.Scheduler:AddOneShot(META_TASK,50,function()
        -- 调度器取消之后已取出的旧回调也不得消费重新打开页面的队列。
        if generation~=m.generation then return true end
        m.scheduled=false
        if not m.active then return true end
        local meta=S.Services and S.Services.BuffMetadataV3
        for _=1,math.min(8,m.queued) do
            local id=table.remove(m.queue,1);m.pending[id]=nil;m.queued=m.queued-1
            if meta and type(meta.GetInfo)=="function" then meta:GetInfo(id,true) end
        end
        m.batches=m.batches+1;m.revision=m.revision+1
        InvalidateManagement();Publish("management_metadata")
        F:_ScheduleManagementMetadata();return true
    end,self,"P3",1)
    m.scheduled=ok==true
    return ok==true
end
local function CatalogRow(entry)
    -- 缓存peek不触发Native；真正读取由页面可见行的延迟队列发起，禁止393+行逐帧查询。
    local meta=S.Services and S.Services.BuffMetadataV3
    local info=entry.kind=="effect" and meta and type(meta.GetCached)=="function" and meta:GetCached(entry.id) or nil
    -- 目录静态 name 只做未解析 fallback；一旦客户端 Tooltip 已缓存，优先展示当前 RU
    -- 构建返回的真实名称，避免静态英文/旧译名继续覆盖 Native 本地化名称。
    local displayName=(info and type(info.name)=="string" and info.name~="") and info.name or entry.name
    return {id=entry.id,key=entry.key,name=displayName,category=entry.category,iconPath=info and info.iconPath or "",
        detectionSource=entry.tags.hidden and "hidden" or (entry.tags.special_rule and "special_rule" or "normal"),
        confidence=entry.confidence,scope="catalog",timeText="--",kind=entry.kind}
end
function F:GetLibraryPacks()
    local rows={}
    for _,key in ipairs(Catalog.PackOrder) do
        local pack=Catalog.Packs[key]
        rows[#rows+1]={key=key,name=pack.name,count=pack.count,description=pack.description}
    end
    return rows,Catalog.version
end
local function Matches(row,options)
    local filter=options.filter or "all"
    if options.scope and options.scope~="all" and row.scope~=options.scope then return false end
    if (filter=="buff" or filter=="debuff") and row.category~=filter then return false end
    if filter=="tracked_buff" and not (row.tracked and type(row.trackedCategories)=="table" and row.trackedCategories.buff==true) then return false end
    if filter=="tracked_debuff" and not (row.tracked and type(row.trackedCategories)=="table" and row.trackedCategories.debuff==true) then return false end
    if filter=="auto" and not (row.category=="unknown" or (type(row.trackedCategories)=="table" and row.trackedCategories.auto==true)) then return false end
    if filter=="hidden" and row.detectionSource~="hidden" then return false end
    if filter=="untracked" and row.tracked then return false end
    if filter=="tracked" and not row.tracked then return false end
    if filter=="player" or filter=="target" then
        if row.scope=="tracked" or row.scope=="catalog" then
            if not (type(row.trackedScopes)=="table" and row.trackedScopes[filter]==true) then return false end
        elseif row.scope~=filter then return false end
    end
    local query=tostring(options.query or ""):lower()
    return query=="" or row.name:lower():find(query,1,true)~=nil or tostring(row.id):find(query,1,true)~=nil
end
local function CooldownRevision(service)
    if not service then return 0 end
    if type(service.GetRevision)=="function" then return service:GetRevision() end
    local health=type(service.GetHealth)=="function" and service:GetHealth()
    return type(health)=="table" and tonumber(health.revision) or 0
end

local function IndexCooldownRows(service)
    local byKind={skill={},mate={}}
    for _,row in ipairs(service:GetTrackedRows() or {}) do
        local byId=byKind[row.kind]
        if byId and row.id and not byId[row.id] then byId[row.id]=row end
    end
    return byKind
end

function F:GetManagementProjection(options)
    options=type(options)=="table" and options or {}
    local view=options.view or "live"
    if view~="live" and view~="frozen" and view~="tracked" and view~="library" and view~="cooldowns" then view="live" end
    local frozen=self.managementFreeze
    local listFreeze=self.managementListFreeze
    -- 小窗有明确“当前/留存”两个入口；保留旧页面live随冻结切换的兼容行为。
    if view=="live" and not listFreeze.active and frozen.active and options.preserveLive~=true and options.compact~=true then view="frozen" end
    local revision=(view=="live" and (listFreeze.active and ("retained_list:"..listFreeze.revision) or self.revision)) or (view=="frozen" and frozen.revision) or Catalog.version
    local metaService=S.Services and S.Services.BuffMetadataV3
    local metaRevision=metaService and type(metaService.GetRevision)=="function" and metaService:GetRevision() or 0
    local cooldownService=S.Services and S.Services.CooldownObservationV3
    local pack=view=="library" and Catalog.Packs[options.pack or "all"]
    local needsCooldown=view=="cooldowns" or pack and pack.hasCooldowns and options.compact~=true
    local cooldownRevision=needsCooldown and CooldownRevision(cooldownService) or 0
    local facts, factsRevision=nil,0
    if view~="cooldowns" then facts,factsRevision=PlacementFacts() end
    local key=table.concat({view,tostring(options.filter or "all"),tostring(options.sort or "tracked"),tostring(factsRevision),
        tostring(options.query or ""),tostring(options.scope or "all"),tostring(options.pack or "all"),tostring(self.settingsRevision),tostring(revision),tostring(self.managementMetadata.revision),tostring(metaRevision),tostring(cooldownRevision),tostring(options.compact==true)},"|")
    -- 页面 live 与悬浮窗 tracked 是独立消费者。单槽缓存会使两者交错时每 50ms 重建 393 行。
    -- 固定八槽（含悬浮窗当前/留存/追踪）、每槽单查询，既阻止热路径整库复制，也避免任意筛选字符串形成无限缓存。
    self.managementCaches=self.managementCaches or {}
    -- 同为 tracked 时，页面筛选与悬浮窗全量选择也不能共用一槽；仅允许固定 widget 标识。
    local cacheSlot=(options.cacheOwner=="widget" and (view=="tracked" or view=="live" or view=="frozen")) and (view.."_widget") or view
    local cached=self.managementCaches[cacheSlot]
    if cached and cached.key==key then return cached.rows,key,cached.coverage end
    local rows={};local index=self:BuildTrackedIndex(Settings())
    if view=="tracked" then
        local seen={};local tracked=Settings().tracked or {}
        for _,scope in ipairs({"player","target"}) do
            local scoped=type(tracked[scope])=="table" and tracked[scope] or {}
            for _,category in ipairs({"buff","debuff","auto"}) do
                for _,id in ipairs(scoped[category] or {}) do
                    if not seen[id] then
                        seen[id]=true;local entry=Catalog.ByEffectId[id]
                        local row=entry and CatalogRow(entry) or {id=id,key="effect:"..id,name=tostring(id),detectionSource="normal",category="unknown"}
                        row.scope="tracked";rows[#rows+1]=Decorate(row,index,facts)
                    end
                end
            end
        end
    elseif view=="library" then
        local cooldownRows
        for _,entry in ipairs(pack and pack.entries or {}) do
            if entry.kind=="effect" then
                rows[#rows+1]=Decorate(CatalogRow(entry),index,facts)
            elseif options.compact~=true then
                local row=CatalogRow(entry)
                row.scopeText=entry.kind=="mate" and "坐骑/宠物 CD" or "自身 CD"
                row.effectTypeText="技能 CD";row.tracked=self:IsTrackedCooldownId(entry.id,entry.kind);row.timeText="未追踪"
                row.trackedText=row.tracked and "已追踪" or "未追踪"
                if row.tracked and cooldownService and type(cooldownService.GetTrackedRows)=="function" then
                    cooldownRows=cooldownRows or IndexCooldownRows(cooldownService)
                    local cd=cooldownRows[entry.kind][entry.id]
                    if cd then
                        row.timeText=cd.timeText;row.timeLeft=cd.timeLeft;row.iconPath=cd.iconPath or row.iconPath
                        row.active=cd.active;row.mateType=cd.mateType;row.authority=cd.authority
                    end
                end
                rows[#rows+1]=row
            end
        end
    elseif view=="cooldowns" then
        local runtimeRows=cooldownService and type(cooldownService.GetTrackedRows)=="function" and select(1,cooldownService:GetTrackedRows()) or nil
        if type(runtimeRows)=="table" and #runtimeRows>0 then
            local mateActive={}
            for _,runtime in ipairs(runtimeRows) do if runtime.kind=="mate" and runtime.active==true then mateActive[runtime.id]=true end end
            for _,runtime in ipairs(runtimeRows) do
                -- 自动发现的 skill 桶是 ID 候选来源，不是坐骑归属结论。用户选为 mate 后只展示
                -- 对应的真实 mate 行；显式同时追踪自身和坐骑时仍保留两个独立选择。
                local hiddenCandidate=runtime.kind=="skill" and runtime.automatic==true
                    and not self:IsTrackedCooldownId(runtime.id,"skill") and self:IsTrackedCooldownId(runtime.id,"mate")
                -- 自身已有真实正读数、坐骑没有正读数时，不能把自身候选隐藏。
                -- 保留证据和显式纠正入口；不自动迁移用户选择，也不把自身倒计时伪装成坐骑冷却。
                local sourceMismatch=hiddenCandidate and runtime.active==true and not mateActive[runtime.id]
                hiddenCandidate=hiddenCandidate and not sourceMismatch and options.compact~=true
                if not hiddenCandidate then
                    local row=Copy(runtime)
                    row.sourceMismatch=sourceMismatch==true
                    row.key="cooldown:"..tostring(runtime.kind)..":"..tostring(runtime.id)
                    row.effectTypeText="技能 CD";row.category="cooldown";row.tracked=self:IsTrackedCooldownId(row.id,row.kind)
                    row.scopeText=runtime.kind=="mate" and (runtime.mateType==1 and "坐骑 CD" or runtime.mateType==2 and "战斗宠物 CD" or "坐骑/宠物 CD")
                        or (row.tracked and "自身 CD" or runtime.automatic and "自动发现" or "自身 CD")
                    row.trackedText=row.tracked and "已追踪" or "未追踪（自动识别）"
                    rows[#rows+1]=row
                end
            end
        else
            for _,kind in ipairs({"skill","mate"}) do
                for _,id in ipairs(Settings().trackedCooldowns[kind] or {}) do
                    local entry=Catalog.ByKey["cooldown:"..kind..":"..id]
                    local row=entry and CatalogRow(entry) or {id=id,key="cooldown:"..kind..":"..id,name=tostring(id),kind=kind}
                    row.scopeText=kind=="mate" and "坐骑/宠物 CD" or "自身 CD";row.effectTypeText="技能 CD"
                    row.tracked=true;row.trackedText="已追踪";row.timeText="等待运行时";rows[#rows+1]=row
                end
            end
        end
    else
        local source=view=="frozen" and frozen.rows or (listFreeze.active and listFreeze.rows or self.projections)
        local retainedFacts = {}
        if source ~= self.projections then
            CollectPlacementFacts(retainedFacts, source.player, true)
            CollectPlacementFacts(retainedFacts, source.target, true)
        end
        for _,scope in ipairs(PLACEMENT_SCOPES) do
            for _,raw in ipairs(source[scope] or {}) do
                local row=Copy(raw);row.scope=scope;row.retainedCategory=retainedFacts[row.id]
                rows[#rows+1]=Decorate(row,index,facts)
            end
        end
    end
    if options.compact==true then
        -- 同一个 ID 只占一行；当前自身/目标时间各自保留，不借用上一目标或留存快照补“当前”列表。
        local merged,byId={},{}
        for _,raw in ipairs(rows) do
            if view=="cooldowns" or (raw.kind~="skill" and raw.kind~="mate" and Matches(raw,options)) then
                local row=byId[raw.id]
                if not row then row=Copy(raw);row.key=(view=="cooldowns" and "cooldown:local:" or "effect:")..raw.id;row.observedTimes={};byId[raw.id]=row;merged[#merged+1]=row end
                if raw.listOrder and (not row.listOrder or raw.listOrder<row.listOrder)then row.listOrder=raw.listOrder end
                if view=="cooldowns" then
                    if raw.active==true or row.active~=true and raw.ready==true then
                        row.timeText,row.timeLeft,row.remainingMs,row.active,row.ready=raw.timeText,raw.timeLeft,raw.remainingMs,raw.active,raw.ready
                        row.iconPath=raw.iconPath or row.iconPath;row.source=raw.source
                    end
                    row.tracked=self:IsUnifiedCooldownTracked(raw.id);row.scopeText="本机 CD"
                elseif view=="live" then
                    if raw.scope=="player" or raw.scope=="target" then row.observedTimes[raw.scope]=raw.timeText or "--" end
                end
            end
        end
        if view=="live" then
            for _,row in ipairs(merged) do
                local own,target=row.observedTimes.player,row.observedTimes.target
                if own=="--" or own=="" then own="未知"end
                if target=="--" or target=="" then target="未知"end
                row.timeText=(own and ("自身 "..own) or "")..(own and target and " / " or "")..(target and ("目标 "..target) or "")
            end
        end
        rows=merged
    end
    local filtered={};for _,row in ipairs(rows) do if Matches(row,options) then filtered[#filtered+1]=row end end
    local sort=view=="live" and listFreeze.active and "listOrder" or options.sort or "tracked" -- 新项追加，追踪操作不重排已有行。
    table.sort(filtered,function(a,b)
        if sort=="listOrder" and a.listOrder~=b.listOrder then return (a.listOrder or math.huge)<(b.listOrder or math.huge)end
        if sort=="tracked" and a.tracked~=b.tracked then return a.tracked==true end
        if sort=="category" and a.category~=b.category then return tostring(a.category)<tostring(b.category) end
        if sort=="source" and a.scopeText~=b.scopeText then return tostring(a.scopeText)<tostring(b.scopeText) end
        if sort=="name" and a.name~=b.name then return a.name<b.name end
        if sort=="time" and a.timeLeft~=b.timeLeft then return (tonumber(a.timeLeft) or math.huge)<(tonumber(b.timeLeft) or math.huge) end
        if a.id~=b.id then return a.id<b.id end
        return tostring(a.key)<tostring(b.key)
    end)
    local coverage=view=="frozen" and frozen.coverage or (view=="live" and (listFreeze.active and listFreeze.coverage or self.coverage) or {})
    self.managementCaches[cacheSlot]={key=key,rows=filtered,coverage=coverage}
    return filtered,key,coverage
end
-- 每次导入从 validate 记录阶段和数量，Core 耐久保存/回读后才标 committed。失败不能沿用上次成功记录；不复制目录或配置。
F.LibraryIntegrationPatch="status-library-durable-3" -- Core 在磁盘中完整保留长 ID 序列。
function F:ImportBuiltinPack(key,newOnly)
    key=tostring(key or "")
    self.libraryImportAttempts=(self.libraryImportAttempts or 0)+1
    local attempt={pack=key,attempt=self.libraryImportAttempts,ok=false,stage="validate",newOnly=newOnly==true}
    self.lastLibraryImport=attempt
    local function Failed(reason)
        attempt.error=tostring(reason or "导入失败")
        if S.DiagnosticsManager and type(S.DiagnosticsManager.Emit)=="function" then
            S.DiagnosticsManager:Emit("error","buff_display","BUFF_LIBRARY_IMPORT_FAILED",attempt.error,
                {pack=key,attempt=attempt.attempt,stage=attempt.stage,result=Copy(attempt.result)})
        elseif type(S.RecordLog)=="function" then S.RecordLog("error","buff_display","BUFF_LIBRARY_IMPORT_FAILED "..key.." "..attempt.stage.." "..attempt.error) end
        return false,attempt.error,Copy(attempt.result)
    end
    local pack=Catalog.Packs[key]
    if not pack then return Failed("未知内置包") end
    if #pack.entries==0 then return Failed("当前内置库暂无可导入条目") end
    attempt.stage="prepare"
    local loaded,loadErr=self:EnsureStoreLoaded();if loaded~=true then return Failed(loadErr) end
    local result={included=#pack.entries,buff=0,debuff=0,auto=0,cooldown=0,existing=0,rejected=0}
    attempt.result=result
    -- 导入依次写 inactive player/target/meta，再提交 manifest；四次物理写入是两阶段提交，不应改回旧单表。
    -- 任一 inactive 失败保留上一代，只有 manifest 成功才标 committed。
    local ok,err=self:MutateTrackingStore(function()
        attempt.stage="mutate"
        local settings=Settings();local index=self:BuildTrackedIndex(settings)
        local since=newOnly==true and (settings.library.importedPacks[key] or 0) or -1
        local function AddEffect(scope,category,id)
            local scoped=settings.tracked[scope];local list=scoped[category]
            if F.HasTrackedStatus(index[scope], id) then result.existing=result.existing+1;return true end
            if #list>=1024 then result.rejected=result.rejected+1;return false,"内置包超过追踪容量，本次整体未写入" end
            list[#list+1]=id;result[category]=result[category]+1;return true
        end
        for _,entry in ipairs(pack.entries) do
            if entry.introducedVersion>since then
                local category=entry.category
                if category~="buff" and category~="debuff" then category="auto" end
                if entry.kind=="effect" then
                    for _,scope in ipairs({"player","target"}) do
                        local added,addErr=AddEffect(scope,category,entry.id);if added~=true then return false,addErr end
                    end
                else
                    local list=settings.trackedCooldowns[entry.kind];local exists=false
                    for _,id in ipairs(list) do if id==entry.id then exists=true break end end
                    if exists then result.existing=result.existing+1
                    elseif #list>=256 then result.rejected=result.rejected+1;return false,"内置包超过追踪容量，本次整体未写入"
                    else list[#list+1]=entry.id;result.cooldown=result.cooldown+1 end
                end
            end
        end
        for _,scope in ipairs({"player","target"}) do for _,category in ipairs({"buff","debuff","auto"}) do table.sort(settings.tracked[scope][category]) end end
        table.sort(settings.trackedCooldowns.skill);table.sort(settings.trackedCooldowns.mate)
        settings.library.catalogVersion=Catalog.version;settings.library.importedPacks[key]=Catalog.version
        attempt.stage="commit"
        return true
    end,"builtin_pack:"..key)
    if ok~=true then return Failed(err) end
    attempt.ok=true;attempt.stage="committed"
    self.trackedIndex=self:BuildTrackedIndex(Settings());self:SyncTrackedProjectionFlags()
    -- 成功结果来自持久化事务之后的真实选择，不以实时出现数量冒充导入数。
    result.total=0
    for _,scope in ipairs({"player","target"}) do for _,category in ipairs({"buff","debuff","auto"}) do result.total=result.total+#Settings().tracked[scope][category] end end
    -- 成功提交后立即刷新 Runtime 的 skill/mate 集合；失败事务绝不发布，防止内存/磁盘错代。
    if result.cooldown>0 then PublishSettings("tracked_cooldown_import") else Publish("builtin_pack_import") end
    return true,string.format("已保存：新增追踪通道 Buff %d / Debuff %d / 自动识别 %d / CD %d；已有 %d，状态通道合计 %d。",result.buff,result.debuff,result.auto,result.cooldown,result.existing,result.total),result
end
function F:SetTrackedCooldownId(id,kind,enabled)
    id=tonumber(id)
    if (kind~="skill" and kind~="mate") or not id or id<=0 or id~=math.floor(id) or id>2147483647 then return false,"冷却技能 ID/类型无效" end
    -- Aura/Effect ID 不能当 Skill ID 写入 trackedCooldowns。启用先让 CooldownObservationV3 校验：已知 Effect-only 拒绝，未收录但可能有效的 RU Skill ID 可探测。
    -- 删除不验身份，历史误填项仍能清理。
    if enabled then
        local cooldown=S.Services and S.Services.CooldownObservationV3 or nil
        if type(cooldown)=="table" and type(cooldown.ValidateSkillId)=="function" then
            local valid,detail=cooldown:ValidateSkillId(id,kind)
            if valid~=true then return false,detail or "该 ID 不是可追踪的技能 ID" end
        end
    end
    -- tracking.meta 只存冷却选择和分类/库元数据；实时 CD 读数归 CooldownObservationV3。
    local ok,err=self:MutateTrackingStore(function()
        local list={};for _,value in ipairs(Settings().trackedCooldowns[kind] or {}) do if value~=id then list[#list+1]=value end end
        if enabled then if #list>=256 then return false,"冷却追踪达到上限" end;list[#list+1]=id end
        table.sort(list);Settings().trackedCooldowns[kind]=list;return true
    end,"tracked_cooldown")
    if ok==true then PublishSettings("tracked_cooldown") end
    return ok,err
end
function F:GetManagementHealth()
    -- 发现数、收藏数、Native 活动数分别取证。player/target 六通道总数仅兼容旧诊断，不是去重后的状态数量。
    local trackedSettings=Settings().tracked
    local player={buff=#trackedSettings.player.buff,debuff=#trackedSettings.player.debuff,auto=#trackedSettings.player.auto}
    local target={buff=#trackedSettings.target.buff,debuff=#trackedSettings.target.debuff,auto=#trackedSettings.target.auto}
    local cooldown=S.Services and S.Services.CooldownObservationV3
    local cooldownHealth=cooldown and type(cooldown.GetHealth)=="function" and cooldown:GetHealth() or nil
    return {contract=self.ManagementProjectionContractVersion,cooldownRuntime=type(cooldownHealth)=="table" and ("native_v"..tostring(cooldownHealth.version or 1)) or "unavailable",cooldown=cooldownHealth,freeze=self:GetManagementFreezeState(),
        tracked={
            player=player,target=target,
            buff=player.buff+target.buff,debuff=player.debuff+target.debuff,auto=player.auto+target.auto,
            channelTotal=player.buff+player.debuff+player.auto+target.buff+target.debuff+target.auto,
        },
        classification=S.Services.StatusClassificationV3:GetHealth(),
        catalog=Catalog:GetHealth(),lastImport=Copy(self.lastLibraryImport),
        -- 诊断以 manifest generation/slot 和一次性 legacyMigration 为准，不能用旧主 Store 的 loadStatus 判断当前故障。
        persistence=type(self.GetTrackingPersistenceHealth)=="function" and self:GetTrackingPersistenceHealth() or nil,
        -- 只读已有解析结果/返回形态，用于区分未调度、Native未提供图标、界面未更新。
        -- GetHealth绝不触发新的tooltip读取；采样表有界，不能把整份tooltip正文塞进诊断。
        libraryPatch=self.LibraryIntegrationPatch,
        metadata={requests=self.managementMetadata.requests or 0,cacheSkips=self.managementMetadata.cacheSkips or 0,
            inactiveSkips=self.managementMetadata.inactiveSkips or 0,queued=self.managementMetadata.queued,batches=self.managementMetadata.batches,active=self.managementMetadata.active,
            resolver=S.Services.BuffMetadataV3 and type(S.Services.BuffMetadataV3.GetHealth)=="function" and S.Services.BuffMetadataV3:GetHealth() or nil}}
end
F.Commands.CaptureManagementFreeze=function() return F:CaptureManagementFreeze() end
F.Commands.SetManagementListFrozen=function(_,value) return F:SetManagementListFrozen(value) end
F.Commands.ClearManagementFreeze=function() return F:ClearFrozenRows() end
F.Commands.ResetManagementCapture=function() return F:ResetManagementCapture() end
F.Commands.ImportBuiltinPack=function(_,key,newOnly) return F:ImportBuiltinPack(key,newOnly) end
F.Commands.SetTrackedCooldownId=function(_,id,kind,enabled) return F:SetTrackedCooldownId(id,kind,enabled) end
F.Commands.SetTrackedPlacement=function(_,id,scope,category,enabled,retainedCategory) return F:SetTrackedPlacement(id,scope,category,enabled,retainedCategory) end
F.Commands.SetUnifiedCooldownTracked=function(_,id,enabled) return F:SetUnifiedCooldownTracked(id,enabled) end

-- 只读 revision 供导入预览防陈旧提交，不暴露 Store/私有缓存。
function F:GetManagementSettingsRevision() return tonumber(self.settingsRevision) or 0 end
