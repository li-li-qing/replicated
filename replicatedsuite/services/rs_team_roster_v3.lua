-- Replicated Suite · 团队名单
-- 作者：Replicated
-- QQ群：1104129461
-- TEAM_MEMBERS_CHANGED 只标失效，待原生 raid UI 稳定后由 Scheduler 读 UnitName；不调用 X2Team 写接口。
if ReplicatedSuite == nil or ReplicatedSuite.BootError ~= nil then return end
local S = ReplicatedSuite
S.Services = S.Services or {}

local T = {
    Id = "v3.team_roster",
    version = 8,
    members = {},
    ordered = {},
    revision = 0,
    scans = 0,
    scanFailures = 0,
    retries = 0,
    retryStreak = 0,
    retryMax = 3,
    lastRefreshAt = 0,
    consumerCount = 0,
    subscribed = false,
    refreshTask = "v3_team_roster_refresh",
    retryTask = "v3_team_roster_retry",
    settleTask = "v3_team_roster_settle",
    settleMaxPasses = 2,
    settleRefreshes = 0,
    settleScheduleFailures = 0,
    TeamEdgeSettleContractVersion = 1,
    visibleTeamIndex = nil,
    visibleTeamDetectionAvailable = false,
}
T.presentationBoundary = "service_only"
S.Services.TeamRosterV3 = T

local U = S.Utils
local function Trim(value)
    return U and U.Trim and U.Trim(value) or (tostring(value or ""):match("^%s*(.-)%s*$") or "")
end
local function NowMs() return math.max(0, tonumber(S.NowMs and S.NowMs()) or 0) end

local function SplitName(value)
    local full = string.lower(Trim(value))
    if full == "" then return "", "" end
    local base = string.match(full, "^(.-)@.+$")
    return full, (base ~= nil and base ~= "") and base or full
end

local function SameMember(row, old)
    return old and row.name==old.name and row.unitToken==old.unitToken
        and row.teamIndex==old.teamIndex and row.memberIndex==old.memberIndex
end

local function AddName(job, name, unitToken, teamIndex, memberIndex)
    local map, ordered = job.members, job.ordered
    local full, base = SplitName(name)
    if full == "" then return false end

    -- 有序快照与查找 map 共用同一行。player 先作种子，发现真实团队槽后原地补齐，
    -- 否则 GetMember 与快照会给出不同 teamIndex/memberIndex。
    local incomingToken = tostring(unitToken or "")
    local incomingTeam = tonumber(teamIndex) or 0
    local incomingMember = tonumber(memberIndex) or 0
    local row = map[full]
    if type(row) ~= "table" then
        row = {
            name = Trim(name),
            unitToken = incomingToken,
            teamIndex = incomingTeam,
            memberIndex = incomingMember,
        }
        local index = #ordered + 1
        ordered[index] = row
        job.previousByRow[row] = job.previous[index]
    else
        if SameMember(row, job.previousByRow[row]) then job.matchCount = job.matchCount - 1 end
        if Trim(row.name) == "" then row.name = Trim(name) end

        -- 本地单位读取保留 player 特殊 token，比 raid token 更能跨队伍布局变化保持稳定；团队 token 后发现
        -- player 时提升它。
        local currentToken = tostring(row.unitToken or "")
        if incomingToken == "player" then
            row.unitToken = "player"
        elseif currentToken == "" then
            row.unitToken = incomingToken
        end

        -- 真实团队槽的名单元数据强于合成 player 种子 0/0，但须保留在同一 canonical 行。
        if incomingTeam > 0 and incomingMember > 0 then
            row.teamIndex = incomingTeam
            row.memberIndex = incomingMember
        end
    end

    -- player 种子和重名别名都可能在后续批次补槽。只更新本行的比较结果。
    if SameMember(row, job.previousByRow[row]) then job.matchCount = job.matchCount + 1 end
    map[full] = row
    -- COMBAT_MSG 常给短名，UnitName 可给 Name@World；短别名仅在当前实时名单快照内安全。
    if base ~= full then map[base] = row end
    return true
end

local function ReadUnitName(unitToken)
    if S.Api == nil or type(S.Api.CallCapability) ~= "function" or X2Unit == nil then return nil end
    local ok, value = S.Api:CallCapability("X2Unit:UnitName", X2Unit, "UnitName", unitToken)
    if ok ~= true then return nil end
    value = Trim(value)
    return value ~= "" and value or nil
end

local function ResolveRosterToken(candidates)
    for _, token in ipairs(candidates) do
        local name = ReadUnitName(token)
        if name ~= nil then return token, name end
    end
    return nil, nil
end

local function ReadSingle(memberIndex)
    if memberIndex>=10 then
        local token="team"..memberIndex
        local name=ReadUnitName(token)
        if name then return token,name end
        return nil
    end
    return ResolveRosterToken({
        string.format("team%02d", memberIndex),
        string.format("team%d", memberIndex),
    })
end

local function ReadCo(teamIndex, memberIndex)
    return ResolveRosterToken({
        string.format("team_%02d_%02d", teamIndex, memberIndex),
        string.format("team_%d_%d", teamIndex, memberIndex),
    })
end

local ROSTER_SLICE = 6
local ROSTER_SLICE_TASK = "v3_team_roster_slice"

local function CancelScan(self)
    self.scanJob,self.scanAgain=nil,nil
    if S.Scheduler then S.Scheduler:RemoveTask(ROSTER_SLICE_TASK) end
end

function T:ScheduleRetry(delayMs, reason)
    if self.consumerCount <= 0 or self.retryStreak > self.retryMax then return false end
    if S.Scheduler == nil or type(S.Scheduler.AddOneShot) ~= "function" then return false end
    self.retries = self.retries + 1
    if type(S.Scheduler.RemoveTask) == "function" then S.Scheduler:RemoveTask(self.retryTask) end
    return S.Scheduler:AddOneShot(self.retryTask, math.max(200, tonumber(delayMs) or 450), function()
        return T:Refresh(reason or "retry")
    end, self, "P1", 1)
end

local function ReadRosterSlice(self,job)
    if self.scanJob~=job or self.consumerCount<=0 then return true end
    local last=math.min(job.total,job.index+ROSTER_SLICE-1)
    for slot=job.index,last do
        local team=slot>50 and 2 or 1
        local member=(slot-1)%50+1
        local token,name
        if not job.joint then token,name=ReadSingle(member)
        elseif slot==1 then token,name=job.firstToken,job.firstName
        else token,name=ReadCo(team,member) end
        if job.playerSlotOnly then
            if name and string.lower(name)==job.playerKey then
                AddName(job,name,token,team,member)
                last=job.total
                break
            end
        elseif token then AddName(job,name,token,team,member) end
        if not job.playerSlotOnly and job.joint and member<=10 then
            if team==1 then local _,alias=ReadSingle(member);job.aliases[member]=alias end
            if name and name==job.aliases[member] then job.scores[team]=job.scores[team]+1 end
        end
    end
    if self.scanJob~=job then return true end
    job.index=last+1
    if last<job.total then
        local scheduler=S.Scheduler
        local add=scheduler and (scheduler.AddHighFrequencyOneShot or scheduler.AddOneShot)
        if add and add(scheduler,ROSTER_SLICE_TASK,1,function() return ReadRosterSlice(self,job) end,self,"P2",1) then return true,#self.ordered end
        CancelScan(self)
        return false,"team roster slice unavailable"
    end
    local visible,known=1,true
    if job.playerSlotOnly then
        visible,known=nil,false
    elseif job.joint then
        local a,b=job.scores[1],job.scores[2]
        known=a~=b and math.max(a,b)>=2
        visible=known and (a>b and 1 or 2) or nil
    end
    local count=#job.ordered
    local changed=job.playerSlotOnly~=self.snapshotPlayerOnly or visible~=self.visibleTeamIndex or count~=#job.previous or job.matchCount~=count
    local again=self.scanAgain
    self.scanJob,self.scanAgain=nil,nil
    self.members,self.ordered=job.members,job.ordered
    self.snapshotPlayerOnly,self.snapshotJoint=job.playerSlotOnly,job.joint
    self.visibleTeamIndex,self.visibleTeamDetectionAvailable=visible,known
    self.lastRefreshAt=NowMs()
    if changed then
        self.revision,self.scans=self.revision+1,self.scans+1
        if S.Events and type(S.Events.Publish)=="function" then S.Events:Publish("v3.team_roster.updated",self.revision,job.reason) end
    end
    if again and self.consumerCount>0 then self:ScheduleRefresh(80,again) end
    return true,#job.ordered
end

function T:Refresh(reason)
    if self.consumerCount<=0 then return true,0 end
    if self.scanJob then self.scanAgain=reason or "refresh";return true,#self.ordered end
    local playerName=ReadUnitName("player")
    if not playerName then
        self.scanFailures,self.retryStreak=self.scanFailures+1,self.retryStreak+1
        self.lastRefreshAt=NowMs()
        if self.retryStreak<=self.retryMax then self:ScheduleRetry(450,"player_name_retry") end
        return true,#self.ordered
    end
    self.retryStreak=0
    if S.Scheduler then S.Scheduler:RemoveTask(self.retryTask) end
    local firstToken,firstName=ReadCo(1,1)
    local joint=firstToken~=nil
    local playerSlotOnly=self.playerSlotOnly==true
    -- 自动职责只需要自己的槽位。稳定通知和延迟复查仍验证原生槽，换位/退团时重新分批查找。
    if playerSlotOnly and self.snapshotPlayerOnly and self.snapshotJoint==joint then
        local team,member=self:GetPlayerSlot()
        if member and self.ordered[1].name==playerName then
            local _,slotName
            if not joint then _,slotName=ReadSingle(member)
            elseif team==1 and member==1 then slotName=firstName
            else _,slotName=ReadCo(team,member) end
            if slotName and string.lower(slotName)==string.lower(playerName) then
                self.lastRefreshAt=NowMs()
                return true,#self.ordered
            end
        end
    end
    -- 名单、player 槽位及联合团页签在同一批完成后一起发布；读者始终看到完整的一版。
    local job={index=1,total=joint and 100 or 50,joint=joint,firstToken=firstToken,firstName=firstName,
        playerSlotOnly=playerSlotOnly,playerKey=playerSlotOnly and string.lower(playerName),
        members={},ordered={},previous=self.ordered,previousByRow={},matchCount=0,
        aliases={},scores={0,0},reason=tostring(reason or "refresh")}
    AddName(job,playerName,"player",0,0)
    self.scanJob=job
    return ReadRosterSlice(self,job)
end

function T:ScheduleRefresh(delayMs, reason)
    if self.consumerCount <= 0 then return true end
    if S.Scheduler == nil or type(S.Scheduler.AddOneShot) ~= "function" then
        return self:Refresh(reason or "refresh_without_scheduler")
    end
    if S.Scheduler.tasks and S.Scheduler.tasks[self.refreshTask] then return true end
    return S.Scheduler:AddOneShot(self.refreshTask, math.max(80, tonumber(delayMs) or 180), function()
        return T:Refresh(reason or "roster_settled")
    end, self, "P1", 2)
end

function T:ScheduleSettleRefresh(delayMs, reason, pass)
    if self.consumerCount <= 0 then return true end
    if S.Scheduler == nil or type(S.Scheduler.AddOneShot) ~= "function" then return false, "team roster settle scheduler unavailable" end
    pass = math.max(1, math.floor(tonumber(pass) or 1))
    if pass > math.max(1, tonumber(self.settleMaxPasses) or 2) then return true end
    -- RU 事件可能早于 teamN 槽位就绪，补扫统一留在本服务：每边沿最多两次 one-shot，约 700ms 后一次、再 900ms 一次。
    -- 保留第一次预约；只有末次复查等待期间又出现边沿，才在其后补一次。
    if pass == 1 and S.Scheduler.tasks and S.Scheduler.tasks[self.settleTask] then
        self.settleAgain = true
        return true
    end
    local taskReason = tostring(reason or "team_edge") .. ":settle:" .. tostring(pass)
    local scheduled = S.Scheduler:AddOneShot(self.settleTask, math.max(250, tonumber(delayMs) or 700), function()
        T.settleRefreshes = (tonumber(T.settleRefreshes) or 0) + 1
        local ok, count = T:Refresh(taskReason)
        local maxPasses = math.max(1, tonumber(T.settleMaxPasses) or 2)
        local again = T.settleAgain
        T.settleAgain = nil
        if (pass < maxPasses or again) and T.consumerCount > 0 then
            local nextOk = T:ScheduleSettleRefresh(900, reason, math.min(pass + 1, maxPasses))
            if nextOk ~= true then T.settleScheduleFailures = (tonumber(T.settleScheduleFailures) or 0) + 1 end
        end
        return ok, count
    end, self, "P2", 2)
    if scheduled ~= true then self.settleScheduleFailures = (tonumber(self.settleScheduleFailures) or 0) + 1 end
    return scheduled == true, scheduled == true and nil or "team roster settle task schedule failed"
end

function T:IsMemberName(name)
    local full, base = SplitName(name)
    if full == "" then return false end
    return self.members[full] ~= nil or self.members[base] ~= nil
end

function T:GetMember(name)
    local full, base = SplitName(name)
    local row = self.members[full] or self.members[base]
    return row ~= nil and (U and U.DeepCopy and U.DeepCopy(row) or row) or nil
end

function T:MatchesMember(token, name)
    local full = SplitName(name)
    local row = self.members[full]
    return row ~= nil and row.unitToken == token and row.name == name
end

-- Refresh 总是先插入 player 种子，再在同一行补齐已验证的团队槽位。
function T:GetPlayerSlot()
    local player=self.ordered[1]
    if player and player.unitToken=="player" then
        local team,member=tonumber(player.teamIndex),tonumber(player.memberIndex)
        if team and team>0 and member and member>0 then return team,member end
    end
end

function T:GetSnapshot()
    return {
        playerSlotOnly = self.snapshotPlayerOnly == true,
        revision = self.revision,
        members = U and U.DeepCopy and U.DeepCopy(self.ordered) or self.ordered,
        count = #self.ordered,
        lastRefreshAt = self.lastRefreshAt,
        visibleTeamIndex = self.visibleTeamIndex,
        visibleTeamDetectionAvailable = self.visibleTeamDetectionAvailable == true,
    }
end

-- 分批消费者只读已提交名单的一行，避免为四个职业查询先复制百人快照。
function T:GetMemberAt(index)
    local row=self.ordered[index]
    if row then return row.unitToken,row.name end
end

function T:GetRosterBounds()
    return self.revision,#self.ordered
end

function T:_Start()
    if self.subscribed == true then
        local scheduled, err = self:ScheduleRefresh(80, "consumer_start")
        if scheduled ~= true then return false, err end
        return self:ScheduleSettleRefresh(700, "consumer_start", 1)
    end
    if S.Events == nil or type(S.Events.Subscribe) ~= "function" then return false, "team roster event bus unavailable" end
    local subscribed = S.Events:Subscribe("TEAM_MEMBERS_CHANGED", self, function(_, reason)
        local edgeReason = "team_members_changed:" .. tostring(reason or "")
        if T.scanJob and reason~="refreshed" then CancelScan(T) end
        local primaryOk = T:ScheduleRefresh(180, edgeReason)
        local settleOk = T:ScheduleSettleRefresh(700, edgeReason, 1)
        if primaryOk ~= true or settleOk ~= true then T.settleScheduleFailures = (tonumber(T.settleScheduleFailures) or 0) + 1 end
    end)
    if subscribed ~= true then return false, "TEAM_MEMBERS_CHANGED subscribe failed" end
    self.subscribed = true
    local scheduled, err = self:ScheduleRefresh(80, "consumer_start")
    if scheduled ~= true then
        if type(S.Events.UnsubscribeOwner) == "function" then S.Events:UnsubscribeOwner(self) end
        self.subscribed = false
        return false, err or "team roster initial refresh schedule failed"
    end
    local settleScheduled, settleErr = self:ScheduleSettleRefresh(700, "consumer_start", 1)
    if settleScheduled ~= true then
        if type(S.Scheduler.RemoveTask) == "function" then S.Scheduler:RemoveTask(self.refreshTask) end
        if type(S.Events.UnsubscribeOwner) == "function" then S.Events:UnsubscribeOwner(self) end
        self.subscribed = false
        return false, settleErr or "team roster initial settle schedule failed"
    end
    return true
end

function T:_Stop()
    CancelScan(self)
    self.settleAgain = nil
    if S.Events ~= nil and type(S.Events.UnsubscribeOwner) == "function" then S.Events:UnsubscribeOwner(self) end
    if S.Scheduler ~= nil and type(S.Scheduler.RemoveOwner) == "function" then S.Scheduler:RemoveOwner(self) end
    self.subscribed = false
    self.retryStreak = 0
    self.members, self.ordered = {}, {}
    self.snapshotPlayerOnly,self.snapshotJoint=nil,nil
    self.visibleTeamIndex, self.visibleTeamDetectionAvailable = nil, false
    self.revision = self.revision + 1
    return true
end

if S.Demand ~= nil and type(S.Demand.Create) == "function" then
    T.demand = S.Demand:Create({
        id = "service.team_roster_v3",
        owner = T,
        projectionOwner = T,
        projectionCountField = "consumerCount",
        reconcile = function(_, before, after)
            local b, a = tonumber(before and before.count) or 0, tonumber(after and after.count) or 0
            local playerSlotOnly = a > 0
            for _, options in pairs(after.consumers or {}) do
                if options.playerSlotOnly ~= true then playerSlotOnly = false; break end
            end
            local scopeChanged = T.playerSlotOnly ~= playerSlotOnly
            T.playerSlotOnly = playerSlotOnly
            if b <= 0 and a > 0 then return T:_Start() end
            if b > 0 and a <= 0 then return T:_Stop() end
            if a > 0 and scopeChanged then
                CancelScan(T)
                return T:_Start()
            end
            return true
        end,
        quiesce = function() return T:_Stop() end,
    })
end

function T:AcquireConsumer(token, options)
    if self.demand == nil then return false, "team roster demand unavailable" end
    return self.demand:Acquire(token, options or {}, "team_roster_consumer")
end
function T:ReleaseConsumer(token)
    if self.demand == nil then return false, "team roster demand unavailable" end
    return self.demand:Release(token, "team_roster_consumer")
end

function T:GetHealth()
    return {
        version = self.version,
        consumers = self.consumerCount,
        members = #self.ordered,
        playerSlotOnly = self.snapshotPlayerOnly == true,
        revision = self.revision,
        scans = self.scans,
        scanFailures = self.scanFailures,
        retries = self.retries,
        retryStreak = self.retryStreak,
        settleRefreshes = tonumber(self.settleRefreshes) or 0,
        settleScheduleFailures = tonumber(self.settleScheduleFailures) or 0,
        teamEdgeSettleContractVersion = tonumber(self.TeamEdgeSettleContractVersion) or 0,
        lastRefreshAt = self.lastRefreshAt,
        subscribed = self.subscribed == true,
        visibleTeamIndex = self.visibleTeamIndex,
        visibleTeamDetectionAvailable = self.visibleTeamDetectionAvailable == true,
    }
end
