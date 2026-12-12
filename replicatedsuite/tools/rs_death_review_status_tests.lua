-- Replicated Suite · 死亡复盘状态测试
-- 作者：Replicated
-- QQ群：1104129461
-- 真实 Authority/Aura 投影/Store/Core；Native 读取、时钟和调度边界采用明确模型。
local passed, failed = 0, 0
local function Copy(v) if type(v)~='table' then return v end local o={};for k,x in pairs(v) do o[k]=Copy(x) end;return o end
local function Test(name,fn) local ok,err=pcall(fn);if ok then passed=passed+1;print('PASS death-status '..name) else failed=failed+1;print('FAIL death-status '..name..': '..tostring(err)) end end
local function Boot(disk)
    local h={disk=Copy(disk or {}),at=4000,tasks={},reads=0,lookups={}}
    ADDON={LoadData=function(_,k)return Copy(h.disk[k])end,SaveData=function(_,k,v)h.disk[k]=Copy(v);return true end,ClearData=function(_,k)h.disk[k]=nil;return true end}
    ReplicatedSuite={Features={},Services={},RSUI={},UI={CreateWindowShell=function()error('Native UI unavailable')end},NowMs=function()return h.at end,SafeTraceback=debug.traceback}
    local s=ReplicatedSuite
    dofile('core/rs_utils.lua');dofile('core/rs_reuse.lua');dofile('core/rs_demand.lua');dofile('core/rs_api.lua');dofile('core/rs_api_capabilities.lua')
    dofile('core/rs_persistence_transport.lua');dofile('core/rs_persistence.lua');dofile('ui/framework/rs_ui_floating_surface.lua')
    dofile('features/combat/death_review/rs_death_review_store.lua')
    local f=s.Features.DeathReview;assert(f:EnsureStoreLoaded());f.enabled=true;f.auraConsumerHeld=true
    s.Services.UnitIdentityV3={IsPlayerName=function(_,name)return name=='Me'end}
    s.Services.SkillMetadataV3={GetSkillInfo=function(_,id)h.lookups[#h.lookups+1]=id;return {iconPath='skill/'..id..'.dds'}end}
    dofile('services/rs_aura_observation_v3.lua')
    local aura=s.Services.AuraObservationV3
    h.actualSnapshotRead=aura.GetSnapshot
    function aura:GetSnapshot(_,options) h.reads=h.reads+1;h.options=options;return Copy(h.snapshot) end
    s.Scheduler={AddOneShot=function(_,id,delay,fn)h.tasks[id]=fn;return true end,RemoveTask=function(_,id)h.tasks[id]=nil;return true end}
    dofile('features/combat/death_review/rs_death_review_authority.lua')
    function h:Lane(id,name,path,time) return {available=true,reliable=true,complete=true,count=1,rows={{effectId=id,data={name=name,path=path,stack=2,timeLeft=time}}}} end
    h.snapshot={buff=h:Lane(11,'护盾','buff.dds',8000),debuff=h:Lane(22,'流血','debuff.dds',3000)}
    function h:Damage(kind,id,time) h.at=time or h.at;f.Authority:OnCombatFact({kind=kind,category='damage',targetName='Me',sourceName='Enemy',abilityName='Test',amount=321,rawAbilityId=id,receivedAt=h.at,sequence=1}) end
    return h,s,f,s.Persistence
end
Test('long incoming burst keeps the last 96 in order without shifting old hits',function()
    local h,s,f=Boot()
    f.State.settings.showDebuffs=false
    local a=f.Authority
    local remove, shifted=table.remove,0
    table.remove=function(t,i)
        if t==a.incoming and i==1 then shifted=shifted+#t-1 end
        return remove(t,i)
    end
    local ok,err=pcall(function()
        for i=1,10000 do
            a:OnCombatFact({category='damage',targetName='Me',sourceName='Enemy',abilityName='Hit',
                sequence=i,amount=i,receivedAt=5000})
        end
    end)
    table.remove=remove
    assert(ok,err)
    local snapshot=a:GetIncomingSnapshot()
    assert(#snapshot==96 and snapshot[1].sequence==9905 and snapshot[96].sequence==10000)
    snapshot[1].amount=0
    local record=a:FinalizeDeath(5000,10001)
    assert(#record.events==96 and record.totalDamage==(9905+10000)*48 and a.incomingAccepted==10000)
    for i,row in ipairs(record.events) do assert(row.amount==9904+i) end
    assert(record.lethal.amount==10000 and a:GetHealth().incoming==0)
    for i=1,96 do h:Damage('spell_damage',10,6000) end
    h:Damage('spell_damage',11,50000)
    local slots=0
    for key in pairs(a.incoming) do if type(key)=='number' then slots=slots+1 end end
    assert(slots==1,'expired incoming events remained referenced')
    assert(a:GetHealth().incoming==1 and #a:FinalizeDeath(50000,2).events==1)
    assert(shifted==0,'old event slots shifted: '..shifted)
end)
Test('both lanes keep icon stack and millisecond duration',function()
    local h,s,f=Boot();assert(f.Authority:SampleDebuffs(4000,true));assert(h.options.buff==true)
    local r=f.Authority:FinalizeDeath(5000,2)
    assert(#r.buffs==1 and #r.debuffs==1);assert(r.buffs[1].path=='buff.dds' and r.debuffs[1].timeLeft==3000)
    assert(r.statusSnapshot.time==4000 and r.statusSnapshot.buff=='complete')
end)
Test('death notification freezes before post-death empty reads and pending samples',function()
    local h,s,f=Boot();assert(f.Authority:SampleDebuffs(4000,true));h.at=5000
    f.Authority:OnCombatFact({kind='death_notice',subjectName='Me',receivedAt=5000,sequence=2})
    h.snapshot={buff={available=true,reliable=true,complete=true,rows={}},debuff={available=true,reliable=true,complete=true,rows={}}}
    assert(f.Authority:SampleDebuffs(5010,true));assert(h.tasks.death_review_finalize());local r=f.Authority:GetRecord()
    assert(#r.buffs==1 and r.statusSnapshot.time==4000,'post-death cleared snapshot replaced frozen capture')
    assert(h.reads==1,'death performed another Native scan')
end)
Test('unavailable and truncated lanes never claim a verified empty state',function()
    local h,s,f=Boot();h.snapshot.buff.available=false;h.snapshot.debuff.complete=false;h.snapshot.debuff.reliable=false
    assert(f.Authority:SampleDebuffs(4000,true));local r=f.Authority:FinalizeDeath(5000,2)
    assert(r.statusSnapshot.buff=='unavailable' and r.statusSnapshot.debuff=='partial');assert(#r.buffs==0 and #r.debuffs==1)
end)
Test('no pre-death capture is unknown and never borrows a future sample',function()
    local h,s,f=Boot();assert(f.Authority:SampleDebuffs(5100,true));local r=f.Authority:FinalizeDeath(5000,2)
    assert(#r.buffs==0 and #r.debuffs==0 and r.statusSnapshot.buff=='uncollected')
end)
Test('skill icons resolve only verified spell IDs outside combat dispatch',function()
    local h,s,f=Boot();h:Damage('melee_damage',123,4100);h:Damage('spell_damage',456,4300)
    assert(#h.lookups==0,'Native metadata read inside combat callback');local r=f.Authority:FinalizeDeath(5000,2)
    assert(r.events[1].abilityId==nil and r.events[2].abilityId==456);assert(r.events[2].iconPath=='skill/456.dds')
    assert(#h.lookups==1);local rows=f.Authority:GetTimelineRows();assert(rows[2].iconPath=='skill/456.dds')
end)
Test('new record icons and statuses survive a real cold roundtrip',function()
    local h,s,f,p=Boot();h:Damage('spell_damage',456,4000);assert(f.Authority:SampleDebuffs(4000,true));local r=f.Authority:FinalizeDeath(5000,2)
    assert(f.Authority.volatileRecord==nil,'record did not persist')
    local h2,s2,f2=Boot(h.disk);local loaded=assert(f2:LoadRecord(f.State.history.entries[1].storageId))
    assert(loaded.buffs[1].path==r.buffs[1].path and loaded.events[1].iconPath==r.events[1].iconPath)
end)
Test('schema1 disk fingerprint remains valid and missing buff capture stays missing',function()
    local h,s,f,p=Boot()
    -- 旧分片是 schema1 默认 payload 外壳，canonical 为原始 schema1 normalize 结果。
    local id=assert(f:EnsureRecordStore(1));local old=p:GetStore(id)
    old.schemaVersion=1;old.encode=nil;old.decode=nil;old.migrate=function(v)return Copy(v)end
    assert(f:CommitDeathRecord({serial=1,time=4000,events={{time=4000,source='A',ability='B',amount=1}},debuffs={{effectId=22,name='Legacy',stack=1,path='old.dds'}}}))
    local oldRecord=Copy(f.Records[1]);local h2,s2,f2,p2=Boot(h.disk);local r=assert(f2:LoadRecord(1))
    assert(r.schemaVersion==1 and r.buffs==nil and r.statusSnapshot==nil and r.debuffs[1].path=='old.dds')
    assert(p2:GetStore('v3.death_review.record.1').writeFenced~=true)
    assert(s2.Utils.DeepEqual==nil or s2.Utils.DeepEqual(r,oldRecord))
end)
Test('96 mixed damage rows plus 32 buffs and 32 debuffs fit the native shard budget',function()
    local h,s,f,p=Boot();local events,buffs,debuffs={},{},{}
    for i=1,96 do local id=i%8;events[i]={time=4000+i,source='Enemy '..id,ability='混合伤害技能 '..id,abilityId=456+id,iconPath='ui/icon/skill_mixed_damage_'..id..'.dds',amount=321} end
    for i=1,32 do buffs[i]={effectId=i,name='死亡前增益 '..i,stack=1,timeLeft=10000,path='ui/icon/buff_death_review_'..i..'.dds'};debuffs[i]={effectId=100+i,name='死亡前减益 '..i,stack=2,timeLeft=3000,path='ui/icon/debuff_death_review_'..i..'.dds'} end
    local ok,r=f:CommitDeathRecord({schemaVersion=2,serial=1,time=5000,events=events,buffs=buffs,debuffs=debuffs,statusSnapshot={time=4000,buff='complete',debuff='complete'}})
    assert(ok,tostring(r));local st=p:GetStore('v3.death_review.record.1');assert(st.lastNativeByteEstimate<14336,tostring(st.lastNativeByteEstimate));assert(#r.events==96 and #r.debuffs==32 and #r.buffs==32)
    local _,_,reloaded=Boot(h.disk);local cold=assert(reloaded:LoadRecord(1));assert(#cold.events==96 and #cold.buffs==32 and cold.debuffs[32].path==r.debuffs[32].path)
end)
Test('status lifecycle events defer and coalesce reads then release on shutdown',function()
    local h,s,f=Boot();f.enabled=false;f.auraConsumerHeld=false
    local listeners={};s.Events={SubscribeOptional=function(_,event,owner,fn)listeners[event]={owner,fn};return true end,
        UnsubscribeOwner=function(_,owner)for event,row in pairs(listeners)do if row[1]==owner then listeners[event]=nil end end end}
    local aura=s.Services.AuraObservationV3;aura.AcquireConsumer=function()return true end;aura.ReleaseConsumer=function()return true end
    local interest
    s.Services.CombatEventBusV3={Subscribe=function()return true end,Unsubscribe=function()return true end,
        SetFactInterest=function(_,owner,mask) assert(owner==f);interest=mask;return true end}
    s.FeatureRuntime={RegisterImplementation=function()return true end}
    dofile('features/combat/death_review/rs_death_review_feature.lua')
    assert(f:Enable());assert(h.reads==0 and listeners.BUFF_UPDATE and listeners.DEBUFF_UPDATE)
    assert(interest and interest.damage and not interest.heal and not interest.aura and not interest.miss)
    assert(h.tasks[f.Authority.debuffSampleTask]());h.tasks[f.Authority.debuffSampleTask]=nil
    listeners.BUFF_UPDATE[2](f,'add','mate');listeners.DEBUFF_UPDATE[2](f,'remove','slave')
    assert(not h.tasks[f.Authority.debuffSampleTask])
    h.at=4100;listeners.BUFF_UPDATE[2](f);listeners.DEBUFF_UPDATE[2](f);assert(h.reads==1)
    h.at=4200;assert(h.tasks[f.Authority.debuffSampleTask]());assert(h.reads==2)
    h.at=4300;listeners.BUFF_UPDATE[2](f);assert(f:Disable())
    assert(next(listeners)==nil and next(h.tasks)==nil and not f.auraConsumerHeld)
end)
Test('codec tampering is fenced and does not apply corrupt status rows',function()
    local h,s,f,p=Boot();assert(f.Authority:SampleDebuffs(4000,true));f.Authority:FinalizeDeath(5000,2)
    local st=p:GetStore('v3.death_review.record.1');local raw=assert(p:DecodePhysicalEnvelope(h.disk[st.resolvedKey]))
    if type(raw.buffs)=='table' then raw.buffs[1]='11,9999,2,8000,1' else raw.buffs='11,9999,2,8000,1' end
    h.disk[st.resolvedKey]=assert(p:EncodePhysicalEnvelope(raw))
    local h2,s2,f2,p2=Boot(h.disk);local r,err=f2:LoadRecord(1)
    assert(r==nil and p2:GetStore(st.id).writeFenced,'invalid dictionary pointer was accepted')
end)
Test('scheduler rejection never falls back to native reads inside combat dispatch',function()
    local h,s,f=Boot();s.Scheduler.AddOneShot=function()return false end
    h:Damage('spell_damage',456,4000)
    assert(h.reads==0 and #h.lookups==0 and f.Authority.debuffDeferFailures==1)
end)
Test('status-change edge bypasses a fresh empty shared Aura cache',function()
    local h,s,f=Boot();local aura=s.Services.AuraObservationV3
    aura.GetSnapshot=h.actualSnapshotRead;aura.Demand.count=1
    aura._ScanLane=function(_,_,lane)return Copy(h.snapshot[lane])end
    h.at=5000;h.snapshot.buff.rows={};h.snapshot.buff.count=0
    assert(aura:GetSnapshot('player',{buff=true,debuff=true,buffLimit=32,debuffLimit=32}))
    h.at=5020;h.snapshot.buff=h:Lane(11,'New shield','shield.dds',8000)
    assert(f.Authority:RequestDebuffSample(nil,true));assert(h.tasks[f.Authority.debuffSampleTask]())
    local r=f.Authority:FinalizeDeath(5060,2);assert(#r.buffs==1 and r.buffs[1].name=='New shield','fresh shared cache swallowed status event')
end)
Test('history orders by record serial before limiting and never by clock or session time',function()
    local h,s,f=Boot()
    local entries={{serial=8,clock='23:59:59',time=90000},{serial=10,clock='00:01:00',time=100},{serial=9,clock='00:00:01',time=50}}
    f.State.history.entries=entries;f.State.history.serial=10
    local reads,writes=0,0;local load,save=ADDON.LoadData,ADDON.SaveData
    ADDON.LoadData=function(...)reads=reads+1;return load(...)end
    ADDON.SaveData=function(...)writes=writes+1;return save(...)end
    local rows=f.Authority:GetHistoryRows(2)
    assert(rows[1].serial==10 and rows[2].serial==9,'latest records were not sorted before truncation')
    f.Authority.volatileRecord={serial=11,clock='00:00:00',time=1,lethal={source='unsaved'}}
    rows=f.Authority:GetHistoryRows(2)
    assert(rows[1].serial==11 and not rows[1].persisted and rows[2].serial==10,'unsaved latest record displaced the wrong history entry')
    f.Authority.volatileRecord={serial=10,clock='00:00:00',time=1,lethal={source='stale'}}
    rows=f.Authority:GetHistoryRows(10)
    assert(#rows==3 and rows[1].serial==10 and rows[1].persisted and rows[2].serial==9 and rows[3].serial==8,'stale volatile record duplicated a saved serial')
    assert(entries[1].serial==8 and entries[2].serial==10 and entries[3].serial==9,'read model sorted the stored index in place')
    assert(reads==0 and writes==0,'history sorting read or wrote storage')
end)
-- 2026-10-22 实机诊断：codec2 事件时间在 canonical 往返中从
-- 4.86385e+006 变成 4863850。这里只建模隐式数字转串，Native 仍为内存替身。
Test('numeric event and status rows survive lossy implicit number formatting',function()
    local h,s,f,p=Boot()
    local concat=table.concat
    table.concat=function(values,separator,first,last)
        local copy=Copy(values)
        for i=first or 1,last or #copy do
            if type(copy[i])=='number' then
                copy[i]=string.format(copy[i]==math.floor(copy[i]) and '%.0f' or '%.6g',copy[i])
            end
        end
        return concat(copy,separator,first,last)
    end
    local ok,err=pcall(function()
        local at=4863850.125
        h:Damage('spell_damage',456,at)
        h.snapshot.buff.rows[1].data.timeLeft=1389160.125
        assert(f.Authority:SampleDebuffs(at,true))
        local record=f.Authority:FinalizeDeath(at+170,2)
        assert(f.Authority.volatileRecord==nil,'scientific/decimal drift still rejects this death')
        local _,_,cold=Boot(h.disk);local loaded=assert(cold:LoadRecord(1))
        assert(loaded.events[1].time==at and loaded.lethal.time==at,'event timestamp lost precision')
        assert(loaded.buffs[1].timeLeft==1389160.125,'status duration lost precision')
        assert(loaded.totalDamage==321 and loaded.events[1].amount==321)
        assert(loaded.events[1].abilityId==record.events[1].abilityId)
    end)
    table.concat=concat
    assert(ok,err)
end)
Test('latest unsaved death uses serial across sessions and honors explicit history selection',function()
    local h,s,f=Boot();h:Damage('spell_damage',456,9000000);f.Authority:FinalizeDeath(9000100,2)
    local originalLoad=f.LoadRecord;local reads=0
    f.LoadRecord=function(...)reads=reads+1;return originalLoad(...)end
    f.Authority.volatileRecord={schemaVersion=2,serial=2,time=1000,totalDamage=99,
        events={{time=1000,source='Current enemy',ability='Current hit',amount=99}}}
    local rows,record=f.Authority:GetTimelineRows()
    assert(record.serial==2 and rows[1].amount==99 and reads==0,'old session time selected the wrong death')
    assert(f.Authority:GetRecord(1).serial==1,'explicit saved history selection was ignored')
    f.Authority.volatileRecord.serial=1
    assert(f.Authority:GetRecord(1).totalDamage==321,'stale volatile serial replaced committed history')
end)
Test('sealed legacy codec2 scientific rows load only with their complete original fingerprint',function()
    local h,s,f,p=Boot();local id=assert(f:EnsureRecordStore(1));local st=p:GetStore(id)
    local encode=st.encode
    st.encode=function(value)
        local raw=encode(value);raw.codec=2
        raw.events=raw.events:gsub('^[^,]+','4.86385e+006')
        raw.lethal=raw.lethal:gsub('^[^,]+','4.86385e+006')
        return raw
    end
    assert(f:CommitDeathRecord({schemaVersion=2,time=4863850,
        events={{time=4863850,source='Legacy enemy',ability='Legacy hit',amount=50815}}}))
    local disk=Copy(h.disk)
    local _,_,cold,p2=Boot(disk);local record=assert(cold:LoadRecord(1))
    assert(record.events[1].time==4863850 and record.totalDamage==50815)
    assert(p2:GetStore(id).writeFenced~=true,'verified codec2 was fenced')
    local raw=assert(p:DecodePhysicalEnvelope(disk[st.resolvedKey]))
    raw.events=raw.events:gsub(',50815,',',50816,')
    disk[st.resolvedKey]=assert(p:EncodePhysicalEnvelope(raw))
    local _,_,damaged,p3=Boot(disk)
    assert(damaged:LoadRecord(1)==nil and p3:GetStore(id).writeFenced,'tampered legacy damage bypassed proof')
end)
Test('death window and relative times stay anchored to the death notice',function()
    local h,s,f=Boot();f.State.settings.windowMs=3000
    h:Damage('spell_damage',456,6500)
    h:Damage('spell_damage',789,9500)
    local record=f.Authority:FinalizeDeath(10000,3)
    assert(record.time==10000,'timeline moved death time back to the previous hit')
    assert(#record.events==1 and record.events[1].abilityId==789 and record.totalDamage==321,
        'damage before the configured death window inflated the total')
    local rows=f.Authority:GetTimelineRows()
    assert(rows[1].secondsBefore==0.5 and rows[1].timeText=='-0.5s','last hit was falsely shown at death time')
end)
Test('damage delivered just after the death notice participates in bounded finalization',function()
    local h,s,f=Boot();local delay
    local schedule=s.Scheduler.AddOneShot
    s.Scheduler.AddOneShot=function(self,id,ms,fn,...)
        if id=='death_review_finalize' then delay=ms end
        return schedule(self,id,ms,fn,...)
    end
    h:Damage('spell_damage',456,4900)
    f.Authority:OnCombatFact({kind='death_notice',subjectName='Me',receivedAt=5000,sequence=2})
    f.Authority:OnCombatFact({kind='spell_damage',category='damage',targetName='Me',sourceName='Late enemy',
        abilityName='Final hit',amount=999,rawAbilityId=789,receivedAt=5100,sequence=3})
    h.at=5250;assert(h.tasks.death_review_finalize())
    local record=assert(f.Authority:GetRecord())
    assert(#record.events==2 and record.totalDamage==1320,'late final hit was excluded by dispatch sequence')
    assert(record.lethal.ability=='Final hit' and record.lethal.amount==999,'previous hit was selected as the final hit')
    assert(delay>=100 and delay<=250,'finalization does not wait through its accepted late-damage interval')
end)
Test('delayed scheduler execution cannot absorb damage beyond the bounded death interval',function()
    local h,s,f=Boot();h:Damage('spell_damage',456,4900)
    f.Authority:OnCombatFact({kind='death_notice',subjectName='Me',receivedAt=5000,sequence=2})
    f.Authority:OnCombatFact({kind='spell_damage',category='damage',targetName='Me',sourceName='Too late',
        abilityName='Unrelated hit',amount=999,rawAbilityId=789,receivedAt=5400,sequence=3})
    h.at=5500;assert(h.tasks.death_review_finalize())
    local record=assert(f.Authority:GetRecord())
    assert(#record.events==1 and record.totalDamage==321 and record.lethal.source=='Enemy','damage outside the death interval was included')
end)
Test('native numeric tail cannot remove the final melee skill from the death window',function()
    local h,s,f=Boot();f.State.settings.showDebuffs=false
    s.PhysicalId=function(id)return id end
    s.NativeObjectFactory={CreateWindow=function()
        local host={handlers={}}
        function host:SetHandler(key,fn)self.handlers[key]=fn;return true end
        function host:RegisterEvent()return true end
        function host:Show()end
        return host
    end}
    dofile('core/rs_events.lua');assert(s.Events:Start())
    dofile('services/rs_combat_event_bus_v3.lua')
    local bus=s.Services.CombatEventBusV3
    assert(bus:Subscribe(f,function(_,fact)f.Authority:OnCombatFact(fact)end,{scope='self'}))
    local host=bus.privateHost
    h.at=4999800
    host.handlers.OnEvent(host,'COMBAT_MSG','self-id','MELEE_DAMAGE','Enemy','Me',1000,'Charge',0,0,true)
    h.at=5000000
    host.handlers.OnEvent(host,'COMBAT_MSG','self-id','MELEE_DAMAGE','Enemy','Me',9000,'Triple Slash',0,0,true,
        nil,nil,nil,nil,nil,0)
    h.at=5000050;host.handlers.OnEvent(host,'UNIT_DEAD_NOTICE','Me')
    h.at=5000300;assert(h.tasks.death_review_finalize())
    local r=assert(f.Authority:GetRecord())
    assert(#r.events==2 and r.totalDamage==10000,'final melee skill disappeared from the death window')
    assert(r.lethal.ability=='Triple Slash' and r.lethal.amount==9000,'earlier Charge was reported as the final hit')
end)
Test('death diagnostic provider exports cached combat evidence without reads or mutation',function()
    local h,s,f=Boot();h:Damage('melee_damage',1000,5000000);f.Authority:FinalizeDeath(5000050,2)
    local provider
    s.ModuleDiagnosticsHub={RegisterProvider=function(_,module,id,fn,priority,options)
        assert(module=='combat_death_review' and options.detailOnly==true);provider=fn;return true
    end}
    s.FeatureRuntime={RegisterImplementation=function()return true end}
    s.Services.CombatEventBusV3={GetDiagnosticDetail=function()return {health={privateRows=2},unknownEvents={}}end}
    dofile('features/combat/death_review/rs_death_review_feature.lua')
    assert(type(provider)=='function','death review export has no full combat evidence provider')
    ADDON.LoadData=function()error('diagnostic read disk')end
    ADDON.SaveData=function()error('diagnostic wrote disk')end
    f.LoadRecord=function()error('diagnostic loaded an unobserved shard')end
    local detail=provider()
    assert(detail.latestCachedRecord.serial==1 and detail.latestCachedRecord.events[1].amount==321)
    assert(detail.combatBus.health.privateRows==2 and detail.authority.incomingAccepted==1)
    detail.latestCachedRecord.events[1].amount=0
    assert(provider().latestCachedRecord.events[1].amount==321,'diagnostic exposed live record ownership')
    f.Records={}
    detail=provider()
    assert(not detail.latestRecordAvailable and detail.latestSummary.serial==1,'uncached shard was presented as captured')
    f.Authority.volatileRecord={serial=2,events={{amount=99}}}
    detail=provider()
    assert(detail.latestCachedRecord.serial==2,'latest unsaved death was missing from the export')
end)
Test('published death projection is detached and never resolves the default history record',function()
    local h,s,f=Boot();s.FeatureRuntime={RegisterImplementation=function()return true end,GetSnapshot=function()return {enabled=true}end}
    dofile('features/combat/death_review/rs_death_review_feature.lua')
    local death={serial=42,time=5000,events={{time=4900,source='Current enemy',ability='Triple Slash',amount=9000}}}
    f.Authority.GetRecord=function()error('published death fell back to history')end
    local projection=f:GetProjection({deathRecord=death,timelineLimit=96})
    assert(projection.record.serial==42 and projection.timelineRows[1].ability=='Triple Slash')
    assert(projection.timelineRows[1].timeText=='-0.1s')
    projection.record.events[1].amount=0
    assert(death.events[1].amount==9000,'projection mutated the published death')
end)
print('DEATH_REVIEW_STATUS: '..passed..' pass / '..failed..' fail (Native modeled)');assert(failed==0)
