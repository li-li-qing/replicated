-- Replicated Suite · PVP信息面板测试
-- 作者：Replicated
-- QQ群：1104129461
-- 回归必须经过实际任务与事件队列；连续事件不是测试中直接调用 EquipmentTick。
-- 显示位置用父链计算；Native纹理拒写是明确模型，不代替 RU 的渲染/网络时延测量。
local passed,failed=0,0
local function Test(name,fn)local ok,e=pcall(fn);if ok then passed=passed+1;print('PASS pvp-hud '..name)else failed=failed+1;print('FAIL pvp-hud '..name..': '..tostring(e))end end
-- 本套件实际验证事件/Scheduler/Renderer，显式选择完整宿主，领域测试默认不变。
local Host=dofile('tools/rs_pvp_hud_test_host.lua')
local function Boot(options) options=options or {};options.runtimeHud=true;return Host(options) end
local function BootAuraNative()
    local h,S,F=Boot({noRenderer=true})
    assert(F:_ReleaseAura())
    dofile('services/rs_aura_observation_v3.lua')
    assert(F:_AcquireAura())
    h.auraNative={player=0,target=0}
    h.auraBaseId={player=1000,target=2000}
    local call,allowed=S.Api.Call,S.Api.IsCapabilityAllowed
    local methods={UnitBuffCount=true,UnitBuff=true,UnitDeBuffCount=true,UnitDeBuff=true,
        UnitHiddenBuffCount=true,UnitHiddenBuff=true}
    function S.Api:IsCapabilityAllowed(key)
        if methods[key:match('^X2Unit:(.+)$')] then return true end
        return allowed(self,key)
    end
    function S.Api:Call(host,method,unit,index,...)
        if methods[method] and h.auraNative[unit]~=nil then
            h.auraNative[unit]=h.auraNative[unit]+1
            if method:find('Count',1,true) then return true,method=='UnitBuffCount' and 12 or 0 end
            return true,{buff_id=h.auraBaseId[unit]+index,name='Buff '..index,iconPath='buff.dds'}
        end
        return call(self,host,method,unit,index,...)
    end
    return h,S,F
end
Test('pure target switches read only fresh target Aura and keep periodic player coverage',function()
    local h,_,F=BootAuraNative()
    local at=h.ms
    for i=1,10 do
        h.auraBaseId.target=2100+i*20
        h:Event('TARGET_CHANGED')
        assert(#F:GetProjection('target')==0,'previous target Aura was not invalidated immediately')
        h:Step(2)
        local target=F:GetProjection('target')
        assert(#target==12 and target[1].id==h.auraBaseId.target+1,'new target Aura missed the fast deadline')
    end
    print('PVP_TARGET_AURA switches=10 ms='..(h.ms-at)..' player='..h.auraNative.player..' target='..h.auraNative.target)
    assert(h.auraNative.player==0 and h.auraNative.target==150,'pure target batch reread player Aura')
    h:Step(120)
    local player=F:GetProjection('player')
    assert(h.auraNative.player==15 and #player==12 and player[1].id==1001,'periodic player Aura did not refresh')
end)
Test('buff debuff and equipment edges preserve full Aura when merged with a target switch',function()
    local h,_,F=BootAuraNative()
    for i,event in ipairs({'BUFF_UPDATE','DEBUFF_UPDATE','UNIT_EQUIPMENT_CHANGED'}) do
        h.auraNative.player,h.auraNative.target=0,0
        h.auraBaseId.player=1200+i*20
        if i%2==0 then h:Event(event);h:Event('TARGET_CHANGED')
        else h:Event('TARGET_CHANGED');h:Event(event) end
        h:Step(2)
        local player=F:GetProjection('player')
        assert(h.auraNative.player==15 and h.auraNative.target==15 and player[1].id==h.auraBaseId.player+1,
            'coalesced '..event..' lost its full Aura refresh or target deadline')
    end
end)
Test('retained target switch captures both sides immediately and only rechecks the target',function()
    local h,_,F=BootAuraNative()
    F.managementFreeze={active=true}
    h:Event('TARGET_CHANGED')
    assert(h.auraNative.player==15 and h.auraNative.target==15,'retention deferred event-edge Aura')
    h.auraBaseId.target=3000
    h:Step(2)
    assert(h.auraNative.player==15 and h.auraNative.target==30,'target follow-up rescanned the unchanged player or skipped the target')
    assert(F:GetProjection('target')[1].id==3001,'target data that arrived after the edge was lost')
end)
Test('target switch retains an independent pending aura refresh during retention',function()
    local h,_,F=BootAuraNative()
    h:Event('BUFF_UPDATE')
    F.managementFreeze={active=true}
    h:Event('TARGET_CHANGED')
    h.auraBaseId.player=3000
    h:Step(2)
    assert(h.auraNative.player==30 and h.auraNative.target==30 and F:GetProjection('player')[1].id==3001)
end)
Test('continuous aura events cannot erase or postpone weapon invalidation',function()
    local h,S,F=Boot({noRenderer=true});h.weapon='new-weapon.dds'
    h:Event('UNIT_EQUIPMENT_CHANGED')
    for i=1,8 do h:Event('BUFF_UPDATE');h:Step(10)end
    assert(F.laneData.player.mainHand.icon==h.weapon,'weapon still stale after uninterrupted event stream')
end)
Test('equipment and target events both survive the same coalescing window',function()
    local h,S,F=Boot({noRenderer=true});h.facts.target[8227]=h:Fact(8227);h.weapon='twohand.dds'
    X2Unit.UnitGearScore=function(_,scope)if scope=='target' then return '19,200' end end
    h:Event('TARGET_CHANGED');h:Event('UNIT_EQUIPMENT_CHANGED');h:Event('BUFF_UPDATE')
    for i=1,6 do h:Step(10)end
    assert(F.laneData.player.mainHand.icon=='twohand.dds','equipment work overwritten')
    assert(F.laneData.target.targetLoadout.weapon.buffId==8227,'target read overwritten')
    assert(F.laneData.target.gearScore==19200,'target gear score overwritten')
    assert(h.lastAuraForce==true,'event edge reused old snapshot')
end)
Test('target-only event refreshes only target gear score',function()
    local h,_,F=Boot({noRenderer=true})
    local playerScoreReads=0
    X2Unit.UnitGearScore=function(_,scope)
        if scope=='target' then return '19,200' end
        playerScoreReads=playerScoreReads+1
        return 18200
    end
    -- 周期装分已经到期，但 200ms 装备任务尚未触发。
    local previousScoreAt=h.ms-1000
    F.lastGearScoreAt=previousScoreAt
    local reads=h.itemReads
    h:Event('TARGET_CHANGED');h:Step(2)
    local target=F:GetPlatesProjection('target')
    assert(target.gearScore and target.gearScore.value=='19200','new target score missing')
    assert(h.itemReads==reads,'target-only event reread equipped slots')
    assert(playerScoreReads==0 and F.lastGearScoreAt==previousScoreAt,'target-only event advanced periodic scores')
    for i=1,14 do h:Step(16) end
    assert(playerScoreReads==1 and F.laneData.player.gearScore==18200,'periodic player score did not recover')
end)
Test('target batch stops when aura publication releases its last consumer',function()
    local h,S,F=Boot({noRenderer=true})
    local targetScoreReads=0
    X2Unit.UnitGearScore=function(_,scope)
        if scope=='target' then targetScoreReads=targetScoreReads+1;return 19200 end
    end
    S.Events:SubscribeInternal('v3.buff_display.updated',{},function(_,reason)
        if reason=='event_batch' then assert(F:ReleaseConsumer('test:observer')) end
    end)
    h:Event('TARGET_CHANGED');h:Step(2)
    assert(F.consumerCount==0,'fixture did not release the last consumer')
    assert(targetScoreReads==0 and next(F.laneData.target)==nil,'stopped batch continued reading target gear score')
end)
Test('gear score read cannot publish an invalidated target in either event batch',function()
    for _,withEquipment in ipairs({false,true}) do
        local h,S,F=Boot({noRenderer=true})
        local newTarget,published=false,0
        X2Unit.UnitGearScore=function(_,scope)
            if scope~='target' then return end
            if newTarget then return 18200 end
            newTarget=true
            h:Event('TARGET_CHANGED')
            return 19200
        end
        S.Events:SubscribeInternal('v3.buff_display.plates.updated',{},function(_,reason)
            if reason=='equipment' then published=published+1 end
        end)
        h:Event('TARGET_CHANGED')
        if withEquipment then h:Event('UNIT_EQUIPMENT_CHANGED') end
        h:Step(2)
        assert(newTarget,'fixture did not change target during the native read')
        assert(F.laneData.target.gearScore==nil and published==0,'invalidated score published')
        h:Step(2)
        assert(F.laneData.target.gearScore==18200 and published==1,'replacement target batch did not publish')
    end
end)
Test('target batch cannot resume distance work after a plates listener restarts demand',function()
    local h,S,F=Boot({noRenderer=true})
    local distanceReads,restarted=0,false
    X2Unit.UnitGearScore=function(_,scope)if scope=='target' then return 19200 end end
    X2Unit.UnitDistance=function()distanceReads=distanceReads+1;return 20 end
    S.Events:SubscribeInternal('v3.buff_display.plates.updated',{},function(_,reason)
        if reason~='equipment' or restarted then return end
        assert(F:ReleaseConsumer('test:observer'))
        assert(F:AcquireConsumer('test:observer'))
        restarted=true
        distanceReads=0
    end)
    h:Event('TARGET_CHANGED');h:Step(2)
    assert(restarted and F.consumerCount==1,'fixture did not restart demand')
    assert(distanceReads==0 and F.laneData.target.distance==nil,'old batch resumed after demand restarted')
end)
Test('target invalidation removes all previous identity facts before the next sample',function()
    local h,S,F=Boot({noRenderer=true})
    F.laneData.target.buffRows={{id=716}};F.laneData.target.cast={spellName='old'};F.laneData.target.gearScore=20000
    h:Event('TARGET_CHANGED')
    assert(F.laneData.target.cast==nil and F.laneData.target.gearScore==nil,'old target metadata retained')
    assert(not F.laneData.target.buffRows or #F.laneData.target.buffRows==0,'old target buffs retained')
end)
Test('equipment backstop stays under 200ms and P1, score lane remains bounded',function()
    local h,S,F=Boot({noRenderer=true});local t=S.Scheduler.tasks[F.lanes.equipment.task]
    assert(t.intervalMs<=200 and t.priority==1,'equipment drift backstop can be deprioritized')
end)
Test('motion samples use frame cadence and never rebuild content for position only',function()
    local h,S,F,P=Boot();local t=S.Scheduler.tasks[F.lanes.position.task]
    assert(t.lane=='highfrequency' and t.intervalMs==1 and t.priority==1,'motion waits 50ms/background budget')
    local p=P.metrics.projections;local scans=h.scans;local textures=h.textures
    for i=1,5 do h.points.player[1]=350+i;F:PositionTick()end
    assert(P.metrics.projections==p and h.scans==scans and h.textures==textures,'movement rebuilt data/texture projection')
end)
Test('moving plate writes one parent anchor per visible scope not every icon',function()
    local h,S,F,P=Boot();local before=h.anchors
    h.points.player[1]=370;h.points.target[1]=870;F:PositionTick()
    assert(h.anchors-before<=2,'each child is reanchored on every move')
    assert(P.pools.player.root and P.pools.target.root,'rigid plate root missing')
end)
Test('root movement cannot retint or reload unchanged weapon textures',function()
    local h,S,F,P=Boot();local p=P.pools.player;local chosen
    for _,m in ipairs(p.icons)do if m.root.shown then chosen=m;break end end
    assert(chosen);local x=h:World(chosen.root);local writes=h.textures
    h.points.player[1]=h.points.player[1]+30;F:PositionTick()
    assert(h:World(chosen.root)==x+30,'group did not follow unit exactly')
    assert(h.textures==writes,'motion reloaded textures')
end)
Test('texture rejection cannot cache the new item path as success',function()
    local h,S,F,P=Boot();h.rejectTexture='rejected.dds';h.weapon=h.rejectTexture;F:EquipmentTick();P:VisualTick()
    local seen=false
    for _,m in ipairs(P.pools.player.icons)do
        assert(not(m.root.shown and m.icon.texture=='old-weapon.dds'),'old weapon remains plausible after failed update')
        if m.iconPath=='rejected.dds' then seen=true end
    end
    assert(not seen,'failed texture was cached')
    h.rejectTexture=nil;P:VisualTick();local ok=false
    for _,m in ipairs(P.pools.player.icons)do if m.root.shown and m.icon.texture=='rejected.dds'then ok=true end end
    assert(ok,'texture update never retried')
end)
Test('class icon geometry consumes existing scope x y size alpha independently of text',function()
    local h,S,F,P=Boot();F.laneData.player.class={name='Role',icon='role.dds'}
    P:VisualTick();local info=P.pools.player.info;local textX,textY=h:World(info.root);local x,y=h:World(info.iconRoot)
    -- 验证绝对赋值带来的相对位移，不把旧默认0当作初始坐标；
    -- 保留真实Renderer/位置/纹理链，尺寸和文字不移动断言不变。
    local c=F.State.settings.components.class;local oldX,oldY=c.x,c.y
    c.x=17;c.y=-9;c.size=24;c.alpha=.6;F:InvalidateSettingsCache();P:VisualTick()
    local nx,ny=h:World(info.iconRoot)
    assert(nx==x+17-oldX and ny==y-9-oldY,'icon ignores calibration offsets')
    assert(info.iconRoot.width==24 and info.iconRoot.alpha==.6,'icon ignores size/opacity')
    assert(h:World(info.root)==textX,'icon calibration moves text')
end)
Test('stop clears pending invalidations and cannot resurrect a swapped icon',function()
    local h,S,F,P=Boot();h:Event('UNIT_EQUIPMENT_CHANGED');assert(F:Disable('test'))
    assert(not S.Scheduler.tasks[F.eventTaskName],'event batch leaked')
    h:Step(100);assert(F.consumerCount==0,'consumer resurrected')
end)
Test('unavailable aura snapshot clears live weapon proof but never substitutes self equipment',function()
    local h,S,F,P=Boot();h.facts.target[8227]=h:Fact(8227);F:Refresh('test',true);P:VisualTick()
    assert(F:GetPlatesProjection('target').mainHand)
    F.State.settings.headShowAll=true;F:InvalidateSettingsCache()
    F.laneData.target.buffRows={{id=716,category='buff',iconPath='buff716.dds',detectionSource='normal'}}
    assert(#F:GetPlatesProjection('target').buffs==1)
    S.Services.AuraObservationV3.GetSnapshot=function()return nil,'native_unavailable' end
    F:Refresh('failure',true);P:VisualTick()
    assert(F:GetPlatesProjection('target').mainHand==nil,'old target weapon proof survived an unreadable snapshot')
    assert(#F:GetPlatesProjection('target').buffs==0)
end)
Test('clear followed by failed add cannot suppress a later return to previous weapon',function()
    local h,S,F,P=Boot();local old=S.UI.SetIconTexture
    S.UI.SetIconTexture=function(self,n,path)if path=='bad.dds'then n.texture=nil;return false end;return old(self,n,path)end
    h.weapon='bad.dds';F:EquipmentTick();P:VisualTick();h.weapon='old-weapon.dds';F:EquipmentTick();P:VisualTick()
    local good=false;for _,m in ipairs(P.pools.player.icons)do if m.root.shown and m.icon.texture=='old-weapon.dds'then good=true end end
    assert(good,'local renderer cache claimed cleared texture still existed')
end)
Test('failed child geometry cannot publish a partially positioned plate',function()
    local h,S,F,P=Boot();local p=P.pools.player
    h.rejectAnchor=p.info.iconRoot;F.laneData.player.class={name='Role',icon='role.dds'};P:VisualTick()
    assert(not p.root.shown,'partially committed geometry left visible')
    h.rejectAnchor=nil;P:VisualTick();assert(p.root.shown,'failed layout never recovered')
end)
Test('position-only frames have two native projections and no data queries',function()
    local h,S,F,P=Boot();local before=h.projectionReads;local scans=h.scans;local items=h.itemReads;local builds=P.motionMetrics.contentBuilds
    for i=1,100 do h.points.player[1]=350+i;h.points.target[1]=850-i;F:PositionTick()end
    assert(h.projectionReads-before==200 and h.scans==scans and h.itemReads==items)
    assert(P.motionMetrics.contentBuilds==builds)
end)
Test('motion keeps frame anchors and verifies unchanged root visibility at bounded intervals',function()
    local h,S,F,P=Boot()
    F.laneData.target.class={name='Role',icon='role.dds'};P:VisualTick();F:PositionTick()
    local player,target=P.pools.player.root,P.pools.target.root
    local ensure,calls=S.UI.EnsureVisible,0
    S.UI.EnsureVisible=function(self,widget,visible,...)
        if widget==player or widget==target then calls=calls+1 end
        return ensure(self,widget,visible,...)
    end
    local x=P.pools.target.screenX
    local reads=h.projectionReads
    for i=1,120 do
        local p=h.points.target
        p[1]=p[1]+1;h.ms=h.ms+16;F:PositionTick()
    end
    assert(h.projectionReads-reads==240 and P.pools.target.screenX==x+120,'motion lost same-frame position')
    print('BUFF_MOTION_VISIBILITY frames=120 rootChecks='..calls..' nativeProjections='..(h.projectionReads-reads))
    assert(calls<=18,'unchanged root requested visibility every frame: '..calls)
    h.points.target=nil;F:PositionTick()
    assert(not target.shown and player.shown,'invalid anchor did not hide in the current frame')
    local recover={900,350,1};h.points.target=recover
    local reject=true
    S.UI.EnsureVisible=function(self,widget,visible,...)
        if widget==target and visible and reject then reject=false;return false,false,'rejected' end
        return ensure(self,widget,visible,...)
    end
    F:PositionTick();assert(not target.shown,'fixture did not reject show')
    F:PositionTick();assert(target.shown,'failed show waited for periodic verification')
    target:Show(false)
    h.ms=h.ms+250;F:PositionTick()
    assert(target.shown,'native drift was not repaired')
end)
Test('raw viewport clamp is applied once to the group not separately to children',function()
    local h,S,F,P=Boot();F.laneData.target.class={name='Role',icon='role.dds'};P:VisualTick();h.scale=2;h.width=2560;h.height=1440;h.ms=h.ms+251
    h.points.target[1]=2200;F:PositionTick();local p=P.pools.target
    assert(p.screenX>1280,'raw coordinate clamped to scaled UI width')
    h.points.target[1]=2558;F:PositionTick();assert(p.screenX+p.width<=2560)
    for i=1,p.placementCount do local r=p.placements[i];assert(r.widget.x>=0 and r.widget.y>=0)
        assert(r.widget.x+r.w<=p.width and r.widget.y+r.h<=p.height,'parent clips active child')end
end)
Test('projection loss hides one group without touching cached content or querying equipment',function()
    local h,S,F,P=Boot();F.laneData.target.class={name='Role',icon='role.dds'};P:VisualTick();local n=P.motionMetrics.contentBuilds;local reads=h.itemReads
    h.points.target=nil;F:PositionTick();assert(not P.pools.target.root.shown and P.pools.player.root.shown)
    h.points.target={900,350,1};F:PositionTick();assert(P.pools.target.root.shown)
    assert(P.motionMetrics.contentBuilds==n and h.itemReads==reads)
end)
Test('negative depth never falls back to a different screen origin',function()
    local h,S,F,P=Boot();h.points.target[3]=-1;local flexible=0
    S.Services.ScreenProjectionV3.ProjectUnitFlexible=function()flexible=flexible+1;return 1,1,1 end
    F:PositionTick();assert(not P.pools.target.root.shown and flexible==0)
end)
Test('P1 event queue progresses with real scheduler under saturated budget',function()
    local h,S,F,P=Boot();local runs=0
    for i=1,24 do S.Scheduler:AddTask('zz_background_'..i,50,function()runs=runs+1 end,true,'load','P3',8)end
    h.weapon='pressure-weapon.dds';h:Event('UNIT_EQUIPMENT_CHANGED')
    for i=1,30 do h:Event('BUFF_UPDATE');h:Step(8)end
    assert(F:GetPlatesProjection('player').mainHand.icon=='pressure-weapon.dds')
    assert(F:GetHealth().pvp.maxQueueAgeMs<=58,'merged event deadline slipped')
    assert(S.FrameBudget.totals.deferred>0,'fixture never exercised budget denial')
end)
Test('missing equipment event is repaired by the 200ms backstop',function()
    local h,S,F,P=Boot();h.weapon='backstop.dds'
    for i=1,14 do h:Step(16)end
    assert(F:GetPlatesProjection('player').mainHand.icon=='backstop.dds')
end)
Test('target change after equipment queues an earlier deadline and preserves equipment edge',function()
    local h,S,F,P=Boot();h.weapon='urgent.dds';h:Event('UNIT_EQUIPMENT_CHANGED')
    local first=F.pendingDue;h:Step(10);h:Event('TARGET_CHANGED');assert(F.pendingDue<first)
    h:Step(2);assert(F:GetPlatesProjection('player').mainHand.icon=='urgent.dds')
end)
Test('event storm has one pending job and a bounded merged bitset',function()
    local h,S,F,P=Boot();h:Event('UNIT_EQUIPMENT_CHANGED');local due=F.pendingDue
    for i=1,2000 do h:Event('BUFF_UPDATE')end
    local count=0;for k in pairs(F.pendingEdges)do count=count+1 end
    assert(count<=3 and F.pendingDue==due and S.Scheduler.tasks[F.eventTaskName])
    h:Step(51);assert(next(F.pendingEdges)==nil and F.pendingDue==nil)
end)
Test('stale event callback from old epoch cannot write after stop and restart',function()
    local h,S,F,P=Boot();h:Event('UNIT_EQUIPMENT_CHANGED');local cb=S.Scheduler.tasks[F.eventTaskName].callback
    F:_StopEvents();local reads=h.itemReads;F:_StartEvents();cb()
    assert(h.itemReads==reads,'old epoch callback changed new state')
end)
Test('target shield disappears and dual wield arrives without whitelist',function()
    local h,S,F,P=Boot();h.facts.target[8226]=h:Fact(8226);h:Event('BUFF_UPDATE');h:Step(51);h:Step(16)
    assert(F:GetPlatesProjection('target').mainHand.buffId==8226)
    h.facts.target={ [4899]=h:Fact(4899) };h:Event('BUFF_UPDATE');h:Step(51);h:Step(16)
    assert(F:GetPlatesProjection('target').mainHand.buffId==4899)
    h.facts.target={};h:Event('BUFF_UPDATE');h:Step(51);h:Step(16)
    assert(F:GetPlatesProjection('target').mainHand==nil)
end)
Test('unsupported same-type weapon changes are not falsely reported as specific enemy equipment',function()
    local h,S,F,P=Boot();h.facts.target[8227]=h:Fact(8227);F:Refresh('types',true)
    local before=F:GetPlatesProjection('target').mainHand;h.weapon='another-self-weapon.dds';h:Event('UNIT_EQUIPMENT_CHANGED');h:Step(51)
    local after=F:GetPlatesProjection('target').mainHand
    assert(before.buffId==after.buffId and after.source=='observed_buff' and after.icon~=h.weapon)
end)

Test('class name and gear score have independent text geometry while zero offsets preserve row flow',function()
    local h,S,F,P=Boot();F.laneData.player.class={name='Bard',icon='role.dds'};F.laneData.player.gearScore=12345;F.laneData.player.distance=28
    F:InvalidateSettingsCache();P:VisualTick()
    assert(type(P.ComputeInfoItemsLayout)=='function','split info layout API missing')
    local profile=F:GetScopeLayoutSettings('player');profile.info.x=0;profile.info.y=0;profile.components.gearScore.x=0;profile.components.gearScore.y=0;profile.components.distance.x=0;profile.components.distance.y=0
    local base=P.ComputePlateLayout(350,350,profile,0,0,{})
    local plates=F:GetPlatesProjection('player')
    local g0=P.ComputeInfoItemsLayout(plates,profile.info,profile.components,base.bar.centerX,base.info.top,base.info.font,base.scale)
    assert(g0.classText and g0.gearScore and g0.distance,'split items missing')
    assert(g0.classText.x+g0.classText.width<=g0.gearScore.x,'class/gear flow overlaps at zero offset')
    local oldGearX,oldDistanceX=g0.gearScore.x,g0.distance.x
    profile.info.x=31
    local g1=P.ComputeInfoItemsLayout(plates,profile.info,profile.components,base.bar.centerX,base.info.top,base.info.font,base.scale)
    assert(g1.classText.x==g0.classText.x+31,'class name ignores info.x')
    assert(g1.gearScore.x==oldGearX and g1.distance.x==oldDistanceX,'class name movement dragged other info items')
    profile.info.x=0;profile.components.gearScore.x=19
    local g2=P.ComputeInfoItemsLayout(plates,profile.info,profile.components,base.bar.centerX,base.info.top,base.info.font,base.scale)
    assert(g2.gearScore.x==oldGearX+19,'gear score ignores its own x')
    assert(g2.classText.x==g0.classText.x and g2.distance.x==oldDistanceX,'gear score movement dragged sibling info items')
end)
Test('target distance x stays stable when player metadata disappears on NPC targets',function()
    local h,S,F,P=Boot()
    local profile=F:GetScopeLayoutSettings('target')
    profile.info.x=0;profile.info.y=0
    profile.components.gearScore.x=0;profile.components.gearScore.y=0
    profile.components.distance.x=0;profile.components.distance.y=0
    profile.components.class.x=0;profile.components.class.y=0
    local base=P.ComputePlateLayout(850,350,profile,0,0,{})
    local playerPlates={class={value='Bard',icon='role.dds'},gearScore={value='12345'},distance={value='28.0m'}}
    local npcPlates={distance={value='28.0m'}}
    local player=P.ComputeInfoItemsLayout(playerPlates,profile.info,profile.components,base.bar.centerX,base.info.top,base.info.font,base.scale,'target')
    local npc=P.ComputeInfoItemsLayout(npcPlates,profile.info,profile.components,base.bar.centerX,base.info.top,base.info.font,base.scale,'target')
    assert(player.distance and npc.distance,'distance item missing')
    assert(player.distance.x==npc.distance.x,'distance x reflowed when target class/gear disappeared')
    assert(player.distance.y==npc.distance.y,'distance y changed with target kind')
end)
Test('class icon geometry remains independent from split class-name text',function()
    local h,S,F,P=Boot();F.laneData.player.class={name='Bard',icon='role.dds'};F.laneData.player.gearScore=12345
    F:InvalidateSettingsCache();P:VisualTick()
    local info=P.pools.player.info
    assert(info.classTextRoot and info.gearRoot,'split renderer widgets missing')
    local tx,ty=h:World(info.classTextRoot);local ix,iy=h:World(info.iconRoot)
    local c=F.State.settings.components.class;c.x=(c.x or 0)+13;c.y=(c.y or 0)-7
    F:InvalidateSettingsCache();P:VisualTick()
    local ntx,nty=h:World(info.classTextRoot);local nix,niy=h:World(info.iconRoot)
    assert(ntx==tx and nty==ty,'class icon offsets still move class name')
    assert(nix==ix+13 and niy==iy-7,'class icon did not consume its own offsets')
end)
Test('class name visibility and class icon visibility are independent',function()
    local h,S,F,P=Boot();F.laneData.player.class={name='Bard',icon='role.dds'};F.laneData.player.gearScore=12345
    F:InvalidateSettingsCache();P:VisualTick()
    local profile=F:GetScopeLayoutSettings('player')
    local base=P.ComputePlateLayout(350,350,profile,0,0,{})
    local plates=F:GetPlatesProjection('player')
    profile.info.showClass=true;profile.components.class.enabled=false
    local noIcon=P.ComputeInfoItemsLayout(plates,profile.info,profile.components,base.bar.centerX,base.info.top,base.info.font,base.scale)
    assert(noIcon.classText and noIcon.classText.text=='Bard','disabling class icon also hid profession name')
    assert(noIcon.icon==nil,'disabled class icon still rendered')
    profile.components.class.enabled=true;profile.info.showClass=false
    local iconOnly=P.ComputeInfoItemsLayout(plates,profile.info,profile.components,base.bar.centerX,base.info.top,base.info.font,base.scale)
    assert(iconOnly.classText==nil,'hidden profession name still rendered')
    assert(iconOnly.icon=='role.dds','hiding profession name also hid independent class icon')
    profile.info.showClass=true;profile.info.x=0;profile.info.y=0
    local anchored=P.ComputeInfoItemsLayout(plates,profile.info,profile.components,base.bar.centerX,base.info.top,base.info.font,base.scale)
    profile.info.x=27;profile.info.y=11
    local movedName=P.ComputeInfoItemsLayout(plates,profile.info,profile.components,base.bar.centerX,base.info.top+11*base.scale,base.info.font,base.scale)
    assert(movedName.classText.x==anchored.classText.x+27 and movedName.classText.y==anchored.classText.y+11*base.scale,'profession text offsets did not move profession text')
    assert(movedName.iconX==anchored.iconX and movedName.iconY==anchored.iconY,'profession text offsets still moved independent class icon')
end)
Test('copied player and target profiles use the same info-slot geometry',function()
    local h,S,F,P=Boot()
    local profile=F:GetScopeLayoutSettings('player')
    profile.info.x=0;profile.info.y=0
    profile.components.class.x=0;profile.components.class.y=0
    profile.components.gearScore.x=0;profile.components.gearScore.y=0
    profile.components.distance.x=0;profile.components.distance.y=0
    local base=P.ComputePlateLayout(350,350,profile,0,0,{})
    local plates={class={value='Bard',icon='role.dds'},gearScore={value='12345'},distance={value='28.0m'}}
    local player=P.ComputeInfoItemsLayout(plates,profile.info,profile.components,base.bar.centerX,base.info.top,base.info.font,base.scale,'player')
    local target=P.ComputeInfoItemsLayout(plates,profile.info,profile.components,base.bar.centerX,base.info.top,base.info.font,base.scale,'target')
    assert(player.classText and target.classText and player.gearScore and target.gearScore and player.distance and target.distance,'copied info items missing')
    assert(player.classText.x==target.classText.x,'copied profession x differs by scope')
    assert(player.gearScore.x==target.gearScore.x,'copied gear score x differs by scope')
    assert(player.distance.x==target.distance.x,'copied distance x differs by scope')
    assert(player.classText.y==target.classText.y and player.gearScore.y==target.gearScore.y and player.distance.y==target.distance.y,'copied info y differs by scope')
end)

Test('info slot is independent from visible buff row count',function()
    local h,S,F,P=Boot()
    local profile=F:GetScopeLayoutSettings('target')
    local none=P.ComputePlateLayout(850,350,profile,0,0,{mainHand=true,offHand=true,ranged=true,wings=true})
    local many=P.ComputePlateLayout(850,350,profile,16,0,{mainHand=true,offHand=true,ranged=true,wings=true})
    assert(none.info.top==many.info.top,'info slot moved when buff rows appeared')
end)
Test('cast slot is independent from visible debuff row count',function()
    local h,S,F,P=Boot()
    local profile=F:GetScopeLayoutSettings('target')
    local none=P.ComputePlateLayout(850,350,profile,0,0,{mainHand=true,offHand=true,ranged=true,wings=true})
    local many=P.ComputePlateLayout(850,350,profile,0,16,{mainHand=true,offHand=true,ranged=true,wings=true})
    assert(type(none.cast)=='table' and type(many.cast)=='table','fixed cast slot geometry missing')
    assert(none.cast.top==many.cast.top,'cast slot moved when debuff rows appeared')
end)
Test('equipment semantic slots do not collapse when a sibling item is absent',function()
    local h,S,F,P=Boot()
    local profile=F:GetScopeLayoutSettings('target')
    local function Find(layout,key)
        for _,group in ipairs({layout.leftGroup,layout.rightGroup}) do
            for _,slot in ipairs((group and group.slots) or {}) do if slot.key==key then return slot end end
        end
    end
    local all=P.ComputePlateLayout(850,350,profile,0,0,{mainHand=true,offHand=true,ranged=true,wings=true})
    local mainOnly=P.ComputePlateLayout(850,350,profile,0,0,{mainHand=true,offHand=false,ranged=false,wings=false})
    local offOnly=P.ComputePlateLayout(850,350,profile,0,0,{mainHand=false,offHand=true,ranged=false,wings=false})
    assert(Find(all,'mainHand').x==Find(mainOnly,'mainHand').x,'mainHand collapsed into missing sibling slot')
    assert(Find(all,'offHand').x==Find(offOnly,'offHand').x,'offHand collapsed into missing sibling slot')
end)
Test('equipment size changes cannot push sibling semantic slots',function()
    local h,S,F,P=Boot()
    local profile=F:GetScopeLayoutSettings('target')
    local function Find(layout,key)
        for _,group in ipairs({layout.leftGroup,layout.rightGroup}) do
            for _,slot in ipairs((group and group.slots) or {}) do if slot.key==key then return slot end end
        end
    end
    local before=P.ComputePlateLayout(850,350,profile,0,0,{mainHand=true,offHand=true,ranged=true,wings=true})
    local mainX,rangedX=Find(before,'mainHand').x,Find(before,'ranged').x
    profile.components.offHand.size=(profile.components.offHand.size or 26)+14
    local after=P.ComputePlateLayout(850,350,profile,0,0,{mainHand=true,offHand=true,ranged=true,wings=true})
    assert(Find(after,'mainHand').x==mainX,'offHand size pushed mainHand slot')
    assert(Find(after,'ranged').x==rangedX,'offHand size pushed ranged slot')
end)
Test('class icon uses a fixed slot independent from profession text width',function()
    local h,S,F,P=Boot()
    local profile=F:GetScopeLayoutSettings('target')
    profile.info.x=0;profile.info.y=0;profile.components.class.x=0;profile.components.class.y=0
    local base=P.ComputePlateLayout(850,350,profile,0,0,{})
    local short=P.ComputeInfoItemsLayout({class={value='A',icon='role.dds'}},profile.info,profile.components,base.bar.centerX,base.info.top,base.info.font,base.scale,'target')
    local long=P.ComputeInfoItemsLayout({class={value='VeryLongProfessionName',icon='role.dds'}},profile.info,profile.components,base.bar.centerX,base.info.top,base.info.font,base.scale,'target')
    assert(short.iconX==long.iconX,'profession text width pushed class icon slot')
end)
Test('class icon visibility is independent from profession name visibility',function()
    local h,S,F,P=Boot()
    F.laneData.player.class={name='Bard',icon='role.dds'}
    F.State.settings.info.showClass=false
    F.State.settings.components.class.enabled=true
    F:InvalidateSettingsCache();P:VisualTick()
    assert(P.pools.player.info.iconRoot.shown==true,'hiding profession text also hid class icon')
end)
print(string.format('PVP_HUD_RESULT passed=%d failed=%d',passed,failed));assert(failed==0,'PVP HUD regression failures')
