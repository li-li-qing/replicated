-- 战斗健康投影性能回归：真实名单/关系服务，仅替换宿主，不读取玩家存档。
-- 离线套件，不进入 TOC；人数诊断不能为了计数复制整份团队成员。
local passed, failed = 0, 0
local function Test(name, fn)
    local ok, err = xpcall(fn, debug.traceback)
    if ok then passed = passed + 1; print('PASS combat-health ' .. name)
    else failed = failed + 1; print('FAIL combat-health ' .. name .. ': ' .. tostring(err)) end
end
local function Boot()
    local h = { copies = 0, snapshots = 0, reads = 0 }
    local S = { Services = {}, Utils = {}, NowMs = function() return 1000 end }
    ReplicatedSuite = S
    local function Copy(value)
        if type(value) ~= 'table' then return value end
        h.copies = h.copies + 1
        local out = {}; for key, item in pairs(value) do out[key] = Copy(item) end
        return out
    end
    S.Utils.DeepCopy = Copy
    dofile('services/rs_team_roster_v3.lua')
    dofile(arg[1] or 'services/rs_combat_relation_v3.lua')
    h.S, h.T, h.R = S, S.Services.TeamRosterV3, S.Services.CombatRelationV3
    local original = h.T.GetSnapshot
    function h.T:GetSnapshot()
        h.snapshots = h.snapshots + 1
        return original(self)
    end
    function h:Seed(count)
        self.T.ordered = {}
        for index = 1, count do
            self.T.ordered[index] = {name = 'Member' .. index, unitToken = 'team' .. index,
                teamIndex = 1, memberIndex = index, roles = { healer = index % 2 == 0 }}
        end
    end
    return h
end

Test('populated roster health never copies member rows', function()
    local h = Boot(); h:Seed(200)
    for _ = 1, 20 do assert(h.R:GetHealth().rosterMembers == 200) end
    assert(h.snapshots == 0 and h.copies == 0, 'count-only read copied roster: ' .. h.copies)
end)
Test('roster changes and empty zero are read immediately', function()
    local h = Boot(); h:Seed(100); assert(h.R:GetHealth().rosterMembers == 100)
    h:Seed(2); assert(h.R:GetHealth().rosterMembers == 2)
    h:Seed(0); assert(h.R:GetHealth().rosterMembers == 0)
    assert(h.snapshots == 0, 'valid zero fell through to snapshot')
end)
Test('health result is detached and relation counters stay current', function()
    local h = Boot(); h:Seed(3)
    assert(h.R:ApplyManual('a','UNKNOWN'))
    assert(h.R:ApplyKind('b','PLAYER'))
    h.R.evidenceApplied = 8
    local first = h.R:GetHealth(); first.rosterMembers = 999; first.units = 999
    local next = h.R:GetHealth()
    assert(next.rosterMembers == 3 and next.units == 2 and next.manual == 1 and next.unknown == 2)
    assert(next.evidenceApplied == 8 and h.R.rosterHeld == false)
    assert(h.R:ResetTransient()); h.R.evidenceApplied = 9
    next = h.R:GetHealth(); assert(next.units == 1 and next.evidenceApplied == 9)
end)
Test('old snapshot-only providers remain supported', function()
    local h = Boot()
    h.S.Services.TeamRosterV3 = {GetSnapshot = function() h.snapshots = h.snapshots + 1; return {count = '7'} end}
    assert(h.R:GetHealth().rosterMembers == 7 and h.snapshots == 1)
end)
Test('missing lightweight count falls back once', function()
    local h = Boot()
    h.S.Services.TeamRosterV3 = {
        GetHealth = function() h.reads = h.reads + 1; return {members = 'unavailable'} end,
        GetSnapshot = function() h.snapshots = h.snapshots + 1; return {count = 4} end,
    }
    assert(h.R:GetHealth().rosterMembers == 4 and h.reads == 1 and h.snapshots == 1)
    h.S.Services.TeamRosterV3.GetHealth = function() return nil end
    assert(h.R:GetHealth().rosterMembers == 4 and h.snapshots == 2)
end)
Test('missing roster and unavailable legacy count stay zero', function()
    local h = Boot(); h.S.Services.TeamRosterV3 = nil
    assert(h.R:GetHealth().rosterMembers == 0)
    h.S.Services.TeamRosterV3 = {GetSnapshot = function() return nil end}
    assert(h.R:GetHealth().rosterMembers == 0)
    h.S.Services.TeamRosterV3 = {GetHealth = function() return {members = '0'} end}
    assert(h.R:GetHealth().rosterMembers == 0)
end)
Test('health reads do not start roster or touch Native', function()
    local h = Boot()
    h.S.Services.TeamRosterV3 = {
        GetHealth = function() h.reads = h.reads + 1; return {members = 9} end,
        AcquireConsumer = function() error('unexpected acquire') end,
        Refresh = function() error('unexpected refresh') end,
        GetSnapshot = function() error('unexpected full snapshot') end,
    }
    assert(h.R:GetHealth().rosterMembers == 9 and h.reads == 1)
end)

local function BootCombat()
    local h = Boot()
    h.identityReads, h.rosterReads = 0, 0
    h.teams = { Ally = true }
    h.S.Services.UnitIdentityV3 = {
        IsPlayerIdentityReady = function() return true end,
        IsPlayerName = function(_, name)
            h.identityReads = h.identityReads + 1
            return name == 'Self'
        end,
    }
    function h.T:IsMemberName(name)
        h.rosterReads = h.rosterReads + 1
        return h.teams[name] == true
    end
    function h:Fact(source, target, category, amount, at)
        local ok, row = self.R:RecordCombatFact({sourceName=source, targetName=target,
            receivedAt=at or 1000, category=category or 'damage', amount=amount or 10})
        assert(ok, row)
        return row
    end
    return h
end

Test('third-party events resolve each endpoint only once', function()
    local h = BootCombat()
    for _ = 1, 1000 do
        local row = h:Fact('Ally', 'Other')
        assert(row.sourceRelation=='TEAM' and row.targetRelation=='UNKNOWN' and not row.relationChanged)
    end
    print(string.format('COMBAT_RELATION_BENCH third_party=1000 relation=%d identity=%d roster=%d',h.R.reads,h.identityReads,h.rosterReads))
    assert(h.R.reads==2000 and h.identityReads==2000 and h.rosterReads==2000)
    assert(h.R.binds==1000 and h.R.evidenceApplied==0 and h.R.evidenceRejected==0)
end)

Test('first-hit evidence is visible on the same event and preserves manual and roster priority', function()
    local h = BootCombat()
    local incoming = h:Fact('Other', 'Self')
    assert(incoming.sourceRelation=='OPPONENT' and incoming.targetRelation=='SELF' and incoming.relationChanged)
    local outgoing = h:Fact('Self', 'NewEnemy')
    assert(outgoing.sourceRelation=='SELF' and outgoing.targetRelation=='OPPONENT' and outgoing.relationChanged)
    assert(h.R:GetUnit('Other').evidence=='STRONG_ATTACK' and h.R:GetUnit('NewEnemy').evidence=='STRONG_ATTACKED')
    local ally = h:Fact('Self', 'Ally')
    assert(ally.targetRelation=='TEAM' and not ally.relationChanged and h.R:GetUnit('Ally').relation=='OPPONENT')
    assert(h.R:ApplyManual('Self','FRIENDLY'))
    local selfOverride = h:Fact('Self', 'FreshEnemy')
    assert(selfOverride.sourceRelation=='FRIENDLY' and selfOverride.targetRelation=='OPPONENT' and selfOverride.relationChanged)
    assert(h.R:ApplyManual('FreshEnemy','FRIENDLY'))
    local overridden = h:Fact('FreshEnemy', 'Self')
    assert(overridden.sourceRelation=='FRIENDLY' and overridden.targetRelation=='FRIENDLY' and overridden.relationChanged)
    assert(h.R.evidenceApplied==4 and h.R.evidenceRejected==1)
    local belowLimit = h:Fact('Self', 'BelowLimit', 'damage', 0.5)
    assert(belowLimit.sourceRelation=='FRIENDLY' and belowLimit.targetRelation=='UNKNOWN' and belowLimit.relationChanged)
    assert(h.R:GetUnit('BelowLimit')==nil)
end)

Test('same endpoints and soft evidence expiry preserve event-time outcomes', function()
    local h = BootCombat()
    local selfHeal = h:Fact('Self', 'Self', 'heal')
    assert(selfHeal.sourceRelation=='SELF' and selfHeal.targetRelation=='SELF' and not selfHeal.relationChanged)
    assert(h.R.evidenceApplied==1 and h.R.conflictsRecorded==0)
    local heal = h:Fact('Healer', 'Self', 'heal', 10, 10000)
    assert(heal.sourceRelation=='FRIENDLY' and heal.relationChanged)
    local beforeEvidence = h:Fact('Healer', '', 'heal', 0, 9999)
    assert(beforeEvidence.sourceRelation=='UNKNOWN' and beforeEvidence.targetRelation=='UNKNOWN')
    assert(h:Fact('Healer','Ally','damage',0,70000).sourceRelation=='FRIENDLY')
    assert(h:Fact('Healer','Ally','damage',0,70001).sourceRelation=='UNKNOWN')
end)

Test('a synchronous conflict reporter can change both returned endpoints', function()
    local h = BootCombat()
    h:Fact('A','Self','heal');h:Fact('B','Self','heal')
    h.S.DiagnosticsManager = {RateLimited=function(_,_,_,code)
        assert(code=='RELATION_CONFLICT')
        assert(h.R:ApplyManual('A','OPPONENT'))
        assert(h.R:ApplyManual('B','UNKNOWN'))
        local nested=h:Fact('A','B','damage',0)
        assert(nested.sourceRelation=='OPPONENT' and nested.targetRelation=='UNKNOWN' and not nested.relationChanged)
    end}
    local conflict = h:Fact('A','B')
    assert(conflict.sourceRelation=='OPPONENT' and conflict.targetRelation=='UNKNOWN' and conflict.relationChanged)
    assert(h.R.conflictsRecorded==1 and h.R.evidenceApplied==2 and h.R.binds==4)
end)

Test('released manual names age out after long fights and health reads skip the unit map',function()
    local h=BootCombat()
    local R=h.R
    assert(R:ApplyManual('pinned','FRIENDLY'))
    local traversals=0
    local original=pairs
    local ok,err=pcall(function()
        _G.pairs=function(t)
            if t==R.units then traversals=traversals+1 end
            return original(t)
        end
        for round=1,20 do
            local name='manual'..round
            assert(R:ApplyManual(name,'OPPONENT'));assert(R:SetGuild(name,'guild'))
            for i=1,600 do
                local fact=h:Fact('Self','enemy'..round..'/'..i)
                assert(fact.targetRelation=='OPPONENT')
                if i%10==0 then R:GetHealth() end
            end
            assert(R:ClearManual(name))
            assert(R:GetUnit(name).guildId=='guild' and R:GetRelationAt(name)=='UNKNOWN')
        end
    end)
    _G.pairs=original;assert(ok,err)
    local state=R:GetHealth()
    local retained,manual,unknown=0,0,0
    for _,row in pairs(R.units) do
        retained=retained+1
        if row.manual then manual=manual+1 end
        if row.relation=='UNKNOWN' then unknown=unknown+1 end
    end
    assert(retained==state.units and manual==state.manual and unknown==state.unknown)
    print(('RELATION_SOAK opponents=12000 retained=%d health_scans=%d'):format(state.units,traversals))
    assert(state.units<=R.unitMax+1 and state.manual==1 and traversals==0)
    assert(R:GetUnit('manual19')==nil and R:GetUnit('manual20') and R:GetRelationAt('pinned')=='FRIENDLY')
    assert(R:ResetTransient());assert(R:GetHealth().units==1 and R:GetHealth().unknown==0)
    assert(R:ClearManual('pinned'));assert(R:GetHealth().unknown==1)
    for i=1,R.unitMax do R:ApplyKind('new'..i,'PLAYER') end
    state=R:GetHealth();assert(state.units==R.unitMax and state.unknown==R.unitMax and state.manual==0 and not R:GetUnit('pinned'))
end)
Test('same-timestamp conflicts retain the latest evidence through ring wrap',function()
    local h=Boot();local R=h.R
    local function Add(at,reason) assert(R:RecordConflict('FRIENDLY_FIRE','A','B',at,reason)) end
    local key='FRIENDLY_FIRE|A|B|1'
    Add(1,'first');Add(1,'second')
    for at=2,64 do Add(at,'other') end
    assert(R.conflicts[key] and R.conflicts[key].reason=='second','old duplicate erased newer evidence')
    Add(65,'next');assert(not R.conflicts[key] and R.conflictsRecorded==66)
    for at=66,1000 do Add(at,'wrap') end
    assert(#R.conflictOrder==R.conflictMax)
    assert(R:ResetTransient());assert(next(R.conflicts)==nil and R.conflictsRecorded==1001)
end)
Test('stable 100-person roster never compares the entire team in its last slice',function()
    local h=Boot()
    local S,T=h.S,h.T
    local names={}
    for slot=1,100 do
        local team,member=math.floor((slot-1)/50)+1,(slot-1)%50+1
        names[('team_%02d_%02d'):format(team,member)]='P'..slot
        if team==1 then names[('team%02d'):format(member)]='P'..slot end
    end
    names.player='P94'
    X2Unit={}
    S.Api={CallCapability=function(_,_,_,_,token)return true,names[token] end}
    local pending
    S.Scheduler={RemoveTask=function()end,AddOneShot=function(_,_,_,fn)pending=fn;return true end}
    T.consumerCount=1
    local reads,maxReads=0,0
    local function Scan()
        reads=0;assert(T:Refresh('test'));maxReads=math.max(maxReads,reads)
        while pending do local fn=pending;pending=nil;reads=0;assert(fn());maxReads=math.max(maxReads,reads) end
    end
    Scan();assert(#T.ordered==100)
    for i,row in ipairs(T.ordered) do
        T.ordered[i]=setmetatable({},{__index=function(_,key)reads=reads+1;return row[key] end})
    end
    local revision=T.revision
    Scan()
    print('ROSTER_COMPARE max_fields_per_slice='..maxReads)
    assert(T.revision==revision and maxReads<=56)
    -- 对端重名造成同一 canonical 行在不同批次两次补槽；最后一个槽才是已提交事实。
    names.team_02_45='P94'
    Scan();assert(T.revision==revision+1 and #T.ordered==99 and select(2,T:GetPlayerSlot())==45)
    Scan();assert(T.revision==revision+1)
    names.team_02_45='P95';Scan();assert(T.revision==revision+2 and select(2,T:GetPlayerSlot())==44)
end)
Test('auto-role slot handles move, leave, join and full roster demand during discovery',function()
    local h=Boot(); local S=h.S
    S.Generation=1
    dofile('core/rs_demand.lua')
    dofile('services/rs_team_roster_v3.lua')
    local T=S.Services.TeamRosterV3
    local tasks,names={},{}
    local reads=0
    X2Unit={}
    S.Api={CallCapability=function(_,_,_,_,token) reads=reads+1;return true,names[token] end}
    S.Scheduler={tasks=tasks,RemoveTask=function(_,key) tasks[key]=nil end,
        AddOneShot=function(_,key,_,fn) tasks[key]=fn;return true end,RemoveOwner=function()end}
    S.Events={Subscribe=function()return true end}
    local function Run(key)
        local fn=assert(tasks[key]);tasks[key]=nil;assert(fn())
    end
    local function Finish()
        while T.scanJob do Run('v3_team_roster_slice') end
    end
    for i=1,100 do
        names[('team_%02d_%02d'):format(i>50 and 2 or 1,(i-1)%50+1)]='P'..i
    end
    names.player='P75'
    assert(T:AcquireConsumer('role',{playerSlotOnly=true}));Run(T.refreshTask);Finish()
    assert(T:GetSnapshot().playerSlotOnly and #T.ordered==1 and select(2,T:GetPlayerSlot())==25)
    local rev=T.revision
    reads=0;for i=1,100 do assert(T:Refresh('stable'));assert(not T.scanJob) end
    assert(reads==300 and T.revision==rev)
    names.team_02_25,names.team_02_48=names.team_02_48,names.team_02_25
    assert(T:Refresh('move'));Finish();assert(select(2,T:GetPlayerSlot())==48 and T.revision==rev+1)
    names.team_02_48='P101'
    assert(T:Refresh('leave'));Finish();assert(not T:GetPlayerSlot() and #T.ordered==1)
    names.team_02_49=names.player
    assert(T:Refresh('join'));local incomplete=assert(T.scanJob)
    assert(T:AcquireConsumer('healer'));assert(T.scanJob~=incomplete)
    Run(T.refreshTask);Finish()
    assert(not T:GetSnapshot().playerSlotOnly and #T.ordered==100 and T:IsMemberName('P101'))
    assert(select(2,T:GetPlayerSlot())==49)
    assert(T:AcquireConsumer('stats'));assert(T:ReleaseConsumer('healer'))
    names.team_02_48='P102';assert(T:Refresh('changed_other'));Finish()
    assert(T:IsMemberName('P102') and not T:IsMemberName('P101'))
    assert(T:ReleaseConsumer('stats'));Run(T.refreshTask);Finish()
    assert(#T.ordered==1 and T:GetSnapshot().playerSlotOnly and not T:IsMemberName('P102'))
    names.team_01_01=nil;names.team04=names.player
    assert(T:Refresh('joint_to_single'));Finish()
    local team,member=T:GetPlayerSlot();assert(team==1 and member==4)
    assert(T:ReleaseConsumer('role') and #T.ordered==0 and not T:GetPlayerSlot())
end)
print('COMBAT_HEALTH_PERFORMANCE_RESULT passed=' .. passed .. ' failed=' .. failed)
if failed > 0 then os.exit(1) end
