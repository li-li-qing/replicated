-- Replicated Suite · 历史故障与实时统计隔离回归
-- 使用真实 Persistence、采集策略和统计 Domain；原生存档仅写内存，不读写玩家文件。
local passed,failed=0,0
local function Test(name,fn)
    local ok,err=xpcall(fn,debug.traceback)
    if ok then passed=passed+1;print('PASS history-isolation '..name)
    else failed=failed+1;print('FAIL history-isolation '..name..': '..tostring(err)) end
end
local function Boot()
    local h=dofile('tools/rs_gear_page_test_host.lua')({});local S=h.S
    S.Events={Publish=function()end,SubscribeInternal=function()return true end,UnsubscribeInternal=function()end,
        SubscribeOptional=function()return true end}
    S.Scheduler={callbacks={},AddOneShot=function(self,id,_,fn)self.callbacks[id]=fn;return true end,
        RemoveTask=function(self,id)self.callbacks[id]=nil end,SetTaskModule=function()end}
    S.Services.UnitIdentityV3={player={id='self-id',name='Self'},IsPlayerName=function(_,name)return name=='Self'end,
        RefreshPlayerIdentity=function(self)return self.player end}
    S.Utils.GetServerTime=function()return {year=2026,month=11,day=15,hour=12,minute=30}end
    S.Services.CombatEventBusV3={Subscribe=function(self,_,callback)self.callback=callback;return true end,
        Unsubscribe=function(self)self.callback=nil;return true end,GetHealth=function()return {coverageState='FULL'}end}
    local function Relation(name)return name=='Self' and 'SELF' or 'OPPONENT'end
    S.Services.CombatRelationV3={AcquireConsumer=function()return true end,ReleaseConsumer=function()return true end,
        ApplyKind=function()return true end,GetHealth=function()return {}end,
        GetUnit=function(_,name)return {kind='PLAYER',relation=Relation(name)}end,
        GetRelationAt=function(_,name)return Relation(name)end,
        RecordCombatFact=function(_,fact)return true,{sourceRelation=Relation(fact.sourceName),targetRelation=Relation(fact.targetName)}end}
    dofile('core/rs_demand.lua')
    dofile('services/rs_combat_analytics_v3.lua')
    dofile('features/combat/analytics/rs_combat_metric_common.lua')
    dofile('features/combat/analytics/rs_combat_analytics_metrics.lua')
    dofile('features/combat/analytics/rs_combat_analytics_store.lua')
    dofile('features/combat/analytics/rs_combat_personal_history.lua')
    dofile('features/combat/analytics/rs_combat_analytics_feature.lua')
    dofile('features/combat/dps/rs_dps_store.lua')
    dofile('features/combat/dps/rs_dps_feature.lua')
    dofile('features/combat/dps/rs_dps_domain.lua')
    h.A,h.F,h.D=S.Services.CombatAnalyticsV3,S.Features.CombatAnalytics,S.Features.DPS
    h.H,h.P=h.F.PersonalHistory,S.Persistence
    h.store=h.P:GetStore(h.H.StoreId);h.key=assert(h.P:ResolveStoreKey(h.store))
    function h:Fact(category,source,target,amount)
        self.ms=self.ms+2000
        self.A:_DispatchFact({category=category,kind=category,sourceName=source,targetName=target,
            sourceId=source=='Self' and 'self-id' or 'enemy-id',targetId=target=='Self' and 'self-id' or 'enemy-id',
            sourceKind='PLAYER',targetKind='PLAYER',amount=amount or 0,receivedAt=self.ms,sequence=self.ms,
            abilityId=11,abilityName='Hit'})
    end
    function h:CheckLiveCounters()
        self:Fact('damage','Self','Enemy',100);self:Fact('damage','Enemy','Self',40)
        self:Fact('heal','Self','Self',60);self:Fact('death','Self','Enemy');self:Fact('death','Enemy','Self')
        local rows=self.D:GetCombatOverview().rows;local me
        for _,row in ipairs(rows)do if row.name=='Self' then me=row end end
        assert(me and me.damage==100 and me.taken==40 and me.heal==60 and me.kills==1 and me.deaths==1,
            'five real-time counters must keep collecting when history is unavailable')
    end
    return h
end
local function CorruptHistory(h)
    local raw=dofile('tools/fixtures/combat_history_schema2_npc_retired_20261007.lua')
    raw.payload.totals.kills=999
    h.disk[h.key]=raw
    return assert(h.P:FingerprintPayload(raw,h.store.encodedBudget))
end
Test('corrupt history does not block real-time startup or overwrite the old archive',function()
    local h=Boot();local original=CorruptHistory(h)
    assert(h.F:Initialize());assert(h.D:Initialize())
    local ok,err=h.D:Enable('history_isolation')
    assert(ok==true,'corrupt personal history blocked live statistics: '..tostring(err))
    assert(h.F:Enable('history_isolation'),'analytics entry must also start')
    assert(h.A.activeMetrics.kills and h.A.activeMetrics.dps_core and not h.A.activeMetrics.personal_history)
    local writes,reads,failures=h.writes,h.reads,h.P.stats.integrityLoadChecks
    h:CheckLiveCounters()
    local history=h.F:GetPersonalHistoryProjection()
    assert(history.available==false and history.error:find('integrity_failed',1,true),'bad history must remain visibly unavailable')
    assert(h.store.writeFenced and not h.P:IsStoreLoaded(h.H.StoreId) and not h.store.dirty,'history fence was bypassed')
    assert(h.P:FingerprintPayload(h.disk[h.key],h.store.encodedBudget)==original,'bad archive was changed')
    assert(h.writes==writes and h.clears==0,'live collection wrote or cleared a protected archive')
    assert(h.reads==reads and h.P.stats.integrityLoadChecks==failures,'combat retried a terminal history load')
    assert(h.F:Disable('history_isolation'));assert(h.D:Disable('history_isolation'))
    assert(h.A.consumerCount==0 and h.S.Services.CombatEventBusV3.callback==nil,'disable leaked consumers')
    assert(h.D:Enable('history_isolation_restart'),'re-enabling must remain usable')
    assert(h.D:Disable('history_isolation_restart'))
end)
Test('healthy history still accumulates and survives a durable reload',function()
    local h=Boot();assert(h.F:Initialize());assert(h.D:Initialize());assert(h.D:Enable('healthy_history'))
    assert(h.A.activeMetrics.kills and h.A.activeMetrics.dps_core and h.A.activeMetrics.personal_history)
    h:CheckLiveCounters()
    local t=h.H.state.totals
    assert(t.damage==100 and t.taken==40 and t.healing==60 and t.kills==1 and t.deaths==1,'healthy history stopped recording')
    assert(h.P:SaveStore(h.H.StoreId,{durable=true}))
    h.store.loaded=false;h.H.loaded=false;assert(h.H:EnsureLoaded())
    local projection=h.H:GetProjection()
    assert(projection.available and projection.totals.damage==100 and projection.totals.kills==1 and projection.totals.deaths==1)
    assert(h.D:Disable('healthy_history'))
end)
Test('a missing history implementation remains a genuine startup error',function()
    local h=Boot();h.F.PersonalHistory=nil;assert(h.D:Initialize())
    local ok,err=h.D:Enable('missing_history')
    assert(ok==false and tostring(err):find('personal history unavailable',1,true),'missing implementation was silently ignored')
    assert(h.A.consumerCount==0,'rejected startup left a consumer')
end)
if arg and arg[1] then
    Test('captured failed archive permits live collection while preserving its exact contents',function()
        local h=Boot();local raw=dofile(arg[1]);local scope=raw.__rsmeta.scopeIdentityFingerprint
        local originalResolve=h.P.ResolveStoreKey
        function h.P:ResolveStoreKey(store)
            if store==h.store then return h.key,nil,scope end
            return originalResolve(self,store)
        end
        h.disk[h.key]=raw;local original=assert(h.P:FingerprintPayload(raw,h.store.encodedBudget))
        assert(h.F:Initialize());assert(h.D:Initialize());assert(h.D:Enable('captured_history'))
        h:CheckLiveCounters()
        assert(h.store.writeFenced and not h.A.activeMetrics.personal_history)
        assert(h.P:FingerprintPayload(h.disk[h.key],h.store.encodedBudget)==original and h.clears==0)
        assert(h.D:Disable('captured_history'))
    end)
end
print('history-isolation results: '..passed..' passed / '..failed..' failed')
if failed>0 then os.exit(1)end
