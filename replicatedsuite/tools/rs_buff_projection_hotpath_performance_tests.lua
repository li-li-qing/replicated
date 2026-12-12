-- 状态 HUD 热路径回归：真实 Feature、布局与 Renderer，仅替换 Native/磁盘事实。
-- 网格只缓存相对几何；实时 Buff 行、计时、元数据和 Native 提交仍逐次消费。
-- 使用操作/分配计数，不运行长 CPU 基准；本工具不进入 TOC。
local Host=dofile('tools/rs_pvp_hud_test_host.lua')
local passed,failed=0,0
local function Test(name,fn)
    local ok,err=xpcall(fn,debug.traceback)
    if ok then passed=passed+1;print('PASS buff-projection-hotpath '..name)
    else failed=failed+1;print('FAIL buff-projection-hotpath '..name..': '..tostring(err))end
end
local function Boot(mode,count)
    local h,S,F=Host({runtimeHud=true,noRenderer=true})
    dofile('features/combat/buff_display/rs_buff_display_arrangement.lua')
    dofile('services/rs_status_classification_v3.lua')
    F.State.settings.headShowAll=true
    for _,scope in ipairs({'player','target'})do
        local profile=scope=='target'and F.State.settings.targetLayout or F.State.settings
        profile.components.buffs.maxPerRow=8;profile.components.buffs.maxRows=4
        profile.components.debuffs.maxPerRow=8;profile.components.debuffs.maxRows=4
        F.HudArrangementState[scope].buffs=mode or 'horizontal'
        F.HudArrangementState[scope].debuffs=mode or 'horizontal'
        for id=1,count or 32 do h.facts[scope][id]=h:Fact(id)end
    end
    F:InvalidateSettingsCache();assert(F:Refresh('grid_test',true))
    h.gridCalls,h.gridTables=0,0
    local calculate=F.ComputeHudIconGrid
    F.ComputeHudIconGrid=function(...)
        local grid=calculate(...)
        h.gridCalls=h.gridCalls+1;h.gridTables=h.gridTables+2+#grid.slots
        return grid
    end
    dofile('presentation/v3/widgets/rs_v3_buff_head_markers.lua')
    local R=S.UIV3.BuffHeadMarkersV3;assert(R and R.running);R:VisualTick()
    return h,S,F,R
end
local function GridWork(h,fn)
    local calls,tables=h.gridCalls,h.gridTables
    fn()
    return h.gridCalls-calls,h.gridTables-tables
end
local function VisibleIds(R,scope)
    local ids={}
    for _,marker in ipairs(R.pools[scope].icons)do
        if marker.root.shown then ids[#ids+1]=marker.icon.texture end
    end
    return table.concat(ids,'|')
end
local function TraceProjections(F)
    local trace,project={},F.GetPlatesProjection
    F.GetPlatesProjection=function(self,scope,settings,labelsOnly)
        trace[#trace+1]=scope..(settings.componentLayer and ':'..settings.placement.mode or '')
        return project(self,scope,settings,labelsOnly)
    end
    return trace
end
Test('changing only one timed Aura side never projects the moving opposite HUD',function()
    local h,S,F,R=Boot('default',12)
    h.facts.player[1].timeLeft=4000;h.facts.target[1].timeLeft=4000
    assert(F:Refresh('scoped_warm',true));assert(F:PositionTick())
    local trace=TraceProjections(F)
    for _,changed in ipairs({'target','player'}) do
        local quiet=changed=='target' and 'player' or 'target'
        local from,x=#trace,R.pools[quiet].screenX
        for i=1,75 do
            h.facts[changed][1].timeLeft=4000-i*16
            h.points[quiet][1]=h.points[quiet][1]+1
            h:Step(16)
        end
        local affected,unaffected=0,0
        for i=from+1,#trace do
            if trace[i]==changed then affected=affected+1 else unaffected=unaffected+1 end
        end
        print('BUFF_SCOPED ms=1200 changed='..changed..' affected='..affected..' unaffected='..unaffected)
        assert(affected==10 and unaffected==0,'timed Aura rendered unrelated scope')
        assert(R.pools[quiet].screenX==x+75,'unchanged scope no longer follows position')
    end
end)
Test('one scope refresh renders its head and fixed layers and keeps immediate target invalidation',function()
    local h,S,F,R=Boot('horizontal',2)
    dofile('features/combat/buff_display/rs_buff_display_placement.lua')
    assert(F:EnsureStoreLoaded())
    h.facts.target[2].sources={debuff=true}
    assert(F.Commands:SetHudComponentDisplayMode('target','buffs','fixed'))
    F.laneData.target.targetPresent=true
    assert(F:Refresh('split_warm',true));assert(F:PositionTick())
    assert(R.pools.target.root.shown and R.pools.target_fixed.root.shown)
    local trace=TraceProjections(F)
    h.facts.target[1].stack=3;assert(F:Refresh('scoped_split',true));assert(F:PositionTick())
    assert(table.concat(trace,',')=='target:head,target:fixed','scoped Aura skipped a layer or touched the other unit')
    assert(R.pools.target_fixed.icons[1].stack.text=='3' and VisibleIds(R,'target'):find('buff2.dds',1,true))
    h:Event('TARGET_CHANGED')
    assert(not R.pools.target.root.shown and not R.pools.target_fixed.root.shown and R.pools.player.root.shown)
end)
Test('scoped queues coalesce before motion and preserve unscoped, environment and retry rebuilds',function()
    local h,S,F,R=Boot('horizontal',1)
    local environment=1
    S.Layout.GetUiEnvironmentRevision=function()return environment end
    assert(R:VisualTick())
    local trace=TraceProjections(F)
    local function Change(scope,stack)
        h.facts[scope][1].stack=stack;assert(F:Refresh('scoped_merge',true))
    end
    local function Both()
        assert(F:PositionTick())
        assert(table.concat(trace,',')=='player,target','mixed content did not render once per scope')
        trace[1],trace[2]=nil,nil
    end
    Change('player',2);Change('target',2);assert(#trace==0);Both()
    Change('target',3);S.Events:Publish('v3.buff_display.plates.updated','unknown_source');Both()
    Change('target',4);environment=2;Both()
    Change('target',5);R.textureRetryAt=h.ms+50;Both()
    Change('player',3);F.laneData.target.distance=25.1
    S.Events:Publish('v3.buff_display.plates.updated','distance');Both()
    assert(R.pools.target.info.distanceRoot.text=='25.1m','mixed Aura and distance dropped the other unit update')
    Change('target',6);F:InvalidateSettingsCache();Both()
end)
Test('selecting a new target updates its aura and side facts without projecting the player HUD',function()
    local h,S,F,R=Boot('horizontal',2)
    local classReads,castReads={player=0,target=0},{player=0,target=0}
    X2Unit.GetTargetAbilityTemplates=function(_,scope) classReads[scope]=classReads[scope]+1 end
    X2Unit.UnitDistance=function() return 28 end
    X2Unit.UnitGearScore=function(_,scope) if scope=='target' then return 19200 end end
    S.Services.CastingObservationV3={AcquireConsumer=function()return true end,ReleaseConsumer=function()return true end,
        Get=function(_,scope)
            castReads[scope]=castReads[scope]+1
            if scope=='target' then return {spellName='test',currMs=200,totalMs=2000} end
        end}
    F.State.settings.components.castBar.enabled=true;F.State.settings.targetLayout.components.castBar.enabled=true
    F:InvalidateSettingsCache();assert(F:ReconcileLanes());assert(F:Refresh('target_switch_warm',true))
    h:Step(16);assert(F:PositionTick())
    classReads.player,castReads.player,castReads.target=0,0,0
    local trace=TraceProjections(F)
    h.facts.target={[33]=h:Fact(33)}
    h:Event('TARGET_CHANGED');assert(not R.pools.target.root.shown and R.pools.player.root.shown)
    h:Step(2);F:PositionTick()
    assert(table.concat(trace,',')=='target','selection rebuilt the opposite HUD: '..table.concat(trace,','))
    assert(classReads.player==0 and castReads.player==0 and castReads.target==1,'target edge resampled player metadata')
    assert(F.laneData.target.gearScore==19200 and F.laneData.target.distance==28 and F.laneData.target.cast)
    assert(R.pools.target.root.shown and VisibleIds(R,'target'):find('buff33.dds',1,true))
end)
Test('only visible Aura rows dirty the HUD while management keeps the full target sample',function()
    local h,S,F,R=Boot('horizontal',8)
    local settings=F.State.settings
    settings.headShowAll=false
    settings.tracked.target.buff={2,4,6}
    local cfg=settings.targetLayout.components.buffs
    cfg.maxPerRow,cfg.maxRows=2,1
    for id,row in pairs(h.facts.target) do row.timeLeft=1000+id*100 end
    F:InvalidateSettingsCache();assert(F:Refresh('visible_warm',true));assert(F:PositionTick())
    local trace=TraceProjections(F)
    local target=R.pools.target
    assert(target.icons[1].icon.texture=='buff2.dds' and target.icons[2].icon.texture=='buff4.dds')
    local x=target.screenX
    for i=1,10 do
        h.facts.target[1].timeLeft=1000-i*90
        h.facts.target[6].stack=i+1
        h.points.target[1]=h.points.target[1]+1
        assert(F:Refresh('outside_visible_slots',true));assert(F:PositionTick())
    end
    local rows=F:GetProjection('target')
    assert(#rows==8 and rows[1].id==1 and rows[1].timeLeft==100 and rows[6].stack==11)
    print('BUFF_OFFSCREEN changes=10 scopeProjections='..#trace)
    assert(#trace==0 and target.screenX==x+10,'an untracked or overflow row rebuilt the HUD or stopped motion')
    h.facts.target[6].timeLeft=10
    assert(F:Refresh('short_buff_enters_view',true));assert(F:PositionTick())
    assert(#trace==1 and trace[1]=='target' and target.icons[1].icon.texture=='buff6.dds' and target.icons[1].stack.text=='11')
    h.facts.target[6]=nil
    assert(F:Refresh('short_buff_expires',true));assert(F:PositionTick())
    assert(#trace==2 and target.icons[2].icon.texture=='buff4.dds','expiry did not reveal the next visible row')
    settings.headShowAll=true;F:InvalidateSettingsCache()
    h.facts.target[1].sources={hidden=true,buff=true}
    assert(F:Refresh('show_all_except_hidden',true));assert(F:PositionTick())
    local builds=#trace
    h.facts.target[1].stack=7
    assert(F:Refresh('hidden_only',true));assert(F:PositionTick())
    assert(#trace==builds and target.icons[1].icon.texture=='buff2.dds','untracked hidden source changed show-all HUD')
end)
Test('repeated target switches hide the used markers without visiting idle icon slots',function()
    local h,S,F,R=Boot('horizontal',1)
    local pool=R.pools.target
    local unused={}
    for i=2,#pool.icons do unused[pool.icons[i].root]=true end
    local ensure=S.UI.EnsureVisible
    local idleHides=0
    S.UI.EnsureVisible=function(self,widget,visible,...)
        if not visible and unused[widget] then idleHides=idleHides+1 end
        return ensure(self,widget,visible,...)
    end
    for id=2,11 do
        h.facts.target={[id]=h:Fact(id)}
        h:Event('TARGET_CHANGED')
        assert(not pool.root.shown and not pool.icons[1].root.shown,'old target survived invalidation')
        h:Step(2);assert(F:PositionTick())
        assert(pool.root.shown and pool.icons[1].root.shown and pool.icons[1].icon.texture=='buff'..id..'.dds')
    end
    print('BUFF_SWITCH_POOL switches=10 slots='..#pool.icons..' unusedHideChecks='..idleHides)
    assert(idleHides==0,'target selection repeatedly submitted hidden idle slots')
end)
Test('rapid enemy switches change every texture immediately and reuse confirmed local anchors',function()
    local h,S,F,R=Boot('horizontal',24)
    local pool=R.pools.target
    local rootToSlot={}
    for i=1,24 do rootToSlot[pool.icons[i].root]=i end
    local project,hudProjections=F.GetPlatesProjection,0
    F.GetPlatesProjection=function(self,scope,settings,mode)
        if scope=='target' and mode=='hud' then hudProjections=hudProjections+1 end
        return project(self,scope,settings,mode)
    end
    local ensure=S.UI.EnsureAnchor
    local checks=0
    S.UI.EnsureAnchor=function(self,widget,parent,...)
        if parent==pool.root and rootToSlot[widget] then checks=checks+1 end
        return ensure(self,widget,parent,...)
    end
    for n=1,18 do
        local base=100000+n*100
        h.facts.target={}
        for i=1,24 do h.facts.target[base+i]=h:Fact(base+i) end
        h:Event('TARGET_CHANGED');assert(not pool.root.shown,'retired target was still visible')
        h.points.target[1]=h.points.target[1]+2
        h:Step(2);assert(F:PositionTick())
        assert(pool.root.shown and pool.screenX==math.floor(h.points.target[1]+pool.offsetX+.5))
        for i=1,24 do
            assert(pool.icons[i].root.shown and pool.icons[i].icon.texture=='buff'..(base+i)..'.dds')
        end
        for frame=1,4 do h:Step(16) end
    end
    print('BUFF_SWITCH_GEOMETRY switches=18 icons=24 childAnchorChecks='..checks)
    assert(checks>0 and checks<=24*8,'unchanged local anchors were resubmitted on most switches')
    assert(hudProjections>=18,'switch renderer did not use the HUD projection')
    local reject=true
    local rejectedWidget
    S.UI.EnsureAnchor=function(self,widget,parent,x,y,...)
        if reject and parent==pool.root and rootToSlot[widget] and (widget.x~=x or widget.y~=y) then
            rejectedWidget=widget
            return false,false,'anchor_rejected'
        end
        return ensure(self,widget,parent,x,y,...)
    end
    for _,row in pairs(h.facts.target) do row.sources={debuff=true} end
    h:Event('TARGET_CHANGED');h:Step(2);assert(F:PositionTick())
    assert(rejectedWidget and not pool.root.shown,'new local geometry was skipped or partially displayed')
    reject=false;h:Step(51);assert(F:PositionTick());assert(pool.root.shown)
    local x,y=rejectedWidget.x,rejectedWidget.y
    assert(R:VisualTick());assert(rejectedWidget.x==x and rejectedWidget.y==y,'recovered geometry differed from a full render')
    h.facts.target={[99]=h:Fact(99)}
    h:Event('TARGET_CHANGED');h:Step(2);assert(F:PositionTick())
    assert(pool.root.shown and pool.icons[1].icon.texture=='buff99.dds' and not pool.icons[2].root.shown)
end)
Test('render projection visits only active aura channels and keeps drawable fields detached',function()
    local h,S,F,R=Boot('horizontal',12)
    local settings=F:GetScopeSettingsProjection('target')
    settings.components.debuffs.enabled=false
    for i=7,12 do h.facts.target[i].sources={debuff=true} end
    assert(F:RefreshScope('target',true))
    F.laneData.target.buffRows[1].gradeIconPath='grade.dds'
    local count,tracked=0,F.HasTrackedStatus
    F.HasTrackedStatus=function(...) count=count+1;return tracked(...) end
    local full=F:GetPlatesProjection('target',settings)
    local fullVisits=count;count=0
    local hud=F:GetPlatesProjection('target',settings,'hud')
    print('BUFF_RENDER_PROJECTION publicRowsVisited='..fullVisits..' hudRowsVisited='..count)
    assert(count==6 and fullVisits==12 and #full.debuffs==6 and #hud.debuffs==0)
    assert(full.components and hud.components==nil and #hud.buffs==6)
    assert(hud.buffs[1].id==1 and hud.buffs[1].gradeIconPath=='grade.dds' and hud.buffs[1].name==nil)
    hud.buffs[1].iconPath='changed.dds'
    assert(full.buffs[1].iconPath=='buff1.dds' and F.laneData.target.buffRows[1].iconPath=='buff1.dds')
end)
Test('an environment change verifies idle slots and a rejected old target hide keeps the group hidden',function()
    local h,S,F,R=Boot('horizontal',2)
    local environment=1
    S.Layout.GetUiEnvironmentRevision=function() return environment end
    assert(R:VisualTick())
    local pool=R.pools.target
    local old=pool.icons[2].root
    local idle=pool.icons[#pool.icons].root
    local ensure=S.UI.EnsureVisible
    local reject=false
    local checks=0
    S.UI.EnsureVisible=function(self,widget,visible,...)
        if widget==idle and not visible then checks=checks+1 end
        if widget==old and not visible and reject then return false,false,'hide_rejected' end
        return ensure(self,widget,visible,...)
    end
    environment=environment+1
    h.facts.target[1].stack=3;assert(F:Refresh('environment_change',true));assert(F:PositionTick())
    assert(checks==1,'environment change did not revalidate previously confirmed idle slots')
    reject=true
    h.facts.target={[9]=h:Fact(9)};h:Event('TARGET_CHANGED');h:Step(2);assert(F:PositionTick())
    assert(old.shown and not pool.root.shown,'failed hide exposed a marker from the previous target')
    reject=false;h.ms=h.ms+51;assert(R:MotionTick())
    assert(pool.root.shown and not old.shown and pool.icons[1].icon.texture=='buff9.dds')
end)
Test('management callbacks publish current Aura sides once with direct or nested refresh',function()
    for _,nested in ipairs({false,true}) do
        local h,S,F,R=Boot('horizontal',1)
        local notices=0
        S.Events:SubscribeInternal('v3.buff_display.updated',{},function(_,reason)
            if reason~='outer_scope' then return end
            h.facts.player[1].stack=4
            if nested then assert(F:Refresh('nested_scope',true)) else assert(F:RefreshScope('player',true)) end
        end)
        S.Events:SubscribeInternal('v3.buff_display.plates.updated',{},function(_,reason)
            if reason=='outer_scope' or reason=='nested_scope' then notices=notices+1 end
        end)
        local trace=TraceProjections(F)
        h.facts.target[1].stack=3
        assert(F:Refresh('outer_scope',true));assert(F:PositionTick())
        assert(table.concat(trace,',')=='player,target','management callback Aura did not reach both HUDs in this frame')
        assert(R.pools.player.icons[1].stack.text=='4' and R.pools.target.icons[1].stack.text=='3')
        assert(notices==1,'nested refresh duplicated the resulting HUD notification')
    end
end)
Test('management callback restart cannot publish HUD work from the retired Aura lease',function()
    local h,S,F=Host({runtimeHud=true,noRenderer=true})
    S.Events:SubscribeInternal('v3.buff_display.updated',{},function(_,reason)
        if reason~='retired_scope' then return end
        assert(F:ReleaseConsumer('test:observer'))
        assert(F:AcquireConsumer('test:observer'))
    end)
    local retired,fresh=0,0
    S.Events:SubscribeInternal('v3.buff_display.plates.updated',{},function(_,reason)
        if reason=='retired_scope' then retired=retired+1 end
        if reason=='fresh_scope' then fresh=fresh+1 end
    end)
    h.facts.target[1]=h:Fact(1)
    assert(F:Refresh('retired_scope',true))
    assert(retired==0 and F.consumerCount==1,'retired Aura batch dirtied the restarted HUD')
    assert(F:Refresh('fresh_scope',true));assert(fresh==1,'restarted Aura lost its initial notification')
end)
Test('target invalidated during management publication stays cleared until its new sample',function()
    local h,S,F,R=Boot('horizontal',1)
    S.Events:SubscribeInternal('v3.buff_display.updated',{},function(_,reason)
        if reason~='target_switch_scope' then return end
        h.facts.target={[2]=h:Fact(2)}
        h:Event('TARGET_CHANGED')
    end)
    h.facts.target[1].stack=3
    assert(F:Refresh('target_switch_scope',true))
    assert(not R.pools.target.root.shown,'synchronous target invalidation did not hide its old frame')
    assert(F:PositionTick());assert(not R.pools.target.root.shown,'old target scope was shown again')
    h:Step(2);h:Step(16)
    assert(R.pools.target.root.shown and VisibleIds(R,'target'):find('buff2.dds',1,true))
end)
Test('unchanged live samples do not rebuild either HUD while movement still follows the target',function()
    local h,S,F,R=Boot('default',12)
    assert(F:Refresh('audit_initial',true));assert(R:MotionTick())
    local builds,projections,scans=R.motionMetrics.contentBuilds,R.metrics.projections,h.scans
    local labels,updates=0,0
    S.Events:SubscribeInternal('v3.buff_display.updated',{},function()updates=updates+1 end)
    for _,scope in ipairs({'player','target'}) do
        for _,marker in ipairs(R.pools[scope].icons) do
            for _,widget in ipairs({marker.stack,marker.time}) do
                local set=widget.SetText
                widget.SetText=function(self,...)
                    labels=labels+1
                    return set(self,...)
                end
            end
        end
    end
    local start=R.pools.target.screenX
    for _=1,75 do h.points.target[1]=h.points.target[1]+1;h:Step(16) end
    print('BUFF_STEADY ms=1200 scans='..(h.scans-scans)..' updates='..updates..
        ' fullBuilds='..(R.motionMetrics.contentBuilds-builds)..' scopeProjections='..(R.metrics.projections-projections)..' labelCalls='..labels)
    assert(h.scans-scans==20 and updates==10,'unchanged sample skipped Aura or management cadence')
    assert(R.pools.target.screenX==start+75,'stable HUD did not follow unit movement')
    assert(R.motionMetrics.contentBuilds==builds and R.metrics.projections==projections and labels==0,'unchanged sample rebuilt HUD content')
end)
Test('changing visible labels keeps accepted child anchors and updates both moving HUDs',function()
    local h,S,F,R=Boot('horizontal',32)
    local childAnchors=0
    local player,target=R.pools.player,R.pools.target
    local ensure=S.UI.EnsureAnchor
    S.UI.EnsureAnchor=function(self,widget,parent,...)
        if parent==player.root or parent==target.root then childAnchors=childAnchors+1 end
        return ensure(self,widget,parent,...)
    end
    local px,tx=player.screenX,target.screenX
    for i=1,10 do
        h.ms=h.ms+16
        h.facts.target[1].timeLeft=4100-i*100
        h.facts.player[1].stack=i+1
        h.points.player[1],h.points.target[1]=h.points.player[1]+1,h.points.target[1]-1
        assert(F:Refresh('visible_labels',true));assert(F:PositionTick())
        assert(player.icons[1].stack.text==tostring(i+1))
        assert(target.icons[1].time.text==string.format('%.1f',(4100-i*100)/1000))
    end
    print('BUFF_LABELS updates=10 effectsPerSide=32 childAnchorChecks='..childAnchors)
    assert(childAnchors==0,'timer or stack resubmitted stable child geometry')
    assert(player.screenX==px+10 and target.screenX==tx-10)
    local projections=R.metrics.projections
    h.facts.target[2].timeLeft=10;assert(F:Refresh('row_reordered',true))
    h.facts.target[2].stack=9;assert(F:Refresh('labels_after_reorder',true))
    assert(F:PositionTick());assert(R.metrics.projections==projections+1,'layout update was lost after a label event')
    assert(target.icons[1].icon.texture=='buff2.dds' and target.icons[1].stack.text=='9' and target.icons[2].icon.texture=='buff1.dds')
end)
Test('coalesced target labels keep the latest distance and inferred equipment in the same frame',function()
    local h,S,F,R=Boot('horizontal',2)
    local pool=R.pools.target
    h.facts.target[1].stack=3;assert(F:Refresh('labels_first',true))
    F.laneData.target.distance=28.5
    S.Events:Publish('v3.buff_display.plates.updated','distance')
    assert(F:PositionTick())
    assert(pool.info.distanceRoot.text=='28.5m' and pool.icons[1].stack.text=='3')
    -- 目标武器事实来自隐藏的被动状态，即使其图标未进入可见 Buff 行也要重画装备。
    local id=S.GameIds.Plates.TargetWeaponPriority[1]
    h.facts.target[id]=h:Fact(id);h.facts.target[id].sources={hidden=true}
    h.facts.target[1].stack=4;assert(F:Refresh('labels_with_weapon',true))
    h.facts.target[1].stack=5;assert(F:Refresh('more_labels',true));assert(F:PositionTick())
    assert(pool.icons[1].stack.text=='5' and VisibleIds(R,'target'):find('buff'..id..'.dds',1,true))
end)
Test('sustained timer updates repair native drift and retry failed geometry',function()
    local h,S,F,R=Boot('horizontal',32)
    local pool=R.pools.target
    local icon=pool.icons[1].root
    local x=icon.x
    local ensure,count=S.UI.EnsureAnchor,0
    S.UI.EnsureAnchor=function(self,widget,...)
        if widget==icon then count=count+1 end
        return ensure(self,widget,...)
    end
    for i=1,10 do
        h.ms=h.ms+120;h.facts.target[1].timeLeft=5000-i*120
        assert(F:Refresh('regular_timer',true));assert(F:PositionTick())
    end
    print('BUFF_LABEL_BACKSTOP samples=10 firstIconAnchorChecks='..count)
    assert(count>0 and count<=4,'stable timer samples did not share a bounded geometry check')
    icon.x=x+10;h.rejectAnchor=icon
    h.ms=h.ms+251;h.facts.target[1].stack=2
    assert(F:Refresh('native_drift',true));assert(F:PositionTick());assert(not pool.ready and not pool.root.shown)
    h.rejectAnchor=nil;h.ms=h.ms+51;assert(F:PositionTick())
    assert(pool.ready and pool.root.shown and icon.x==x and pool.icons[1].stack.text=='2')
end)
Test('label projections copy only visible text facts and leave complete snapshots detached',function()
    local h,S,F,R=Boot('horizontal',8)
    h.facts.player[3].sources={debuff=true}
    assert(F:Refresh('projection_split',true))
    local settings=F:GetScopeSettingsProjection('player')
    settings.components.buffs.enabled=false
    local full=F:GetPlatesProjection('player',settings)
    local labels=F:GetPlatesProjection('player',settings,true)
    assert(#full.buffs==7 and full.components and #labels.buffs==0 and #labels.debuffs==1)
    assert(labels.components==nil and labels.cooldowns==nil and labels.debuffs[1].name==nil)
    assert(labels.debuffs[1].id==3 and labels.debuffs[1].iconPath=='buff3.dds' and labels.debuffs[1].timeText=='--')
    labels.debuffs[1].timeText='changed'
    assert(full.debuffs[1].timeText=='--' and F.laneData.player.debuffRows[1].timeText=='--')
end)
Test('events update changed stack and timer and refresh short buffs immediately',function()
    local h,S,F,R=Boot('horizontal',1)
    local marker=R.pools.player.icons[1]
    local function EventSample()
        h:Event('BUFF_UPDATE');h:Step(51);h:Step(16)
    end
    h.facts.player[1].stack=4;h.facts.player[1].timeLeft=222
    EventSample()
    assert(marker.stack.text=='4' and marker.time.text=='0.2')
    local n=R.motionMetrics.contentBuilds
    h.facts.player[1].timeLeft=245;EventSample()
    assert(R.motionMetrics.contentBuilds==n and F:GetProjection('player')[1].timeLeft==245,'same formatted timer dirtied HUD or hid raw facts')
    h.facts.player[1]=nil;h.facts.player[71]=h:Fact(71);h.facts.player[71].timeLeft=10
    EventSample()
    assert(marker.icon.texture=='buff71.dds' and marker.stack.text=='' and marker.time.text=='0.0')
    h.facts.player[71]=nil;EventSample()
    assert(not string.find(VisibleIds(R,'player'),'buff71.dds',1,true),'expired short buff remained visible')
end)
Test('pooled labels submit only changed words and retry a rejected native update',function()
    local h,S,F,R=Boot('horizontal',1)
    local marker=R.pools.player.icons[1]
    local stack,time=marker.stack,marker.time
    local writeStack,writeTime=stack.SetText,time.SetText
    local stackWrites,timeWrites,reject=0,0,true
    stack.SetText=function(self,text)stackWrites=stackWrites+1;return writeStack(self,text)end
    time.SetText=function(self,text)
        timeWrites=timeWrites+1
        if reject then return false end
        return writeTime(self,text)
    end
    h.facts.player[1].timeLeft=550;assert(F:Refresh('text_rejected',true));assert(R:MotionTick())
    assert(stackWrites==0 and timeWrites==1 and not time.shown and marker.root.shown,'rejected timer rewrote stack or hid icon')
    reject=false;h.ms=h.ms+51;assert(R:MotionTick())
    assert(stackWrites==0 and timeWrites==2 and time.shown and time.text=='0.5','timer retry did not restore current text')
    R:VisualTick();assert(stackWrites==0 and timeWrites==2,'full redraw resubmitted accepted text')
    F.State.settings.headShowTime=false;F:InvalidateSettingsCache();S.Events:Publish('v3.buff_display.settings','test')
    assert(not time.shown and time.text=='','timer setting retained previous display')
end)
Test('stack and timer labels recover when showing fails after their text succeeds',function()
    local h,S,F,R=Boot('horizontal',1)
    local marker=R.pools.player.icons[1]
    local stack,time=marker.stack,marker.time
    local writeStack,writeTime=stack.SetText,time.SetText
    local writes,rejectText,rejectShow,showFailures=0,true,false,0
    stack.SetText=function(self,text)
        writes=writes+1
        if rejectText then return false end
        return writeStack(self,text)
    end
    time.SetText=function(self,text)
        writes=writes+1
        if rejectText then return false end
        return writeTime(self,text)
    end
    local function RejectShow(widget,value)
        if not rejectShow or not value or (widget~=stack and widget~=time) then return false end
        showFailures=showFailures+1
        return true
    end
    local setVisible,ensureVisible=S.UI.SetVisible,S.UI.EnsureVisible
    S.UI.SetVisible=function(self,widget,value,...)
        if RejectShow(widget,value) then return false end
        return setVisible(self,widget,value,...)
    end
    S.UI.EnsureVisible=function(self,widget,value,...)
        if RejectShow(widget,value) then return false,false,'visibility_rejected' end
        return ensureVisible(self,widget,value,...)
    end
    h.facts.player[1].stack=4;h.facts.player[1].timeLeft=550
    assert(F:Refresh('label_retry',true));assert(R:MotionTick())
    assert(not stack.shown and not time.shown and marker.root.shown and writes==2)
    rejectText=false;rejectShow=true;h.ms=h.ms+51;assert(R:MotionTick())
    assert(stack.text=='4' and time.text=='0.5' and writes==4)
    assert(not stack.shown and not time.shown and showFailures==2,'fixture did not reject recovering label visibility')
    rejectShow=false;h.ms=h.ms+51;assert(R:MotionTick())
    assert(stack.shown and time.shown and writes==4,'visibility did not retry independently with unchanged Aura')
end)
Test('icon visibility rejections retry without needing another changed Aura sample',function()
    local h,S,F,R=Boot('horizontal',1)
    local marker=R.pools.target.icons[2]
    local ensure,reject=S.UI.EnsureVisible,true
    S.UI.EnsureVisible=function(self,widget,value,...)
        if widget==marker.root and reject==value then return false,false,'visibility_rejected' end
        return ensure(self,widget,value,...)
    end
    h.facts.target[2]=h:Fact(2);assert(F:Refresh('show_retry',true));assert(R:MotionTick())
    assert(not marker.root.shown,'rejected marker was shown')
    reject=nil;h.ms=h.ms+51;assert(R:MotionTick())
    assert(marker.root.shown,'accepted visibility retry did not show marker')
    reject=false;h.facts.target[2]=nil;assert(F:Refresh('hide_retry',true));assert(R:MotionTick())
    assert(marker.root.shown,'fixture did not reject native hide')
    reject=nil;h.ms=h.ms+51;assert(R:MotionTick())
    assert(not marker.root.shown,'accepted visibility retry did not hide expired marker')
end)
Test('rejected grade visibility retries the same tooltip and caches accepted visibility',function()
    local h,S,F,R=Boot('horizontal',1)
    local gear=S.Services.GearV3
    local read=gear.GetEquipped
    gear.GetEquipped=function(self,slot)
        local item=read(self,slot)
        if slot==(ES_MAINHAND or 16) then item.gradeIcon='grade.dds' end
        return item
    end
    local grade,attempts,reject=nil,0,true
    local function RejectGrade(widget,value)
        if not value then return false end
        for _,marker in ipairs(R.pools.player.icons) do
            if marker.grade==widget then grade=widget;attempts=attempts+1;return reject end
        end
        return false
    end
    local setVisible,ensureVisible=S.UI.SetVisible,S.UI.EnsureVisible
    S.UI.SetVisible=function(self,widget,value,...)
        if RejectGrade(widget,value) then return false end
        return setVisible(self,widget,value,...)
    end
    S.UI.EnsureVisible=function(self,widget,value,...)
        if RejectGrade(widget,value) then return false,false,'grade_show_rejected' end
        return ensureVisible(self,widget,value,...)
    end
    assert(F:EquipmentTick());assert(R:MotionTick())
    assert(grade and grade.texture=='grade.dds' and not grade.shown and attempts==1)
    reject=false;h.ms=h.ms+51;assert(R:MotionTick())
    assert(grade.shown and attempts==2,'grade visibility did not retry without new gear facts')
    assert(R:VisualTick());assert(attempts==2,'accepted grade visibility was resubmitted')
end)
Test('unchanged explicit grids allocate no repeated coordinate tables',function()
    local h,S,F,R=Boot('horizontal')
    local scans,reads,anchors,textures=h.scans,h.projectionReads,h.anchors,h.textures
    local calls,tables=GridWork(h,function()for _=1,3 do R:VisualTick()end end)
    print('BUFF_GRID_WORK calls='..calls..' tables='..tables..' scans='..(h.scans-scans)..
        ' nativeProjection='..(h.projectionReads-reads)..' anchors='..(h.anchors-anchors)..' textures='..(h.textures-textures))
    assert(calls==0 and tables==0,'unchanged grids still allocate coordinates')
    assert(h.scans==scans and h.projectionReads==reads,'rendering read extra Native facts')
    assert(h.anchors==anchors and h.textures==textures,'unchanged grid resubmitted Native geometry/texture')
end)
Test('legacy rows use the detached projection array without per-row slices',function()
    local h,S,F,R=Boot('default',32)
    local arrays={};local get=F.GetPlatesProjection
    F.GetPlatesProjection=function(self,scope,...)
        local plates,rev=get(self,scope,...);arrays[scope]=plates.buffs;return plates,rev
    end
    local rows,slices=0,0
    debug.sethook(function()
        local info=debug.getinfo(2,'nS')
        if info.name=='RenderIconRow' and string.find(info.source,'rs_v3_buff_head_markers.lua',1,true)then
            local _,scope=debug.getlocal(2,1);local _,array=debug.getlocal(2,3)
            rows=rows+1;if array~=arrays[scope]then slices=slices+1 end
        end
    end,'c')
    local ok,err=pcall(function()R:VisualTick()end);debug.sethook();assert(ok,err)
    print('BUFF_LEGACY_ROW_WORK rows='..rows..' sliceTables='..slices)
    assert(rows==8 and slices==0,'legacy renderer still copies every row into a temporary slice')
    assert(R.pools.player.icons[9].icon.texture=='buff9.dds' and R.pools.player.icons[32].icon.texture=='buff32.dds',
        'array range indexing changed row contents')
end)
Test('count changes rebuild only the affected scope then reuse its new grid',function()
    local h,S,F,R=Boot('horizontal')
    h.facts.player[32]=nil;assert(F:RefreshScope('player',true))
    assert(GridWork(h,function()R:VisualTick()end)==1,'count change did not replace one scope grid')
    assert(GridWork(h,function()R:VisualTick()end)==0)
    assert(not string.find(VisibleIds(R,'player'),'buff32.dds',1,true),'removed Buff retained its texture')
end)
Test('settings geometry and orientation changes rebuild then render exact pure coordinates',function()
    local h,S,F,R=Boot('vertical',14)
    local cfg=F.State.settings.components.buffs
    cfg.size=34;cfg.spacing=5;cfg.maxPerRow=5;cfg.maxRows=3;cfg.x=37;cfg.y=-23
    F.State.settings.plateScale=1.25
    F.HudArrangementState.player.buffs='horizontal';F:InvalidateSettingsCache()
    local beforeX=R.pools.player.icons[1].root.x
    assert(GridWork(h,function()R:VisualTick()end)>0)
    assert(R.pools.player.icons[1].root.x~=beforeX,'new settings did not move icons')
    assert(R.pools.player.icons[1].root.width==42,'new scaling did not change icon size')
    assert(GridWork(h,function()R:VisualTick()end)==0)
    local a,b=R.pools.player.icons[1].root,R.pools.player.icons[2].root
    assert(b.x-a.x==48 and b.y==a.y,'horizontal spacing differs from scaled pure geometry')
end)
Test('metadata stack timer and short Buff arrivals use current facts with reused geometry',function()
    local h,S,F,R=Boot('horizontal',8)
    h.facts.player[1].iconPath='fresh.dds';h.facts.player[1].name='Fresh metadata'
    h.facts.player[1].stack=7;h.facts.player[1].timeLeft=200
    assert(F:RefreshScope('player',true));assert(GridWork(h,function()R:VisualTick()end)==0)
    local icon=R.pools.player.icons[1]
    assert(icon.icon.texture=='fresh.dds' and icon.stack.text=='7' and icon.time.text=='0.2')
    h.facts.player[1]=nil;h.facts.player[40]=h:Fact(40);h.facts.player[40].timeLeft=10
    assert(F:RefreshScope('player',true));assert(GridWork(h,function()R:VisualTick()end)==0)
    assert(not string.find(VisibleIds(R,'player'),'fresh.dds',1,true),'expired short Buff remains visible')
    assert(string.find(VisibleIds(R,'player'),'buff40.dds',1,true),'new short Buff was deferred')
end)
Test('classification version override and source changes immediately replace rendered categories',function()
    local h,S,F,R=Boot('horizontal',1)
    local C=S.Services.StatusClassificationV3;C.version=C.version+1
    F.State.settings.classification[1]='debuff';F:InvalidateSettingsCache()
    assert(F:RefreshScope('player',true));R:VisualTick()
    assert(#F.laneData.player.buffRows==0 and #F.laneData.player.debuffRows==1)
    h.facts.player[1].sources={hidden=true};F.State.settings.classification[1]=nil
    C.version=C.version+1;F:InvalidateSettingsCache();assert(F:RefreshScope('player',true));R:VisualTick()
    assert(#F.laneData.player.buffRows==0 and #F.laneData.player.debuffRows==0)
    assert(not string.find(VisibleIds(R,'player'),'buff1.dds',1,true),'unknown classification retained prior row')
end)
Test('legacy dual tracking renders only the observed category and hides unresolved conflicts',function()
    local h,S,F,R=Boot('horizontal',1)
    local settings=F.State.settings
    settings.headShowAll=false
    settings.tracked.player.buff={1};settings.tracked.player.debuff={1}
    F:InvalidateSettingsCache()
    h.facts.player[1].sources={buff=true,debuff=true,hidden=true}
    assert(F:RefreshScope('player',true));R:VisualTick()
    assert(#F.laneData.player.buffRows==0 and #F.laneData.player.debuffRows==0)
    assert(not VisibleIds(R,'player'):find('buff1.dds',1,true))
    h.facts.player[1].sources={debuff=true};h.facts.player[1].timeLeft=200
    assert(F:RefreshScope('player',true));R:VisualTick()
    assert(#F.laneData.player.buffRows==0 and #F.laneData.player.debuffRows==1)
    local _, count=VisibleIds(R,'player'):gsub('buff1%.dds','')
    assert(count==1,'short Debuff was deferred or rendered twice')
    h.facts.player[1]=nil
    assert(F:RefreshScope('player',true));R:VisualTick()
    assert(not VisibleIds(R,'player'):find('buff1.dds',1,true),'expired Debuff is still visible')
end)
Test('failed and partial scans never substitute old Buff rows',function()
    local h,S,F,R=Boot('horizontal',1)
    local A=S.Services.AuraObservationV3;local get=A.GetSnapshot
    A.GetSnapshot=function()return nil,'injected_read_failure'end
    assert(not F:RefreshScope('target',true));R:VisualTick()
    assert(VisibleIds(R,'target')=='','failed scan retained old Buff')
    A.GetSnapshot=get;h.facts.target={[70]=h:Fact(70)}
    A.GetStatusMap=function(_,snap)return h.Copy(h.facts[snap.scope]),{available=true,complete=false,reliable=false}end
    assert(F:RefreshScope('target',true));R:VisualTick()
    assert(VisibleIds(R,'target')=='buff70.dds' and not F.coverage.target.complete)
end)
Test('target invalidation hides immediately and equal size replacement cannot reuse old content',function()
    local h,S,F,R=Boot('horizontal',8)
    h:Event('TARGET_CHANGED');assert(not R.pools.target.root.shown,'old target remained visible on event edge')
    h.facts.target={};for id=41,48 do h.facts.target[id]=h:Fact(id)end
    assert(F:RefreshScope('target',true));R:VisualTick()
    assert(R.pools.target.icons[1].icon.texture=='buff41.dds' and not string.find(VisibleIds(R,'target'),'buff1.dds',1,true))
end)
Test('rejected Native geometry retries even when the pure grid is retained',function()
    local h,S,F,R=Boot('horizontal',8);local p=R.pools.player;local root=p.icons[1].root;local x=root.x
    root.x=x+10;h.rejectAnchor=root
    assert(GridWork(h,function()R:VisualTick()end)==0)
    assert(not p.ready and not p.root.shown,'rejected Native geometry was accepted as cached success')
    h.rejectAnchor=nil;h.ms=h.ms+60
    assert(GridWork(h,function()R:MotionTick()end)==0)
    assert(p.ready and p.root.shown and root.x==x,'cached grid swallowed Native retry')
end)
Test('public grids stay detached and replacing the calculator invalidates private reuse',function()
    local h,S,F,R=Boot('horizontal',8);local calculate=F.ComputeHudIconGrid
    local a=calculate(8,29,2,8,4,false,true);local b=calculate(8,29,2,8,4,false,true)
    assert(a~=b and a.slots~=b.slots and a.slots[1]~=b.slots[1])
    local x=R.pools.player.icons[1].root.x;a.slots[1].x=999999;R:VisualTick()
    assert(R.pools.player.icons[1].root.x==x,'public mutable grid leaked into renderer cache')
    local replacements=0
    F.ComputeHudIconGrid=function(...)replacements=replacements+1;return calculate(...)end
    R:VisualTick();assert(replacements==2,'calculator replacement was hidden by a stale cache')
end)
Test('public full snapshots cannot mutate the next render or current live rows',function()
    local h,S,F,R=Boot('horizontal',8)
    local a=F:GetPlatesProjection('player');local b=F:GetPlatesProjection('player')
    assert(a~=b and a.buffs~=b.buffs and a.buffs[1]~=b.buffs[1] and a.components~=b.components)
    a.buffs[1].iconPath='poison.dds';a.buffs[1].timeText='poison';a.components.buffs.size=99999
    R:VisualTick()
    assert(R.pools.player.icons[1].icon.texture=='buff1.dds' and R.pools.player.icons[1].time.text~='poison')
    assert(F.laneData.player.buffRows[1].iconPath=='buff1.dds' and b.components.buffs.size~=99999)
end)
Test('viewport and unit motion apply current coordinates while relative grids remain reusable',function()
    local h,S,F,R=Boot('vertical',8);local root=R.pools.player.root;local before=root.x
    h.width,h.height=700,500;h.points.player={650,350,1}
    local calls=GridWork(h,function()F:PositionTick();R:VisualTick()end)
    assert(calls==0,'viewport changes rebuilt unchanged relative coordinates')
    assert(root.x~=before,'new viewport/position did not reach HUD')
    for _,marker in ipairs(R.pools.player.icons)do
        if marker.root.shown then local x,y=h:World(marker.root)
            assert(x>=0 and x+marker.root.width<=700 and y>=0 and y+marker.root.height<=500,
                'cached relative grid bypassed current viewport clipping')
        end
    end
end)
Test('count churn replaces a bounded private grid slot and stop drops all grid references',function()
    local h,S,F,R=Boot('horizontal',8);local calculate=F.ComputeHudIconGrid
    local retained=setmetatable({},{__mode='k'})
    F.ComputeHudIconGrid=function(...)local grid=calculate(...);retained[grid]=true;return grid end
    for count=1,24 do
        for _,scope in ipairs({'player','target'})do
            h.facts[scope]={};for id=1,count do h.facts[scope][id]=h:Fact(id)end
            assert(F:RefreshScope(scope,true))
        end
        R:VisualTick()
    end
    collectgarbage('collect');local count=0;for _ in pairs(retained)do count=count+1 end
    assert(count==2,'count churn retained historical grids: '..count)
    assert(R:Stop('bounded_cache_test'));collectgarbage('collect')
    assert(next(retained)==nil,'stop leaked old grids')
end)
Test('unknown revisions preserve uncached behavior and stopping releases retained grids',function()
    local h,S,F,R=Boot('horizontal',8);F.settingsRevision=nil
    assert(GridWork(h,function()R:VisualTick()end)==2)
    assert(GridWork(h,function()R:VisualTick()end)==2)
    F.settingsRevision=20;R:VisualTick();assert(R:Stop('test'))
    assert(GridWork(h,function()assert(R:Start())end)>0,'stop retained private grid references')
    assert(GridWork(h,function()R:VisualTick()end)==0)
    assert(R:Stop('test'));assert(F:ReleaseConsumer('test:observer'))
    assert(F.consumerCount==0 and not F.auraHeld)
end)
print('BUFF_PROJECTION_HOTPATH_RESULT passed='..passed..' failed='..failed..' runtime='.._VERSION)
if failed>0 then os.exit(1)end
