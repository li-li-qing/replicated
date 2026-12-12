-- Replicated Suite · 团队牺牲之舞与标记
-- 作者：Replicated
-- QQ群：1104129461
-- 牺牲之舞独立于职责Feature，保留原视觉Store身份/schema，不复制Aura/团队事实，职责开关不能控制视觉消费者。
-- 永久子Store仅含用户选择与稳定标记身份，名单/Aura/Native窗口事实临时。
-- 候选发现靠名单边沿与10s安全扫描，仅Spelldance候选读共享AuraObservationV3；Domain无Tick/逐帧Native。屏幕投影归rs_v3_team_sac_overlay.lua。
-- 标记恢复为有界1.1s串行队列，遵守X2Unit:SetOverHeadMarker官方1000ms冷却，每次写后验证再下一次。
if ReplicatedSuite == nil or ReplicatedSuite.BootError ~= nil then return end
local S = ReplicatedSuite
local P = S.Persistence
local factory = S.FeatureSliceFactory
if type(factory) ~= "table" or type(P) ~= "table" then return end
-- 独立总开关由 FeatureRuntime 拥有；持久视觉配置仍在原 STORE_ID，
-- 通用空状态 Store 只满足 Feature 生命周期装配，不另存 sacEnabled/savedMarks。
local Feature = factory.NewFeature("combat_sac_highlight", {
    state = {}, default = {},
    apiDependencies = { "X2Unit:GetTargetAbilityTemplates", "X2Unit:UnitBuffCount", "X2Unit:UnitBuff", "X2Unit:GetOverHeadMarker", "X2Unit:SetOverHeadMarker" },
    read = function() return {}, "ready" end,
})

local STORE_ID = "v3.combat.team_tools.visuals"
local STORE_SCHEMA = 2 -- schema2 只表达“新安装默认开启牺牲之舞”的默认语义变化；物理 key/owner/savedMarks 形状不变，旧 schema1 用户选择必须迁移保留。
local LEGACY_SCHEMA = 1 -- schema1 历史默认是 sacEnabled=false；即使 Framework2 曾把 false 省略，迁移也必须恢复为 false，不能被 schema2 默认 true 覆盖。
local ROSTER_TOKEN = "combat_team_tools:sac_roster"
local AURA_TOKEN = "combat_team_tools:sac_aura"
local CANDIDATE_TASK = "v3_team_tools_sac_candidates"
local AURA_TASK = "v3_team_tools_sac_aura"
local AURA_EDGE_TASK = "v3_team_tools_sac_aura_edge"
local MARK_RESTORE_TASK = "v3_team_tools_marker_restore"
local SPELLEDANCE_ABILITY_INDEX = 14
local MAX_ROSTER = 100
local MAX_AURAS = 96
local MAX_SAVED_MARKS = 16
local ACTIVE_STALE_MS = 2500
local MARKER_FALLBACK_MAX = 8

-- ID 来自用户参考项目的精确 RU/旧版证据；仅提供身份，AuraObservationV3 仍是唯一读取权威。
local SAC_BUFF_IDS = {
    [30098] = true,
    [30137] = true,
    [30141] = true,
    [30142] = true,
}

local V = {
    version = 2, -- Domain 运行语义不变，仅 Store 默认/迁移契约升代；候选扫描、Aura/Marker Authority 与任务频率保持原实现。
    state = { sacEnabled = true, savedMarks = {} }, -- 新安装/真正空 Store 默认开启；旧 schema1 明确关闭或历史缺失 false 会在迁移边界保留关闭。
    loaded = false,
    running = false,
    rosterHeld = false,
    auraHeld = false,
    candidateCount = 0,
    candidates = {},
    active = {},
    activeCount = 0,
    rosterRevision = 0,
    scanFailures = 0,
    lastError = nil,
    markerStatus = "idle",
    markerError = nil,
    markerQueued = 0,
    markerApplied = 0,
    markerSkipped = 0,
    restoreQueue = nil,
    restoreIndex = 0,
    restorePending = nil,
    eventOwner = {},
}
Feature.TeamVisuals = V

local function DeepCopy(value)
    if S.Utils ~= nil and type(S.Utils.DeepCopy) == "function" then return S.Utils.DeepCopy(value) end
    if type(value) ~= "table" then return value end
    local out = {}
    for key, child in pairs(value) do out[key] = DeepCopy(child) end
    return out
end

local function NowMs()
    return math.max(0, tonumber(S.NowMs and S.NowMs()) or 0)
end

local function Trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
end

local function MarkerMax()
    local value = tonumber(rawget(_G, "MAX_OVER_HEAD_MARKER"))
    if value == nil or value < 1 or value ~= math.floor(value) then return MARKER_FALLBACK_MAX end
    return math.min(64, math.floor(value))
end

local function NormalizeSavedMarks(source)
    local out, seenName, seenMarker = {}, {}, {}
    for _, row in ipairs(type(source) == "table" and source or {}) do
        if #out >= MAX_SAVED_MARKS then break end
        local name = Trim(type(row) == "table" and row.name or nil)
        local marker = tonumber(type(row) == "table" and row.markerIndex or nil)
        if marker ~= nil then marker = math.floor(marker) end
        if name ~= "" and #name <= 96 and marker ~= nil and marker >= 1 and marker <= MarkerMax()
            and seenName[name] ~= true and seenMarker[marker] ~= true then
            seenName[name], seenMarker[marker] = true, true
            out[#out + 1] = { name = name, markerIndex = marker }
        end
    end
    table.sort(out, function(a, b)
        if a.markerIndex ~= b.markerIndex then return a.markerIndex < b.markerIndex end
        return a.name < b.name
    end)
    return out
end

local function NormalizeState(value, missingSacDefault) -- Store canonical/default 的唯一业务归一入口；第二参数只在 schema migration 边界表达历史默认差异，不读取 Runtime/UI。
    value = type(value) == "table" and value or {}
    local sacEnabled
    if value.sacEnabled == nil then
        sacEnabled = missingSacDefault == true -- schema2/空 Store 缺失值=新默认 true；schema1 历史缺失值=false，避免升级强行打开用户原关闭状态。
    else
        sacEnabled = value.sacEnabled == true -- 显式 true/false 永远优先，Transport 会负责跨 SaveData 保留 false；Domain 不接受 0/1 猜测布尔。
    end
    return {
        sacEnabled = sacEnabled,
        -- 缺字段保持nil，历史schema1/2指纹不被新默认值改写；getter才回退原50ms。
        sacRefreshMs = tonumber(value.sacRefreshMs) and math.max(1,math.min(60000,math.floor(tonumber(value.sacRefreshMs)))) or nil,
        savedMarks = NormalizeSavedMarks(value.savedMarks),
    }
end

local function NormalizeHistoricalSchema1(value) -- 只供 schema1 integrity/migration 复原；历史默认 false 是兼容 Authority，不允许未来维护为了“统一默认”删除。
    return NormalizeState(value, false)
end

local function NormalizeCurrentState(value) -- schema2 当前 canonical 与新用户默认统一为 true；已有显式 false 仍保持 false。
    return NormalizeState(value, true)
end

if P:GetStore(STORE_ID) == nil then
    local store, err = P:RegisterV3Store({
        id = STORE_ID,
        owner = "v3.combat_team_tools.visuals", -- 保持 schema1 已发布 owner 字符串不变；owner 属于 Persistence metadata 身份，随意改名会让旧用户同 key 存档触发 metadata mismatch/Fence。schema2 只升级默认语义，不迁移 owner。
        scope = P.Scope.Account,
        lifetime = P.Lifetime.Permanent,
        schemaVersion = STORE_SCHEMA, -- schema2 不换 key；仅让 Persistence 能区分“旧默认 false”与“新默认 true”，避免升级兼容歧义。
        legacySchemaVersion = LEGACY_SCHEMA, -- 直接上一代 schema1 可迁移；更旧无此 Store 的用户会走 empty/default true，不伪造历史数据。
        key = P.V3KeyPrefix .. "combat_team_tools_visuals",
        budget = { maxDepth = 4, maxNodes = 160, maxStringBytes = 2048, maxEntriesPerTable = 48 },
        default = function() return NormalizeCurrentState(nil) end, -- 只有物理 Store 真正为空时才获得新默认 true；已有用户绝不经过这个默认覆盖旧选择。
        get = function() return NormalizeCurrentState(V.state) end, -- Feature State 是业务 Authority，Persistence 只取 detached canonical 快照；候选/Aura Runtime 状态不落盘。
        apply = function(value) V.state = NormalizeCurrentState(value) end, -- Apply 只更新持久偏好，Start/StopSacObservation 仍由 Feature 生命周期拥有，Load 本身不偷偷启动 Consumer。
        migrate = function(value, storedSchema)
            if tonumber(storedSchema) ~= nil and tonumber(storedSchema) < STORE_SCHEMA then return NormalizeHistoricalSchema1(value) end -- schema1 升级时缺失 sacEnabled 必须按历史 false；显式 true 继续 true。
            return NormalizeCurrentState(value) -- 当前 canonical/get 调用不带 storedSchema，显式值稳定；真正空 Store 不走 migrate。
        end,
        rebuildCanonicalForIntegrity = function(decoded, _stampedFingerprint, _currentCanonical, raw)
            local meta = type(raw) == "table" and raw.__rsmeta or nil -- schema1 的历史 default 与 schema2 不同，Integrity v4 必须能先精确重建旧 canonical 再迁移，不能先用新默认制造假 mismatch。
            if type(meta) ~= "table" or tonumber(meta.schema) ~= LEGACY_SCHEMA then return nil end -- 仅 schema1 有资格使用历史 default=false；schema2/future mismatch 继续 fail-closed。
            local historical = NormalizeHistoricalSchema1(decoded) -- 候选没有信任权，Core 会用原 stamped fingerprint 精确比对；这里不按“看起来像旧档”直接放行。
            return historical, historical -- 第二返回值让 Core/迁移继续基于已认证的旧逻辑值，防止 missing=false 被 schema2 default=true 改写。
        end,
        allowIntegrityUpgrade = true, -- 只允许上面的 exact historical candidate 通过 Core 旧指纹证明后重盖；未知损坏仍保持 write fence。
    })
    if store == nil then error(err or "team tools visuals store register failed") end
end

local function Mutate(reason, fn, options)
    if type(fn) ~= "function" then return false, "team visual mutation required" end
    options = type(options) == "table" and options or {}
    return P:MutateStore(STORE_ID, function()
        local ok, err = fn(V.state)
        if ok == false then return false, err end
        V.state = NormalizeCurrentState(V.state)
        return true
    end, {
        delayMs = tonumber(options.delayMs) or 300,
        durable = options.durable == true,
        reason = tostring(reason or "team_visual_mutation"),
    })
end

local function Publish(reason, activeChanges)
    V.visualRevision = (tonumber(V.visualRevision) or 0) + 1
    if S.Events ~= nil and type(S.Events.Publish) == "function" then
        S.Events:Publish(Feature.UpdateTopic, tonumber(Feature.Authority and Feature.Authority.revision) or 0,
            "team_visuals:" .. tostring(reason or "updated"), activeChanges)
    end
end

local function TeamRoster()
    return S.Services and S.Services.TeamRosterV3 or nil
end

local function Aura()
    return S.Services and S.Services.AuraObservationV3 or nil
end

local function HasSpelldance(unitToken)
    if S.Api == nil or type(S.Api.CallCapability) ~= "function" then return false, "api_unavailable" end
    local ok, templates, err = S.Api:CallCapability("X2Unit:GetTargetAbilityTemplates", rawget(_G, "X2Unit"), "GetTargetAbilityTemplates", unitToken)
    if ok ~= true or type(templates) ~= "table" then return false, tostring(err or "ability_templates_unavailable"), templates end
    -- 冷启动/不可查看的职业常返回空表；它不是“无舞蹈天赋”的证据。
    -- 三槽必须完整才判定职业，原生返回只冻结在本模块有界诊断中，不加入永久配置。
    local matched = false
    for index = 1, 3 do
        local value = tonumber(type(templates[index]) == "table" and templates[index].index or nil)
        if value == nil then return false, "ability_templates_incomplete", templates end
        if value == SPELLEDANCE_ABILITY_INDEX then matched = true end
    end
    return matched, nil, templates
end

local function SameIdentitySet(left, right)
    left, right = type(left) == "table" and left or {}, type(right) == "table" and right or {}
    local leftCount, rightCount = 0, 0
    for token, row in pairs(left) do
        leftCount = leftCount + 1
        local other = right[token]
        if type(other) ~= "table" or tostring(other.name or "") ~= tostring(row.name or "") then return false end
    end
    for _ in pairs(right) do rightCount = rightCount + 1 end
    return leftCount == rightCount
end

local function EnsureAuraTask()
    if S.Scheduler == nil or type(S.Scheduler.AddTask) ~= "function" then return false, "Scheduler unavailable" end
    if V.running ~= true or V.candidateCount <= 0 then
        S.Scheduler:RemoveTask(AURA_TASK)
        return true
    end
    -- 稳定候选更新不得替换周期任务，否则反复名单边沿重置 elapsed/pending，Buff 安全扫描可能一直推迟。
    -- 已存在任务保留调度器自己的手动暂停/熔断状态；停止模块时仍由 Quiesce 回收。
    if S.Scheduler.tasks and S.Scheduler.tasks[AURA_TASK] ~= nil then return true end
    local ok = S.Scheduler:AddTask(AURA_TASK, 1200, function()
        if V.running == true then Feature:ScanSacAuras("safety") end
    end, false, Feature, "P2", 1)
    if ok == true and type(S.Scheduler.SetTaskModule) == "function" then S.Scheduler:SetTaskModule(AURA_TASK, Feature.Id, true) end
    return ok == true, ok == true and nil or "Sac Aura safety task failed"
end

local CLASS_SLICE_TASK="v3_team_tools_sac_candidate_slice"
local BUFF_SLICE_TASK="v3_team_tools_sac_buff_slice"
local TARGET_TASK="v3_team_tools_sac_target"
local CLASS_SLICE,BUFF_SLICE=4,2

local function NextSlice(task,callback)
    local scheduler=S.Scheduler
    local add=scheduler and (scheduler.AddHighFrequencyOneShot or scheduler.AddOneShot)
    if not add or not add(scheduler,task,1,callback,Feature,"P2",1) then return false end
    if scheduler.SetTaskModule then scheduler:SetTaskModule(task,Feature.Id,true) end
    return true
end

local function CandidateSlice(job)
    if V.classJob~=job or not V.running then return true end
    local roster=TeamRoster()
    local revision=roster:GetRosterBounds()
    if revision~=job.revision then return Feature:ScanSacCandidates("roster_updated") end
    local last=math.min(job.limit,job.index+CLASS_SLICE-1)
    for index=job.index,last do
        local token,name=roster:GetMemberAt(index)
        if token and token~="" then
            local matched,err,templates=HasSpelldance(token)
            if V.classJob~=job then return true end
            job.evidence.members[index]={unitToken=token,name=name,matched=matched,error=err,templates=DeepCopy(templates)}
            if matched then
                local old=V.candidates[token]
                local row=old and old.name==name and old or {unitToken=token,name=name,refreshBuffs=true}
                job.candidates[token]=row
                job.order[#job.order+1]=row
                job.byName[name]=row
            elseif err then job.failures=job.failures+1 end
        end
    end
    job.index=last+1
    if last<job.limit then
        if NextSlice(CLASS_SLICE_TASK,function() return CandidateSlice(job) end) then return true end
        V.classJob=nil
        return false,"Sac candidate slice unavailable"
    end
    V.classJob=nil
    local changed=not SameIdentitySet(V.candidates,job.candidates)
    local previousError=V.lastError
    local removed = {}
    for token,row in pairs(V.lastMatched or {}) do
        local current=job.candidates[token]
        if not current or current.name~=row.name then V.lastMatched[token]=nil end
    end
    for token,row in pairs(V.active) do
        local current=job.candidates[token]
        if not current or current.name~=row.name then
            V.active[token]=nil
            V.activeCount=V.activeCount-1
            removed[token]=false
            changed=true
        end
    end
    V.candidates,V.candidateOrder,V.candidateByName=job.candidates,job.order,job.byName
    V.candidateCount,V.rosterRevision=#job.order,job.revision
    V.scanFailures,V.candidateScan=job.failures,job.evidence
    V.lastError=job.failures>0 and ("职业读取失败 "..job.failures.." 人；其余成员继续使用") or nil
    local ok,err=EnsureAuraTask()
    if not ok then V.lastError=err end
    if changed or previousError~=V.lastError then Publish(job.reason,removed) end
    if V.candidateCount>0 then return Feature:ScanSacAuras("candidate_scan") end
    return true
end

function Feature:ScanSacCandidates(reason)
    if not V.running then return true end
    local roster=TeamRoster()
    if not roster or not roster.GetRosterBounds then return false,"TeamRosterV3 unavailable" end
    local revision,count=roster:GetRosterBounds()
    if V.classJob and V.classJob.revision==revision then return true end
    if revision~=V.rosterRevision then
        local removed={}
        for token,row in pairs(V.active) do
            if not roster:MatchesMember(token,row.name) then
                V.active[token]=nil;V.activeCount=V.activeCount-1;removed[token]=false
            end
        end
        if next(removed) then Publish("roster_changed",removed) end
        if not V.running or (V.classJob and V.classJob.revision==revision) then return true end
    end
    local job={revision=revision,limit=math.min(count,MAX_ROSTER),index=1,candidates={},order={},byName={},failures=0,
        reason=reason or "candidate_scan",evidence={at=NowMs(),reason=reason,rosterCount=count,rosterRevision=revision,
            members={},truncated=count>MAX_ROSTER}}
    V.classJob=job
    return CandidateSlice(job)
end

local ScheduleAuraEdge
function Feature:GetSacPriorityTarget()
    if not V.running or V.candidateCount == 0 then return nil end
    if V.candidateCount == 1 and V.candidates.player then return nil end
    if V.targetDirty then
        local ok, name = S.Api:CallCapability("X2Unit:UnitName", X2Unit, "UnitName", "target")
        V.targetName = ok and name or nil
        V.targetDirty = false
    end
    local row = V.candidateByName and V.candidateByName[V.targetName]
    return row and row.unitToken
end

local function PriorityRows()
    local rows = {}
    local player = V.candidates.player
    if player then rows[1] = player end
    local target = V.candidates[Feature:GetSacPriorityTarget()]
    if target and target ~= player then rows[#rows + 1] = target end
    return rows
end

local function IsCurrentCandidate(row)
    if V.candidates[row.unitToken] ~= row then return false end
    local roster = TeamRoster()
    if V.rosterRevision == roster:GetRosterBounds() then return true end
    return roster:MatchesMember(row.unitToken, row.name)
end

local function BuffSlice(job)
    if V.buffJob~=job or not V.running then return true end
    local aura=Aura()
    local now=NowMs()
    local reads,visits=0,0
    local changes
    -- 连续切目标可插队，但两个优先批次之间至少给名单游标一个批次。
    if job.priorityPending and not job.lastWasPriority then
        job.lead,job.leadIndex=PriorityRows(),1
        job.priorityPending=nil
    end
    job.lastWasPriority=job.leadIndex<=#job.lead
    while reads<BUFF_SLICE and visits<BUFF_SLICE+2 do
        visits=visits+1
        local row
        local priority=job.leadIndex<=#job.lead
        if priority then
            row=job.lead[job.leadIndex];job.leadIndex=job.leadIndex+1
        else
            row=job.order[job.index];job.index=job.index+1
        end
        if not row then break end
        local token=row.unitToken
        if (priority or not job.seen[token]) and IsCurrentCandidate(row) then
            job.seen[token]=true
            reads=reads+1
            local id,coverage=aura:FindUnitBuffId(token,SAC_BUFF_IDS,MAX_AURAS,100,row.refreshBuffs)
            if V.buffJob~=job or not V.running then return true end
            if IsCurrentCandidate(row) then
                row.refreshBuffs=false
                job.evidence.members[token]={matched=id~=nil,effectId=id,coverage=coverage}
                local previous=V.active[token]
                if id then
                    if previous then previous.verifiedAt=now
                    else V.active[token]={unitToken=token,name=row.name,verifiedAt=now} end
                    V.lastMatched=V.lastMatched or {}
                    local matched=V.lastMatched[token]
                    if matched and matched.name==row.name then matched.at=now
                    else V.lastMatched[token]={name=row.name,at=now} end
                    if not previous then
                        V.activeCount=V.activeCount+1
                        changes=changes or {}
                        changes[token]=row.name
                    end
                else
                    local uncertain=not coverage or not coverage.available or not coverage.reliable
                    if uncertain then job.failures=job.failures+1 end
                    if previous and (not uncertain or now-previous.verifiedAt>ACTIVE_STALE_MS) then
                        V.active[token]=nil;V.activeCount=V.activeCount-1
                        changes=changes or {}
                        changes[token]=false
                    end
                end
            end
        end
    end
    if changes then Publish(job.reason,changes) end
    if V.buffJob~=job then return true end
    if job.index<=#job.order or job.leadIndex<=#job.lead then
        if NextSlice(BUFF_SLICE_TASK,function() return BuffSlice(job) end) then return true end
        V.buffJob=nil
        return false,"Sac Buff slice unavailable"
    end
    V.buffJob=nil
    if job.targetOnly then
        V.targetScan=job.evidence
    else
        V.auraScan=job.evidence
        if job.failures>0 then V.lastError="Sac Aura 读取失败 "..job.failures.." 个候选；短暂保留最近已验证状态"
        elseif V.scanFailures<=0 then V.lastError=nil end
    end
    if job.again then return ScheduleAuraEdge() end
    return true
end

function Feature:ScanSacAuras(reason)
    if not V.running or V.candidateCount<=0 then return true end
    if V.buffJob then
        if reason~="safety" then V.buffJob.again=true end
        if reason=="buff_update" then V.buffJob.priorityPending=true end
        return true
    end
    local aura=Aura()
    if not aura or type(aura.FindUnitBuffId)~="function" then return false,"AuraObservationV3 unavailable" end
    if not V.targetEvents then V.targetDirty=true end
    local lead=PriorityRows()
    local job={order=V.candidateOrder,index=1,seen={},lead=lead,leadIndex=1,reason=reason or "aura_scan",
        failures=0,evidence={at=NowMs(),reason=reason,members={}}}
    V.buffJob=job
    return BuffSlice(job)
end

local function TargetChanged()
    V.targetDirty = true
    if V.buffJob then V.buffJob.priorityPending = true; return end
    if V.candidateCount == 0 or (V.candidateCount == 1 and V.candidates.player) then return end
    if S.Scheduler.tasks[TARGET_TASK] then return end
    NextSlice(TARGET_TASK, function()
        if not V.running then return end
        if V.buffJob then V.buffJob.priorityPending = true; return end
        local row = V.candidates[Feature:GetSacPriorityTarget()]
        if not row then return end
        local job = { order={}, index=1, seen={}, lead={row}, leadIndex=1, reason="target_changed", targetOnly=true,
            failures=0, evidence={at=NowMs(),reason="target_changed",members={}} }
        V.buffJob = job
        return BuffSlice(job)
    end)
end

-- 完整 TXT 投影只能读缓存，不 Acquire/Initialize/改职责/强制采样；报表包含整条链路而非仅 Runtime.enabled。
function Feature:DescribeDiagnosticDetail()
    local roster, aura = TeamRoster(), Aura()
    local scheduler = S.Scheduler
    local overlay = S.UIV3 and S.UIV3.TeamSacOverlay
    return DeepCopy({projection=self:GetProjection(),settings=V.state,loaded=V.loaded,rosterHeld=V.rosterHeld,auraHeld=V.auraHeld,
        candidateScan=V.candidateScan or {available=false,reason="not_scanned"},auraScan=V.auraScan or {available=false,reason="not_scanned"},targetScan=V.targetScan,
        candidates=V.candidates,lastMatched=V.lastMatched,roster=roster and roster:GetSnapshot(),
        rosterHealth=roster and roster.GetHealth and roster:GetHealth(),auraHealth=aura and aura.GetHealth and aura:GetHealth(),
        scheduler=scheduler and scheduler.GetHealth and scheduler:GetHealth(),backlog=scheduler and scheduler.DescribeBacklog and scheduler:DescribeBacklog(),
        overlay=overlay and overlay:Describe(),expectedBuffIds=SAC_BUFF_IDS,
        limits={roster=MAX_ROSTER,candidates=MAX_ROSTER,classPerSlice=CLASS_SLICE,buffsPerSlice=BUFF_SLICE,auras=MAX_AURAS,staleMs=ACTIVE_STALE_MS}})
end

function Feature:GetHealth()
    return {running=V.running==true,candidates=V.candidateCount,active=V.activeCount,error=V.lastError,
        rosterHeld=V.rosterHeld,auraHeld=V.auraHeld,lastCandidateScan=V.candidateScan and V.candidateScan.at,
        lastAuraScan=V.auraScan and V.auraScan.at} -- 摘要直出真实观察状态，不把模块 enabled 当作技能已经识别/显示。
end

function Feature:RegisterDiagnosticProviders()
    local hub = S.ModuleDiagnosticsHub
    if type(hub) ~= "table" then return false end
    hub:RegisterStoreOwner(self.Id, STORE_ID) -- 分离后旧物理视觉 Store 必须归牺牲之舞；不修改物理 key/schema/指纹。
    hub:RegisterStoreOwner(self.Id, self.storeId)
    return hub:RegisterProvider(self.Id,"team_sac_evidence",function() return Feature:DescribeDiagnosticDetail() end,30,{detailOnly=true})
end
Feature:RegisterDiagnosticProviders()

ScheduleAuraEdge=function()
    if V.running ~= true or V.candidateCount <= 0 or S.Scheduler == nil or type(S.Scheduler.AddOneShot) ~= "function" then return true end
    if S.Scheduler.tasks and S.Scheduler.tasks[AURA_EDGE_TASK] ~= nil then return true end -- Buff 高频边沿合并到第一次到达后的120ms，不能反复重置延迟导致任务永远等不到执行。
    local now=NowMs()
    local delay=math.max(1,120-(now-(V.lastAuraEdgeAt or (now-120))))
    local add=S.Scheduler.AddHighFrequencyOneShot or S.Scheduler.AddOneShot
    local ok = add(S.Scheduler,AURA_EDGE_TASK,delay,function()
        if V.running == true then V.lastAuraEdgeAt=NowMs();return Feature:ScanSacAuras("buff_update") end
    end, Feature, "P2", 1)
    if ok == true and type(S.Scheduler.SetTaskModule) == "function" then S.Scheduler:SetTaskModule(AURA_EDGE_TASK, Feature.Id, true) end
    return ok == true
end

function Feature:StartSacObservation(reason)
    if V.running == true then return true end
    local roster, aura = TeamRoster(), Aura()
    if type(roster) ~= "table" or type(roster.AcquireConsumer) ~= "function" then return false, "TeamRosterV3 unavailable" end
    if type(aura) ~= "table" or type(aura.AcquireConsumer) ~= "function" then return false, "AuraObservationV3 unavailable" end
    local ok, err = roster:AcquireConsumer(ROSTER_TOKEN, { purpose = "team_sac_candidates" })
    if ok ~= true then return false, err or "team roster acquire failed" end
    V.rosterHeld = true
    ok, err = aura:AcquireConsumer(AURA_TOKEN, { purpose = "team_sac_overlay" })
    if ok ~= true then
        local released, releaseErr = roster:ReleaseConsumer(ROSTER_TOKEN)
        if released == true then V.rosterHeld = false end
        if released ~= true then
            return false, tostring(err or "aura acquire failed") .. "; roster rollback failed: " .. tostring(releaseErr or "unknown")
        end
        return false, err or "aura acquire failed"
    end
    V.auraHeld = true
    V.running = true
    V.targetDirty = true

    if S.Events ~= nil and type(S.Events.SubscribeInternal) == "function" then
        S.Events:SubscribeInternal("v3.team_roster.updated", V.eventOwner, function() Feature:ScanSacCandidates("roster_updated") end)
    end
    if S.Events ~= nil and type(S.Events.SubscribeOptional) == "function" then
        V.targetEvents = S.Events:SubscribeOptional("TARGET_CHANGED", V.eventOwner, TargetChanged)
        -- BUFF_UPDATE 仅加速刷新；可选事件缺失时，1.2s 有界安全扫描仍为权威。
        S.Events:SubscribeOptional("BUFF_UPDATE", V.eventOwner, function(_,action,target)
            -- Native 的第二个参数可能明确指向坐骑/载具；两者都不是团队成员。缺参或未知仍按原窗口补采。
            if target ~= "mate" and target ~= "slave" then ScheduleAuraEdge() end
        end)
    end
    if S.Scheduler == nil or type(S.Scheduler.AddTask) ~= "function" then
        local stopped, stopErr = self:StopSacObservation("scheduler_missing")
        return false, stopped == true and "Scheduler unavailable" or ("Scheduler unavailable; cleanup failed: " .. tostring(stopErr or "unknown"))
    end
    ok = S.Scheduler:AddTask(CANDIDATE_TASK, 10000, function()
        if V.running == true then Feature:ScanSacCandidates("candidate_safety") end
    end, false, Feature, "P3", 1)
    if ok ~= true then
        local stopped, stopErr = self:StopSacObservation("candidate_task_failed")
        return false, stopped == true and "Sac candidate task failed" or ("Sac candidate task failed; cleanup failed: " .. tostring(stopErr or "unknown"))
    end
    if type(S.Scheduler.SetTaskModule) == "function" then S.Scheduler:SetTaskModule(CANDIDATE_TASK, Feature.Id, true) end
    self:ScanSacCandidates(reason or "sac_start")
    Publish("sac_started")
    return true
end

local function QuiesceSacObservation(reason)
    V.classJob,V.buffJob,V.lastAuraEdgeAt=nil,nil,nil
    V.targetDirty,V.targetEvents,V.targetName=nil,nil,nil
    V.targetScan=nil
    V.candidateOrder,V.candidateByName,V.lastMatched={},{},{}
    if S.Scheduler ~= nil then
        S.Scheduler:RemoveTask(CANDIDATE_TASK)
        S.Scheduler:RemoveTask(AURA_TASK)
        S.Scheduler:RemoveTask(AURA_EDGE_TASK)
        S.Scheduler:RemoveTask(CLASS_SLICE_TASK)
        S.Scheduler:RemoveTask(BUFF_SLICE_TASK)
        S.Scheduler:RemoveTask(TARGET_TASK)
    end
    if S.Events ~= nil then
        if type(S.Events.UnsubscribeOwner) == "function" then S.Events:UnsubscribeOwner(V.eventOwner) end
        if type(S.Events.UnsubscribeInternalOwner) == "function" then S.Events:UnsubscribeInternalOwner(V.eventOwner) end
    end
    local changed = V.running == true or V.activeCount > 0 or V.candidateCount > 0
    V.running, V.candidates, V.active = false, {}, {}
    V.candidateCount, V.activeCount, V.rosterRevision = 0, 0, 0
    if changed then Publish(reason or "sac_stopped") end
    return true
end

function Feature:StopSacObservation(reason)
    if V.running ~= true and V.auraHeld ~= true and V.rosterHeld ~= true then
        return QuiesceSacObservation(reason or "sac_already_stopped")
    end

    -- Demand::Release 为事务，协调失败恢复消费端；先释放 Aura，若名单随后释放失败，返回前重新获取 Aura，禁止启用功能只剩半套观察。
    local auraReleased = false
    if V.auraHeld == true then
        local aura = Aura()
        if type(aura) ~= "table" or type(aura.ReleaseConsumer) ~= "function" then
            return false, "AuraObservationV3 release unavailable"
        end
        local released, releaseErr = aura:ReleaseConsumer(AURA_TOKEN)
        if released ~= true then return false, releaseErr or "aura release failed" end
        V.auraHeld, auraReleased = false, true
    end

    if V.rosterHeld == true then
        local roster = TeamRoster()
        if type(roster) ~= "table" or type(roster.ReleaseConsumer) ~= "function" then
            if auraReleased == true then
                local aura = Aura()
                local rollbackOk = type(aura) == "table" and type(aura.AcquireConsumer) == "function"
                    and aura:AcquireConsumer(AURA_TOKEN, { purpose = "team_sac_overlay", reason = "stop_rollback" })
                V.auraHeld = rollbackOk == true
            end
            return false, "TeamRosterV3 release unavailable"
        end
        local released, releaseErr = roster:ReleaseConsumer(ROSTER_TOKEN)
        if released ~= true then
            if auraReleased == true then
                local aura = Aura()
                local rollbackOk, rollbackErr = false, nil
                if type(aura) == "table" and type(aura.AcquireConsumer) == "function" then
                    rollbackOk, rollbackErr = aura:AcquireConsumer(AURA_TOKEN, { purpose = "team_sac_overlay", reason = "stop_rollback" })
                end
                V.auraHeld = rollbackOk == true
                if rollbackOk ~= true then
                    QuiesceSacObservation("sac_stop_rollback_failed")
                    return false, tostring(releaseErr or "roster release failed") .. "; Aura rollback failed: " .. tostring(rollbackErr or "unknown")
                end
            end
            return false, releaseErr or "team roster release failed"
        end
        V.rosterHeld = false
    end

    return QuiesceSacObservation(reason or "sac_stopped")
end

local function ReadRosterMarks()
    local roster = TeamRoster()
    if type(roster) ~= "table" or type(roster.GetSnapshot) ~= "function" then return nil, "TeamRosterV3 unavailable" end
    if S.Api == nil or type(S.Api.CallCapability) ~= "function" then return nil, "API boundary unavailable" end
    local snapshot = roster:GetSnapshot()
    local members = type(snapshot) == "table" and type(snapshot.members) == "table" and snapshot.members or {}
    local rows, seenName, seenMarker, failures = {}, {}, {}, 0
    for index = 1, math.min(MAX_ROSTER, #members) do
        if #rows >= MAX_SAVED_MARKS then break end
        local member = members[index]
        local token = Trim(type(member) == "table" and member.unitToken or nil)
        local name = Trim(type(member) == "table" and member.name or nil)
        if token ~= "" and name ~= "" then
            local ok, marker = S.Api:CallCapability("X2Unit:GetOverHeadMarker", rawget(_G, "X2Unit"), "GetOverHeadMarker", token)
            marker = tonumber(marker)
            if ok == true and marker ~= nil then
                marker = math.floor(marker)
                if marker >= 1 and marker <= MarkerMax() and seenName[name] ~= true and seenMarker[marker] ~= true then
                    seenName[name], seenMarker[marker] = true, true
                    rows[#rows + 1] = { name = name, markerIndex = marker }
                end
            elseif ok ~= true then failures = failures + 1 end
        end
    end
    rows = NormalizeSavedMarks(rows)
    return rows, nil, failures
end

function Feature:SaveCurrentRaidMarkers()
    local rows, err, failures = ReadRosterMarks()
    if rows == nil then return false, err end
    local ok, persistErr = Mutate("team_marker_save", function(state) state.savedMarks = rows; return true end, { durable = true })
    if ok ~= true then return false, persistErr end
    V.markerStatus = #rows > 0 and "saved" or "empty"
    V.markerError = (tonumber(failures) or 0) > 0 and ("部分成员标记读取失败：" .. tostring(failures)) or nil
    V.markerQueued, V.markerApplied, V.markerSkipped = #rows, 0, 0
    Publish("markers_saved")
    return true, #rows
end

local function CurrentRosterByName()
    local roster = TeamRoster()
    if type(roster) ~= "table" or type(roster.GetSnapshot) ~= "function" then return nil, "TeamRosterV3 unavailable" end
    local snapshot = roster:GetSnapshot()
    local map = {}
    for index = 1, math.min(MAX_ROSTER, #(type(snapshot) == "table" and type(snapshot.members) == "table" and snapshot.members or {})) do
        local member = snapshot.members[index]
        local name = Trim(type(member) == "table" and member.name or nil)
        local token = Trim(type(member) == "table" and member.unitToken or nil)
        if name ~= "" and token ~= "" and map[name] == nil then map[name] = token end
    end
    return map
end

local function StopMarkerRestore(status, err)
    if S.Scheduler ~= nil then S.Scheduler:RemoveTask(MARK_RESTORE_TASK) end
    V.markerStatus = status or "stopped"
    V.markerError = err
    V.restoreQueue, V.restoreIndex, V.restorePending = nil, 0, nil
    Publish("marker_restore_" .. tostring(status or "stopped"))
    return err == nil
end

function Feature:RestoreSavedRaidMarkers()
    if V.restoreQueue ~= nil then return false, "标记恢复队列正在运行" end
    local saved = NormalizeSavedMarks(V.state.savedMarks)
    if #saved == 0 then return false, "没有已保存的团队头标" end
    local rosterByName, rosterErr = CurrentRosterByName()
    if rosterByName == nil then return false, rosterErr end
    local queue, skipped = {}, 0
    for _, row in ipairs(saved) do
        local token = rosterByName[row.name]
        if token ~= nil then queue[#queue + 1] = { name = row.name, unitToken = token, markerIndex = row.markerIndex }
        else skipped = skipped + 1 end
    end
    if #queue == 0 then return false, "当前团队中没有已保存标记对应的成员" end
    if S.Scheduler == nil or type(S.Scheduler.AddTask) ~= "function" then return false, "Scheduler unavailable" end
    V.restoreQueue, V.restoreIndex, V.restorePending = queue, 0, nil
    V.markerStatus, V.markerError = "restoring", nil
    V.markerQueued, V.markerApplied, V.markerSkipped = #queue, 0, skipped
    local ok = S.Scheduler:AddTask(MARK_RESTORE_TASK, 1100, function()
        if S.FeatureRuntime == nil or S.FeatureRuntime:IsEnabled(Feature.Id) ~= true then StopMarkerRestore("stopped", "牺牲之舞功能已关闭，标记恢复停止"); return end
        if V.restorePending ~= nil then
            local pending = V.restorePending
            local readOk, current = S.Api:CallCapability("X2Unit:GetOverHeadMarker", rawget(_G, "X2Unit"), "GetOverHeadMarker", pending.unitToken)
            if readOk ~= true or tonumber(current) ~= tonumber(pending.markerIndex) then
                StopMarkerRestore("failed", "标记写入未通过读回验证：" .. tostring(pending.name)); return
            end
            V.markerApplied = V.markerApplied + 1
            V.restorePending = nil
            Publish("marker_verified")
        end
        local nextIndex = V.restoreIndex + 1
        local row = V.restoreQueue and V.restoreQueue[nextIndex] or nil
        if row == nil then StopMarkerRestore("complete", nil); return end

        -- 当前状态不可读时禁止标记写入。已经正确的行计作 applied，不占 Native 写入/冷却；发生改变的行仍需写后读回。
        local currentOk, currentMarker = S.Api:CallCapability("X2Unit:GetOverHeadMarker", rawget(_G, "X2Unit"), "GetOverHeadMarker", row.unitToken)
        if currentOk ~= true then StopMarkerRestore("failed", "标记写入前读取失败：" .. tostring(row.name)); return end
        if tonumber(currentMarker) == tonumber(row.markerIndex) then
            V.restoreIndex = nextIndex
            V.markerApplied = V.markerApplied + 1
            Publish("marker_already_correct")
            return
        end

        local actionOk, actionErr = S.Api:ActionCapability("X2Unit:SetOverHeadMarker", rawget(_G, "X2Unit"), "SetOverHeadMarker", row.unitToken, row.markerIndex)
        if actionOk ~= true then StopMarkerRestore("failed", tostring(actionErr or ("标记写入失败：" .. tostring(row.name)))); return end
        V.restoreIndex = nextIndex
        V.restorePending = row
        Publish("marker_write_requested")
    end, false, Feature, "P1", 1)
    if ok ~= true then V.restoreQueue = nil; return false, "标记恢复任务创建失败" end
    if type(S.Scheduler.SetTaskModule) == "function" then S.Scheduler:SetTaskModule(MARK_RESTORE_TASK, Feature.Id, true) end
    Publish("marker_restore_started")
    return true, #queue
end

function Feature:ClearSavedRaidMarkers()
    if V.restoreQueue ~= nil then return false, "标记恢复队列运行中，不能清空保存" end
    local ok, err = Mutate("team_marker_clear_saved", function(state) state.savedMarks = {}; return true end, { durable = true })
    if ok ~= true then return false, err end
    V.markerStatus, V.markerError = "idle", nil
    V.markerQueued, V.markerApplied, V.markerSkipped = 0, 0, 0
    Publish("markers_cleared")
    return true
end

-- 包装现有 Feature 生命周期；扩展在业务桥后、FeatureRuntime 初始化前加载，首次启用决定前两个 Store 均事务性加载。
local BaseInitialize, BaseEnable, BaseDisable, BaseGetProjection = Feature.Initialize, Feature.Enable, Feature.Disable, Feature.GetProjection
function Feature:Initialize()
    local ok, err = BaseInitialize(self)
    if ok ~= true then return false, err end
    if V.loaded == true then return true end
    local status, _, loadErr = P:LoadStore(STORE_ID)
    if status ~= true and status ~= "empty" then return false, loadErr or tostring(status or "team visuals store load failed") end
    if status == "empty" then V.state = NormalizeCurrentState(nil) end -- 仅物理空 Store 使用 schema2 新默认 true；旧 schema1 已由 Core 迁移并不会进入 empty。
    V.loaded = true
    return true
end

function Feature:Enable(reason)
    local ok, err = BaseEnable(self, reason)
    if ok ~= true then return false, err end
    if V.state.sacEnabled == true then
        local started, startErr = self:StartSacObservation("feature_enable")
        if started ~= true then BaseDisable(self, "team_visual_enable_rollback"); return false, startErr end
    end
    return true
end

function Feature:Disable(reason)
    if V.restoreQueue ~= nil then StopMarkerRestore("stopped", "牺牲之舞功能已关闭，标记恢复停止") end
    local stopped, stopErr = self:StopSacObservation("feature_disable")
    if stopped ~= true then return false, stopErr end
    return BaseDisable(self, reason)
end

function Feature:GetSacOverlaySettings()
    return V.state.sacEnabled == true, V.state.sacRefreshMs or 50
end

function Feature:GetProjection()
    local projection = BaseGetProjection(self) or {}
    projection.teamVisualRevision = tonumber(V.visualRevision) or 0
    projection.sacEnabled = V.state.sacEnabled == true
    projection.sacRefreshMs = V.state.sacRefreshMs or 50
    projection.sacRunning = V.running == true
    projection.sacCandidateCount = tonumber(V.candidateCount) or 0
    projection.sacActiveCount = tonumber(V.activeCount) or 0
    projection.sacActive = {}
    for _, row in pairs(V.active) do projection.sacActive[#projection.sacActive + 1] = { unitToken = row.unitToken, name = row.name } end
    table.sort(projection.sacActive, function(a, b) return tostring(a.name or a.unitToken) < tostring(b.name or b.unitToken) end)
    projection.sacError = V.lastError
    projection.savedMarkerCount = #(type(V.state.savedMarks) == "table" and V.state.savedMarks or {})
    projection.markerStatus = V.markerStatus
    projection.markerError = V.markerError
    projection.markerQueued = tonumber(V.markerQueued) or 0
    projection.markerApplied = tonumber(V.markerApplied) or 0
    projection.markerSkipped = tonumber(V.markerSkipped) or 0
    projection.markerRestoreRunning = V.restoreQueue ~= nil
    return projection
end

Feature.Commands.SetSacHighlightEnabled = function(_, enabled)
    local target = enabled == true
    local previous = V.state.sacEnabled == true
    if target == previous then return true end
    local runtimeEnabled = S.FeatureRuntime ~= nil and S.FeatureRuntime:IsEnabled(Feature.Id) == true

    -- 运行租约与持久意图共同提交为一个用户动作；启用先获取、禁用先释放，持久化失败回滚运行侧，防止 UI/Store/Service Demand 分叉。
    if runtimeEnabled == true and target == true then
        local started, startErr = Feature:StartSacObservation("setting_enabled")
        if started ~= true then return false, startErr end
        local ok, err = Mutate("team_sac_enabled", function(state) state.sacEnabled = true; return true end)
        if ok ~= true then
            local stopped, stopErr = Feature:StopSacObservation("setting_enable_persist_rollback")
            if stopped ~= true then return false, tostring(err or "save failed") .. "; runtime rollback failed: " .. tostring(stopErr or "unknown") end
            return false, err
        end
    elseif runtimeEnabled == true and target == false then
        local stopped, stopErr = Feature:StopSacObservation("setting_disabled")
        if stopped ~= true then return false, stopErr end
        local ok, err = Mutate("team_sac_enabled", function(state) state.sacEnabled = false; return true end)
        if ok ~= true then
            local restarted, restartErr = Feature:StartSacObservation("setting_disable_persist_rollback")
            if restarted ~= true then return false, tostring(err or "save failed") .. "; runtime rollback failed: " .. tostring(restartErr or "unknown") end
            return false, err
        end
    else
        local ok, err = Mutate("team_sac_enabled", function(state) state.sacEnabled = target; return true end)
        if ok ~= true then return false, err end
    end
    Publish("sac_setting")
    return true
end
-- 只保存视觉间隔并发布原投影事件；Aura1200ms和头标恢复1100ms保持原冷却/观察职责。
Feature.Commands.SetSacRefreshMs = function(_,value)
    value=tonumber(value)
    if not value or value~=value or value<1 or value>60000 or value~=math.floor(value) then return false,"绘制间隔必须为1～60000毫秒整数" end
    local ok,why=Mutate("team_sac_refresh",function(state)state.sacRefreshMs=value;return true end)
    if ok then Publish("sac_refresh") end
    return ok,why
end
Feature.Commands.SaveRaidMarkers = function() return Feature:SaveCurrentRaidMarkers() end
Feature.Commands.RestoreRaidMarkers = function() return Feature:RestoreSavedRaidMarkers() end
Feature.Commands.ClearSavedRaidMarkers = function() return Feature:ClearSavedRaidMarkers() end

-- 追加扩展依赖用于诊断/门禁，禁止复制 Runtime 实现或建立第二生命周期开关。
local seen = {}
for _, value in ipairs(type(Feature.ApiDependencies) == "table" and Feature.ApiDependencies or {}) do seen[value] = true end
for _, value in ipairs({ "X2Unit:GetTargetAbilityTemplates", "X2Unit:GetOverHeadMarker", "X2Unit:SetOverHeadMarker" }) do
    if seen[value] ~= true then Feature.ApiDependencies[#Feature.ApiDependencies + 1] = value; seen[value] = true end
end

Feature.TeamVisualContractVersion = 2 -- v2 公开默认开启 + schema1 兼容迁移契约；不表示扩大 Native 权限或扫描范围。
Feature.TeamMarkerSnapshotContractVersion = 1
Feature.TeamSacContractVersion = 2 -- Consumer 只随独立 combat_sac_highlight 生命周期释放，职责关闭不再影响高亮。
-- 旧团队中心显式开且 sacEnabled 开，证明历史视觉启动意图；复用 Runtime 的
-- 一次启动链接事务。新功能已有显式关闭时绝不重开，不改变旧 Store canonical/指纹。
function Feature:GetStartupEnableIntent(_, explicit)
    if explicit == true then return false end
    local runtime = S.FeatureRuntime
    local previous = runtime and runtime:GetPreferredEnabled("combat_team_tools") == true
    if not previous then return false end -- 没有旧团队启用意图就不冷读视觉 Store，关闭功能的历史数据问题不拖累启动。
    local initialized, err = self:Initialize()
    if initialized ~= true then error(err or "牺牲之舞配置读取失败") end
    return previous and V.state.sacEnabled == true, "team_visual_split"
end
