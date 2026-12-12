-- Replicated Suite · 战斗基础统计测试
-- 作者：Replicated
-- QQ群：1104129461
-- 从 replicatedsuite 目录用 Lua 5.1 运行；原生边界为替身，业务实现保持真实。
local function Copy(t) if type(t)~='table' then return t end local out={} for k,v in pairs(t) do out[k]=Copy(v) end return out end
local now=1000
ReplicatedSuite={Generation=1,NowMs=function() return now end,SafeTraceback=tostring,Utils={DeepCopy=Copy},Services={},Features={},Data={}}
local S=ReplicatedSuite
S.Utils.GetServerTime=function() return {year=2026,month=10,day=5,hour=12,minute=30} end
S.Services.UnitIdentityV3={player={id='self-id',name='Self'},IsPlayerName=function(_,n) return n=='Self' end,RefreshPlayerIdentity=function(self) return self.player end}
S.Events={native={},Publish=function() end,SubscribeInternal=function() return true end,UnsubscribeInternal=function() end,SubscribeOptional=function(self,event) self.native[event]=true;return true end}
S.Scheduler={callbacks={},AddOneShot=function(self,id,delay,callback) self.callbacks[id]=callback;return true end,RemoveTask=function(self,id) self.callbacks[id]=nil end,SetTaskModule=function() end}
S.Services.CombatEventBusV3={Subscribe=function(self,owner,cb,opts) self.callback=cb;self.scope=opts.scope;return true end,Unsubscribe=function(self) self.callback=nil;return true end,GetHealth=function() return {coverageState='FULL'} end}
S.FeatureRuntime={RegisterImplementation=function(self,id,f) self[id]=f;return true end,GetSnapshot=function(self,id) return {enabled=self[id] and self[id].enabled==true} end}
S.Persistence={Scope={Account='Account',Character='Character'},Lifetime={Permanent='Permanent'},V3KeyPrefix='rs.v3.',stores={},disk={},loaded={}}
local P=S.Persistence
function P:GetStore(id) return self.stores[id] end
function P:RegisterV3Store(spec) self.stores[spec.id]=spec;return spec end
function P:IsStoreLoaded(id) return self.loaded[id]==true end
function P:LoadStore(id) local s=self.stores[id];s.apply(Copy(self.disk[id] or s.default()));self.loaded[id]=true;return self.disk[id] and true or 'empty' end
function P:MarkDirty(id) if self.fail then return false,'save_failure' end return true end
function P:MutateStore(id,fn) local before=Copy(self.stores[id].get());local ok,err=fn();if ok==false or self.fail then self.stores[id].apply(before);return false,err or 'save_failure' end return self:MarkDirty(id) end
dofile('core/rs_demand.lua')
dofile('services/rs_combat_analytics_v3.lua')
dofile('features/combat/analytics/rs_combat_metric_common.lua')
dofile('features/combat/analytics/rs_combat_analytics_metrics.lua')
dofile('features/combat/analytics/rs_combat_analytics_store.lua')
dofile('features/combat/analytics/rs_combat_personal_history.lua')
dofile('features/combat/analytics/rs_combat_history_kill_targets.lua')
dofile('features/combat/analytics/rs_combat_analytics_feature.lua')
local A,F=S.Services.CombatAnalyticsV3,S.Features.CombatAnalytics
local function Relation(name) return name=='Self' and 'SELF' or (name=='Other' and 'FRIENDLY' or 'OPPONENT') end
S.Services.CombatRelationV3={AcquireConsumer=function() return true end,ReleaseConsumer=function() return true end,ApplyKind=function() return true end,GetHealth=function() return {} end,
    GetUnit=function(_,name) return {kind=name=='Npc' and 'NPC' or 'PLAYER',relation=Relation(name)} end,GetRelationAt=function(_,name) return Relation(name) end,
    RecordCombatFact=function(_,fact) return true,{sourceRelation=Relation(fact.sourceName),targetRelation=Relation(fact.targetName)} end}
dofile('features/combat/dps/rs_dps_store.lua')
dofile('features/combat/dps/rs_dps_feature.lua')
dofile('features/combat/dps/rs_dps_domain.lua')
local D=S.Features.DPS
local store=P.stores[F.StoreId]
local historical=store.migrate({selectedMetric='control',metricEnabled={control=true},selectedValues={kills='assists'}},1)
assert(historical.selectedMetric=='control' and historical.selectedValues.kills=='assists','canonical old preferences must survive')
P.disk[F.StoreId]=Copy(historical)
assert(D:Initialize());assert(D:Enable('basic_test'))
for _,id in ipairs({'encounter','performance','casts','control','songcraft','utility','aura','mechanics'}) do
    assert(A.activeMetrics[id]~=true,'advanced metric must stay suspended: '..id)
    local count=A.consumerCount
    assert(A:AcquireConsumer('stale_advanced',{metrics={id}},'stale')==false,'stale callers must not restart '..id)
    assert(A.consumerCount==count and not A:HasConsumer('stale_advanced'),'rejected lease must be atomic')
    assert(F.Commands:SetMetricEnabled(id,true)==false,'stale settings cannot re-enable '..id)
    assert(F.Commands:ClearMetric(id)==false,'stale clear command must not clear the basic kill/death session')
end
assert(A.activeMetrics.kills and A.activeMetrics.dps_core and A.activeMetrics.personal_history,'only the shared basic counters and history run')
for eventName in pairs(S.Events.native) do
    assert(eventName=='PLAYER_HONOR_POINT_CHANGED_IN_HPW','basic statistics subscribed to cast/aura events')
end
assert(#A:ListMetrics(false)==1 and A:ListMetrics(false)[1].id=='kills','public analytics list excludes suspended metrics')
assert(F:GetSelectedMetric()=='kills' and F:GetSelectedValueKey('kills')=='kills','old control/assist selection must resolve to supported view')
assert(F.Commands:SetSelectedValue('kills','assists')==false,'assist option must be rejected')
assert(P.stores[F.StoreId].get().selectedValues.kills=='assists','runtime fallback must not rewrite old preferences')
local function Fact(category,source,target,amount,kind)
    now=now+2000
    A:_DispatchFact({category=category,kind=kind or category,sourceName=source,targetName=target,sourceKind='PLAYER',targetKind=target=='Npc' and 'NPC' or 'PLAYER',amount=amount or 0,receivedAt=now,sequence=now,abilityId=11,abilityName='Hit'})
end
local function Rows() local p=D:GetCombatOverview();local out={} for _,r in ipairs(p.rows) do out[r.name]=r end return out,p end
Fact('damage','Self','Enemy',100);Fact('damage','Enemy','Self',40);Fact('heal','Self','Self',60)
Fact('death','Self','Enemy');Fact('death','Enemy','Self');Fact('damage','Self','Npc',30);Fact('death','Self','Npc')
local rows,p=Rows();local me=assert(rows.Self)
local names=assert(F.PersonalHistory:GetKillTargets('2026-10-05'))
assert(#names.rows==1 and names.rows[1].name=='Enemy' and names.rows[1].kills==1,'confirmed personal kill must be retained by server date')
local nameStore=P.stores['v3.combat_history_kill_targets']
P.disk[nameStore.id]=Copy(nameStore.get());P.loaded[nameStore.id]=nil;nameStore.apply(nil)
names=assert(F.PersonalHistory:GetKillTargets('2026-10-05'))
assert(#names.rows==1 and names.rows[1].name=='Enemy','kill names must survive store reload')
assert(#assert(F.PersonalHistory:GetKillTargets('2026-10-04')).rows==0,'names cannot leak into another day')
assert(#p.rows==1 and me.damage==130 and me.taken==40 and me.heal==60 and me.kills==1 and me.deaths==1,'NPC damage remains while only player kills count')
assert(me.assists==nil and me.dps==nil and me.npcKills==nil,'overview calculates only five statistics')
local before=A.metricDispatches
for i=1,10000 do A:_DispatchFact({category='damage',kind='damage',sourceName='Other'..i,targetName='Enemy',amount=100,receivedAt=now}) end
assert(A.metricDispatches==before,'self scope must discard crowds before dispatch')
assert(F.Commands:SetCollectionScope('all'))
-- 贡献者数量超过旧的单目标助攻上限时仍应计入直接击杀者，且不再保存贡献者映射。
for i=1,100 do Fact('damage','Contributor'..i,'CrowdVictim',1) end
local ledger=assert(A:GetMetric('kills').state.targets.CrowdVictim)
assert(ledger.sources==nil and ledger.sourceCount==nil and ledger.latest==nil,'do not allocate assist contributors or inferred last-damage source')
Fact('damage','Self','CrowdVictim',200);Fact('damage','Other','CrowdVictim',80);Fact('death','Other','CrowdVictim')
Fact('heal','Self','Other',50);Fact('damage','Other','Self',25);Fact('death','Other','NoDamage')
rows,p=Rows();me=assert(rows.Self)
assert(me.damage==200 and me.heal==50 and me.taken==25 and me.assists==nil,'all scope uses same five counters without assists')
assert(rows.Other.kills==2 and rows.NoDamage.deaths==1,'direct kill and death-only actor are retained')
assert((F.PersonalHistory.state.totals.assists or 0)==0,'no new personal assists in all scope')
before=A.metricDispatches
local received=A.factsReceived
Fact('aura','Self','Other',0,'aura_apply')
assert(A.metricDispatches==before,'aura facts dispatch no metrics')
assert(A.factsReceived==received,'unused categories stop before allocating the metric fact snapshot')
-- 保留旧存档中的计数器，但不能继续递增已停用的计数。
local h=F.PersonalHistory
h.state.totals.assists=9;h.state.days['2026-10-05'].assists=9
local revision=h.revision
h:Record({assists=3,unattributedParticipations=4,unknownTargetKills=2})
assert(h.state.totals.assists==9 and h.revision==revision,'discard paused history increments before dirtying the store')
Fact('damage','Self','AnotherEnemy',1);Fact('death','Other','AnotherEnemy')
assert(h.state.totals.assists==9,'legacy assists preserved without accumulation')
local saved=Copy(P.stores[h.StoreId].get())
P.disk[h.StoreId]=saved;P.loaded[h.StoreId]=nil;P.stores[h.StoreId].apply(nil);assert(h:EnsureLoaded())
local t=F:GetPersonalHistoryProjection({fromDate='2026-10-05',toDate='2026-10-05'}).totals
assert(t.damage==331 and t.taken==65 and t.healing==110 and t.kills==1 and t.npcKills==nil and t.deaths==1 and t.assists==9,'five statistics and legacy data survive reload and range query')
P.fail=true
assert(F.Commands:SetCollectionScope('self')==false and A:GetCollectionScope()=='all' and F:GetCollectionScope()=='all','failed save rolls back scope')
P.fail=false
assert(D:Disable('basic_test'));assert(A.consumerCount==0 and S.Services.CombatEventBusV3.callback==nil,'disabled statistics release the shared bus')
assert(D.Commands:ClearOverview('basic_clear'));assert(#D:GetCombatOverview().rows==0,'clear resets five live counters')
assert(F:GetPersonalHistoryProjection().totals.damage==331,'clear leaves permanent personal history intact')

-- 复现已导出现场：伤害已采集，双方类型缺失且同属团队，三条 7520 全部等待模式补证。
local relation=S.Services.CombatRelationV3
local originalGetUnit,originalGetRelationAt,originalRecord=relation.GetUnit,relation.GetRelationAt,relation.RecordCombatFact
relation.GetUnit=function() return nil end
relation.GetRelationAt=function(_,name) return name=='Self' and 'SELF' or 'TEAM' end
relation.RecordCombatFact=function(self,fact) return true,{sourceRelation=self:GetRelationAt(fact.sourceName),targetRelation=self:GetRelationAt(fact.targetName)} end
assert(D:Enable('pending_overview_test'));assert(F.Commands:SetCollectionScope('self'))
local function PendingDamage(source,target,amount)
    now=now+2000
    A:_DispatchFact({category='damage',kind='spell_damage',sourceName=source,targetName=target,
        amount=amount,receivedAt=now,sequence=now,rawAbilityId=12,abilityName='Pending Hit'})
end
local historyBefore=F:GetPersonalHistoryProjection().totals.damage
for _,amount in ipairs({3000,2520,2000}) do PendingDamage('Self','DuelMate',amount) end
local health=D.Domain:GetHealth()
assert(health.classifiedUnknown==3 and health.unresolvedDamage==7520,'fixture must reproduce pending damage, not resolved PVP/PVE')
rows,p=Rows();me=assert(rows.Self,'pending-only self actor must appear in overview')
assert(me.damage==7520 and #p.rows==1,'all received damage must appear before mode classification')
assert(me.side=='friendly' and me.self==true,'mode uncertainty must not hide verified self in side filters')
assert(((me.modeValues.PVP or {}).damage or 0)==0 and ((me.modeValues.PVE or {}).damage or 0)==0,'pending damage must not be guessed into a mode')
assert(F:GetPersonalHistoryProjection().totals.damage==historyBefore+7520,'overview must not write or duplicate history')
assert(Rows().Self.damage==7520,'cached projection must not add pending damage again')

-- 迟到类型让原事件转入 PVP；总览金额守恒，待确认账本清空。
relation.GetUnit=function() return {kind='PLAYER'} end
assert(D.Domain:ReplayPending('player_kind_arrived'))
me=Rows().Self
assert(me.damage==7520 and me.modeValues.PVP.damage==7520,'reclassification must move, not duplicate, pending damage')
assert(me.modeValues.UNKNOWN==nil,'undone zero-amount pending rows must not remain in overview')
assert(D.Domain:GetHealth().unresolvedDamage==0 and D.Domain.pendingCount==0,'resolved rows must leave pending ledger')

-- 只有承伤的自身行也必须保留；不能用“伤害大于零”的排行过滤丢掉它。
assert(D.Commands:ClearOverview('pending_taken_test'))
relation.GetUnit=function() return nil end
relation.GetRelationAt=function(_,name) return name=='Self' and 'SELF' or 'OPPONENT' end
PendingDamage('UnknownEnemy','Self',71)
me=assert(Rows().Self,'pending taken-only self must appear in overview')
assert(me.damage==0 and me.taken==71 and me.side=='friendly','pending taken must survive damage ranking projection')

-- 全员范围下，模式未定的双方各保留自己的输出/承伤；未知阵营不能被猜成友方。
assert(F.Commands:SetCollectionScope('all'))
relation.GetRelationAt=function() return 'UNKNOWN' end
PendingDamage('UnknownA','UnknownB',53)
rows,p=Rows()
assert(rows.UnknownA.damage==53 and rows.UnknownB.taken==53,'all-scope pending source and target must both appear')
assert(rows.UnknownA.side=='unknown' and rows.UnknownB.side=='unknown','unproven sides remain unknown')

-- 共享候选有界；自身金额很小时也不能被 512 名未分类单位挤出总览。
assert(D.Commands:ClearOverview('pending_self_cap'))
relation.GetRelationAt=function(_,name) return name=='Self' and 'SELF' or 'TEAM' end
PendingDamage('Self','DuelMate',1)
for index=1,520 do PendingDamage('Crowd'..index,'CrowdTarget',100) end
me=assert(Rows().Self,'bounded unresolved projection must preserve the verified self candidate')
assert(me.damage==1 and me.self==true,'crowd truncation must not remove own pending damage')
relation.GetUnit,relation.GetRelationAt,relation.RecordCombatFact=originalGetUnit,originalGetRelationAt,originalRecord
assert(D:Disable('pending_overview_test'))
assert(D.Commands:ClearOverview('pending_cleanup'));assert(#D:GetCombatOverview().rows==0,'clear must remove pending overview rows')
print('PASS pending overview / 7520 damage / pending taken / reclassification conservation / self and all scopes')
-- 真实关系租约：只看本人战绩时不订全团；多人消费者、类别切换及存档回滚都不能丢失类型证据。
local rosterStarts=0
S.Services.TeamRosterV3={AcquireConsumer=function() rosterStarts=rosterStarts+1;return true end,ReleaseConsumer=function()return true end}
dofile('services/rs_combat_relation_v3.lua')
local relation=S.Services.CombatRelationV3
assert(F.Commands:SetCollectionScope('self'))
assert(D.Commands:SetTrackingEnabled('damage',false));assert(D.Commands:SetTrackingEnabled('healing',false))
assert(D:Enable('self_kills') and rosterStarts==0 and relation.consumerCount==1 and not relation.rosterHeld)
assert(relation:ApplyKind('Enemy','PLAYER'))
assert(relation:AcquireConsumer('other') and relation.rosterHeld and rosterStarts==1)
assert(relation:ReleaseConsumer('other') and not relation.rosterHeld and relation:GetUnit('Enemy').kind=='PLAYER')
assert(D.Commands:SetTrackingEnabled('healing',true) and relation.rosterHeld and rosterStarts==2)
P.fail=true
assert(not D.Commands:SetTrackingEnabled('healing',false) and relation.rosterHeld and D:IsTrackingCategoryEnabled('heal'))
P.fail=false
assert(D.Commands:SetTrackingEnabled('healing',false) and not relation.rosterHeld)
assert(F.Commands:SetCollectionScope('all') and relation.rosterHeld)
assert(F.Commands:SetCollectionScope('self') and not relation.rosterHeld)
assert(D:Disable() and relation.consumerCount==0)
print('PASS kill-only roster demand, shared type evidence, live settings and save rollback')
print('PASS five basic statistics / retired NPC kills with PVE damage preserved / suspended advanced metrics / no assist ledger / self crowd filter / history compatibility / lease rollback')
