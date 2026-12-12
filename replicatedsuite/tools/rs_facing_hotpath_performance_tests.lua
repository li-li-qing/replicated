-- Replicated Suite · 朝向提示热路径回归
-- 真实 Feature、Presenter、Demand 和 ScreenProjection；测试时钟触发真实 Scheduler 注册的回调。
-- 原生输入与绘制边界使用替身，不驱动客户端 OnUpdate。
local H=dofile('tools/rs_udf_numeric_test_host.lua')
local TASK='v3_facing_indicator_refresh'
local passed,failed=0,0
local function Test(name,fn)
    local ok,err=xpcall(fn,debug.traceback)
    if ok then passed=passed+1;print('PASS facing-hotpath '..name)
    else failed=failed+1;print('FAIL facing-hotpath '..name..': '..tostring(err)) end
end
local function Boot(present,initialDisk)
    local S,_,storage=H.Boot(initialDisk)
    local c={now=0,targetId=24,x=15,y=15,angle=0,fov=math.pi/2,environment=0,fontCalls=0,anchorCalls=0,nativeCalls={}}
    S.Events=nil
    S.Scheduler=nil
    dofile('core/rs_events.lua')
    dofile('core/rs_scheduler.lua')
    S.NowMs=function()return c.now end
    function S.FeatureRuntime:IsEnabled(id)return S.Features[id].enabled end
    UIParent={GetScreenWidth=function()return 960 end,GetScreenHeight=function()return 640 end,
        GetViewCameraPos=function()return {x=0,y=-100,z=5} end,
        GetViewCameraDir=function()return {x=0,y=1,z=0} end,
        GetViewCameraFov=function()return c.fov end}
    X2Unit={GetTargetUnitId=function()return c.targetId end,
        GetUnitWorldPositionByTarget=function(_,unit)
            if unit=='player' then return 0,0,0,0 end
            return c.x,c.y,0,c.angle
        end,
        GetUnitScreenPosition=function(_,unit)
            if unit=='player' then
                if not c.noAnchor then return 480,320,1 end
                return
            end
            return 480+c.x,320+c.y,1
        end}
    function ConvertWorldToScreen(x,y)
        c.nativeCalls[#c.nativeCalls+1]={x=x,y=y}
        if c.failNative and math.abs(y-c.y-2.6)<1e-7 then return nil end
        return 480+x,320+y,1
    end
    S.Api.GetUiMetrics=function()return 960,640,1,960,640 end
    dofile('services/rs_screen_projection_v3.lua')
    function S.Services.ScreenProjectionV3:GetRangeMetricCalibration()
        return {worldUnitsPerMeter=1,projectionScale=1}
    end
    S.Layout={GetUiEnvironmentRevision=function()return c.environment,'test' end}
    function S.UI:CreateOverlayWindow()return {} end
    function S.UI:CreateLabel(_,id)return {id=id} end
    function S.UI:SetPickable()return true end
    function S.UI:SetColor()return true end
    function S.UI:EnsureVisible(widget,value)widget.visible=value;return true end
    function S.UI:EnsureAnchor(widget,parent,x,y)
        c.anchorCalls=c.anchorCalls+1
        if widget.id==c.rejectAnchor then return false,false,'test_anchor_rejected' end
        widget.parent,widget.x,widget.y=parent,x,y;return true
    end
    function S.UI:EnsureFontSize(widget,value)
        c.fontCalls=c.fontCalls+1
        if widget.id==c.rejectFont then return false,false,'test_font_rejected' end
        widget.font=value;return true,false
    end
    function S.UI:InvalidateNativeState(widget)widget.font=nil end
    dofile('features/shared/rs_feature_slice_factory.lua')
    dofile('features/combat/facing_indicator/rs_facing_indicator_feature.lua')
    local F=assert(S.Features.combat_facing_indicator)
    assert(F:Initialize());assert(F:Enable())
    if present then dofile('presentation/v3/widgets/rs_v3_facing_indicator.lua')
    else assert(F:AcquireConsumer('facing_hotpath_test')) end
    function c:Step()
        local task=assert(S.Scheduler.tasks[TASK])
        self.nativeCalls={}
        self.now=self.now+task.intervalMs
        assert(task.callback())
        return F.LastBatch
    end
    return c,F,S,(S.UIV3 or {}).FacingIndicatorV3,storage
end

Test('translated arcs retain every projected pixel with at most four anchor writes',function()
    local c,F,_,P=Boot(true)
    local function CheckFrame()
        for _,row in ipairs(F.Authority.rows) do
            for i,pt in ipairs(row.points) do
                local w=P.pools[row.key][i].root
                if w.visible then
                    local x,y=w.x,w.y
                    while w.parent do w=w.parent;x,y=x+(w.x or 0),y+(w.y or 0) end
                    assert(x==math.floor(pt.x+.5) and y==math.floor(pt.y+.5),'arc pixel mismatch')
                end
            end
        end
    end
    c.anchorCalls=0;c.x=c.x+13;c:Step();CheckFrame()
    assert(c.anchorCalls<=4,'anchor writes for two translated arcs: '..c.anchorCalls)
    c.angle=.62;c:Step();CheckFrame()
    c.rejectAnchor=P.pools.front[1].root.id;c.x=c.x-8;c:Step();CheckFrame()
    assert(not P.pools.front[1].root.visible and P.visiblePoints==17)
    c.rejectAnchor=nil;c:Step();CheckFrame();assert(P.visiblePoints==18)
end)

Test('packed facing frame keeps point flags, label anchors, and legacy drawing',function()
    local c,F,S,P=Boot(true)
    local legacy=F:GetRenderProjection()
    local packed=F:GetRenderProjection('packed')
    for index,row in ipairs(packed.rows) do
        local old=legacy.rows[index]
        assert(row.points==nil and row.labelPoint==nil and row.pointCount==9 and #row.pointXYV==27)
        assert(old.points[1].x==row.pointXYV[1] and old.points[1].visible==row.pointXYV[3] and old.pointXYV==nil)
        assert(old.labelPoint.x==row.labelX and old.labelPoint.visible==row.labelVisible)
    end
    packed.rows[1].pointXYV[1],packed.rows[1].labelX=-100,-100
    local fresh=F:GetRenderProjection('packed').rows[1]
    assert(fresh.pointXYV[1]==legacy.rows[1].points[1].x and fresh.labelX==legacy.rows[1].labelPoint.x)
    F.Authority.rows[1].points[1].visible=false
    F.Authority.rows[2].points[2].x=-100
    F.Authority.rows[2].labelPoint.visible=false
    assert(legacy.rows[1].points[1].visible and packed.rows[2].labelVisible)
    local getter,format=F.GetRenderProjection,nil
    function F:GetRenderProjection(request) format=request;return getter(self,request) end
    assert(P:Render() and format=='packed' and P.visiblePoints==16 and P.clippedPoints==3)
    assert(not P.pools.front[1].root.visible and not P.pools.back[2].root.visible and not P.labels.back.root.visible)
    local label=P.labels.front.root
    local point=F.Authority.rows[1].labelPoint
    assert(label.visible and label.x==math.floor(point.x-27+0.5) and label.y==math.floor(point.y-11+0.5))
    function F:GetRenderProjection() return getter(self) end
    assert(P:Render() and P.visiblePoints==16 and P.clippedPoints==3)
    assert(label.visible and label.x==math.floor(point.x-27+0.5) and label.y==math.floor(point.y-11+0.5))
end)
Test('a widget that refuses sibling anchors follows its absolute position instead',function()
    local c,F,S,P=Boot(true)
    local dot=P.pools.front[2].root
    local ensure,tries=S.UI.EnsureAnchor,0
    function S.UI:EnsureAnchor(w,parent,...)
        if w==dot and parent~=P.host then tries=tries+1;return false,false end
        return ensure(self,w,parent,...)
    end
    for i=1,4 do
        c.x,c.angle=c.x+13,c.angle+.5;c:Step()
        local pt=F.Authority.rows[1].points[2]
        assert(dot.visible and dot.parent==P.host and dot.x==math.floor(pt.x+.5) and dot.y==math.floor(pt.y+.5))
    end
    assert(tries==1)
end)
Test('steady frames avoid every font wrapper call and still follow target movement',function()
    local c,F,S,P=Boot(true)
    assert(S.Scheduler.tasks[TASK].intervalMs==16 and P.visiblePoints==18 and c.fontCalls==20)
    assert(F.State.angleOffset==-90)
    c.fontCalls=0
    local point=P.pools.front[1].root
    local previous=point.x
    for _=1,8 do c.x=c.x+2;c:Step() end
    print('COUNT steady_frames=8 font_wrappers='..c.fontCalls..' baseline_expected=160')
    assert(c.fontCalls==0 and point.x==previous+16 and P.visiblePoints==18)
    c.angle=math.pi/2;c:Step()
    local label=P.labels.front.root
    assert(label.x==math.floor(480+c.x+2.6-27+0.5) and label.y==320+c.y-11)
    assert(c.fontCalls==0,'following the new facing caused font revalidation')
    assert(F.Commands:SetValue('refreshMs',24));assert(S.Scheduler.tasks[TASK].intervalMs==24)
end)
Test('translation reprojects both sides while rotation rebuilds their shared arc once',function()
    local c,F=Boot(false)
    c:Step()
    local reads=0
    for i,direction in ipairs(F.Geometry.directions) do
        F.Geometry.directions[i]=setmetatable({},{__index=function(_,key) reads=reads+1;return direction[key] end})
    end
    local first=c.nativeCalls[1].x
    c.x=c.x+3;c:Step()
    assert(reads==0 and #c.nativeCalls==20 and math.abs(c.nativeCalls[1].x-first-3)<1e-9)
    c.angle=c.angle+.4;c:Step()
    assert(reads==17*4 and #c.nativeCalls==20)
    for i=1,10 do
        local front,back=c.nativeCalls[i],c.nativeCalls[i+10]
        assert(math.abs(front.x+back.x-2*c.x)<1e-9 and math.abs(front.y+back.y-2*c.y)<1e-9)
    end
end)
Test('an unmoving target keeps world geometry while camera projection stays live',function()
    local c,F=Boot(false)
    local writes=0
    for i,point in ipairs(F.Geometry.world) do
        F.Geometry.world[i]=setmetatable({},{__index=point,__newindex=function(_,k,v)
            writes=writes+1;point[k]=v
        end})
    end
    c.fov=1.1;c:Step()
    assert(writes==0 and #c.nativeCalls==20,'stationary world coordinate writes: '..writes)
    c.x=c.x+3;c:Step();assert(writes>0 and #c.nativeCalls==20)
end)
Test('font rejection retries the affected dot and an environment change revalidates all fonts',function()
    local c,F,_,P=Boot(true)
    local dot=P.pools.front[1].root
    c.rejectFont=dot.id
    assert(F.Commands:SetValue('pointSize',5))
    assert(not dot.visible and P.placementFailures==1)
    c.rejectFont=nil;c.fontCalls=0;c:Step()
    assert(c.fontCalls==1 and dot.visible and dot.font==25)
    c.environment=c.environment+1;c.fontCalls=0;c:Step()
    assert(c.fontCalls==20 and dot.visible and dot.font==25)
    c.rejectAnchor=dot.id;c.x=c.x+20;c:Step()
    assert(not dot.visible and P.placementFailures==1)
    c.rejectAnchor=nil;c.fontCalls=0;c:Step()
    assert(c.fontCalls==1 and dot.visible,'anchor failure retained the font acceptance')
end)
Test('presentation release revalidates retained labels on restart',function()
    local c,F,S,P=Boot(true)
    assert(F:Disable());assert(P:Reconcile())
    assert(S.Scheduler.tasks[TASK]==nil and P.visiblePoints==0)
    c.fontCalls=0
    assert(F:Enable());assert(P:Reconcile())
    assert(P.visiblePoints==18 and c.fontCalls==20)
    c.fontCalls=0;c:Step();assert(c.fontCalls==0)
end)
Test('failed label is probed first and healthy recovery validates this frame',function()
    local c,F=Boot(true);c.fontCalls=0
    c.failNative=true
    local first=c:Step();assert(first.nativeAttempts==20 and first.nativeFailureIndex==20)
    local repeatBatch=c:Step()
    print('COUNT repeated_camera_fallback native_attempts='..repeatBatch.nativeAttempts..' baseline_without_probe=20')
    assert(repeatBatch.nativeAttempts==1 and repeatBatch.rigidSource=='camera' and repeatBatch.calibrationStatus=='applied')
    assert(F.Authority.status=='ready' and F.Authority.rows[2].labelPoint.source=='easypull_camera')
    local beforeCameraX=F.Authority.rows[2].labelPoint.x
    c.fov=math.pi/3
    assert(c:Step().nativeAttempts==1 and F.Authority.rows[2].labelPoint.x>beforeCameraX)
    assert(c.fontCalls==0,'camera zoom caused font revalidation')
    c.noAnchor=true;c:Step();assert(F.Authority.status=='unavailable' and #F.Authority.rows==0)
    c.x=c.x+8;c.noAnchor=false;c.failNative=false
    local recovered=c:Step()
    assert(recovered.nativeAttempts==20 and recovered.rigidSource=='native' and recovered.nativeFailureIndex==nil)
    assert(math.abs(c.nativeCalls[1].y-c.y-2.6)<1e-7,'recovery did not probe current back label')
    assert(F.Authority.rows[2].labelPoint.x==480+c.x and F.Authority.rows[1].points[1].source=='native')
    c:Step();assert(math.abs(c.nativeCalls[1].y-c.y-2.6)>1e-7,'recovery retained native hint')
end)
Test('native probe hint is scoped to target, geometry, and demand',function()
    local c,F,S=Boot(false)
    c.failNative=true;c:Step();assert(c:Step().nativeAttempts==1)
    c.targetId=c.targetId+1
    assert(c:Step().nativeAttempts==20,'new target reused the old probe')
    assert(c:Step().nativeAttempts==1)
    local id=c.targetId;c.targetId=nil;c:Step();c.targetId=id
    assert(c:Step().nativeAttempts==20,'target reacquire reused the old probe')
    F.State.arcDegrees=100
    assert(c:Step().nativeAttempts==20,'new geometry reused the old probe')
    c.nativeCalls={};S.Events:Dispatch('TARGET_CHANGED')
    assert(#c.nativeCalls==20,'target identity edge reused the previous batch hint')
    assert(F:ReleaseConsumer('facing_hotpath_test') and not S.Scheduler.tasks[TASK])
    c.nativeCalls={};assert(F:AcquireConsumer('facing_hotpath_test'))
    assert(#c.nativeCalls==20,'new demand reused the old probe')
end)
Test('zoom selects the current density and every retained dot and label matches direct projection',function()
    local c,F,S,P=Boot(true)
    local zoom=1
    function ConvertWorldToScreen(x,y)
        c.nativeCalls[#c.nativeCalls+1]={x=x,y=y}
        return 480+(x-c.x)*zoom,320+(y-c.y)*zoom,1
    end
    F.State.arcDegrees,F.State.radius,F.State.pointSize=160,4,6
    for _,k in ipairs({1,80,1,65,1}) do
        zoom=k;c.x,c.angle=c.x+7,c.angle+.6
        local batch=c:Step()
        local sparse=k==1
        assert(batch.total==(sparse and 20 or 36) and #c.nativeCalls==batch.total)
        for side,row in ipairs(F.Authority.rows) do
            assert(#row.points==(sparse and 9 or 17))
            for i,p in ipairs(row.points) do
                local phi=c.angle-math.pi/2+(side-1)*math.pi + math.rad(160*((i-1)/(#row.points-1)-.5))
                assert(math.abs(p.x-480-4*zoom*math.cos(phi))<1e-8 and math.abs(p.y-320-4*zoom*math.sin(phi))<1e-8)
            end
            local phi=c.angle-math.pi/2+(side-1)*math.pi
            assert(math.abs(row.labelPoint.x-480-5.2*zoom*math.cos(phi))<1e-8)
            assert(math.abs(row.labelPoint.y-320-5.2*zoom*math.sin(phi))<1e-8)
            for i=#row.points+1,#P.pools[row.key] do assert(not P.pools[row.key][i].root.visible) end
        end
    end
    assert(F.Commands:SetSideEnabled('front',false));c:Step()
    assert(#c.nativeCalls==18 and #F.Authority.rows==1 and F.Authority.rows[1].key=='back' and #F.Authority.rows[1].points==17)
    for _,dot in ipairs(P.pools.front) do assert(not dot.root.visible) end
end)
Test('partial native refinement uses one camera for the whole frame and discards a switched target',function()
    local c,F,S,P=Boot(true)
    local calls,switch=0,false
    function ConvertWorldToScreen(x,y)
        calls=calls+1
        if switch and calls==3 then c.targetId=c.targetId+1 end
        if calls==25 then return nil end
        return 480+(x-c.x)*100,320+(y-c.y)*100,1
    end
    assert(c:Step().rigidSource=='camera' and calls==25)
    for _,row in ipairs(F.Authority.rows) do
        for _,pt in ipairs(row.points) do assert(pt.source=='easypull_camera') end
        assert(row.labelPoint.source=='easypull_camera')
    end
    calls,switch=0,true;S.Events:Dispatch('TARGET_CHANGED')
    assert(F.Authority.status=='empty' and P.visiblePoints==0)
    c.targetId=nil;calls=0;S.Events:Dispatch('TARGET_CHANGED')
    assert(calls==0 and P.visiblePoints==0)
end)
Test('camera density uses calibrated spacing and viewport on this tick',function()
    local c,F,S=Boot(true)
    F.State.radius,F.State.arcDegrees,F.State.pointSize=4,160,6
    local svc=S.Services.ScreenProjectionV3
    local scale=1
    function svc:GetRangeMetricCalibration() return {worldUnitsPerMeter=1,projectionScale=scale} end
    function ConvertWorldToScreen()return nil end
    function svc:_ProjectWithEasyPullCameraFrame(_,x,y)return 1480+4*x,320+4*y,10 end
    local function Check(expected)
        local batch=c:Step()
        assert(batch.calibrationStatus=='applied' and batch.total==expected and batch.camera==expected)
        assert(#F.Authority.rows[1].points==expected/2-1)
    end
    c.x,c.y=0,0
    Check(20)
    scale=3;Check(36)
    scale=1;c.x=-119;Check(32)
    c.x=0;Check(20)
end)
Test('a failing detail sample is retried first and clears after native recovery',function()
    local c,F,S=Boot(false)
    local svc=S.Services.ScreenProjectionV3
    function svc:_ProjectWithEasyPullCameraFrame(_,x,y)return 480+100*x,320+100*y,10 end
    local badX,badY,fail,calls=nil,nil,true,0
    function ConvertWorldToScreen(x,y)
        calls=calls+1
        if calls==25 and not badX then badX,badY=x,y end
        if fail and badX==x and badY==y then return nil end
        return 480+(x-c.x)*100,320+(y-c.y)*100,1
    end
    assert(c:Step().nativeFailureIndex==25 and calls==25)
    calls=0;assert(c:Step().rigidSource=='camera' and calls==1)
    function svc:_ProjectWithEasyPullCameraFrame(_,x,y)return 480+x,320+y,10 end
    calls=0;assert(c:Step().total==20 and calls==1)
    calls=0;assert(c:Step().total==20 and calls==1)
    fail=false;calls=0;assert(c:Step().rigidSource=='native' and calls==36)
    assert(F.Geometry.nativeProbeIndex==nil)
end)
Test('each gap, screen edge and missing endpoint refines only its adjacent segments',function()
    for _,mode in ipairs({'native','camera'}) do
        local c,F,S,P=Boot(true)
        local gapAfter,edgeAt,missingAt,reads
        local function Project(x,y)
            for idx,w in ipairs(F.Geometry.sampleOrder) do if w.x==x and w.y==y then
                reads[idx]=(reads[idx] or 0)+1
                if idx==missingAt then return nil end
                if idx<=9 then return (gapAfter and idx>gapAfter) and 340 or 320,280,1 end
                if idx>=11 and idx<=19 then return idx==edgeAt and 7 or 10,310,1 end
                return 230+idx,300+idx,1
            end end
            return 480,320,1 -- 玩家校准锚点
        end
        function ConvertWorldToScreen(x,y) if mode=='native' then return Project(x,y) end end
        function S.Services.ScreenProjectionV3:_ProjectWithEasyPullCameraFrame(_,x,y) return Project(x,y) end
        local function Check(gap,edge,missing,front,back,selected)
            gapAfter,edgeAt,missingAt,reads=gap,edge,missing,{}
            local batch=c:Step()
            assert(batch.rigidSource==mode and batch.total==20+#selected)
            assert(#F.Authority.rows[1].points==front and #F.Authority.rows[2].points==back)
            local expected={}
            for _,idx in ipairs(selected) do expected[idx]=true end
            for idx=1,36 do assert(reads[idx]==((idx<=20 or expected[idx]) and 1 or nil),'unexpected sample '..idx) end
            for side,row in ipairs(F.Authority.rows) do
                local n=0
                for a=1,17 do
                    local idx=F.Geometry.denseIndices[(side-1)*18+a]
                    if idx<=20 or expected[idx] then
                        n=n+1
                        local pt=row.points[n]
                        assert(pt.visible==(idx~=missing))
                        if idx>20 then assert(pt.x==230+idx and pt.y==300+idx,'wrong segment order') end
                    end
                end
                local pool=P.pools[row.key]
                for i=n+1,#pool do assert(not pool[i].root.visible,'retired point remained visible') end
            end
        end
        Check(3,nil,nil,10,9,{23})
        Check(nil,16,nil,9,11,{33,34})
        Check(7,11,nil,10,10,{27,29})
        Check(1,nil,nil,10,9,{21})
        if mode=='camera' then Check(nil,nil,4,11,9,{23,24}) end
        Check(nil,nil,nil,9,9,{})
    end
end)
Test('a recovered optional probe is excluded when this frame selects other segments',function()
    local c,F=Boot(true)
    local fail,coarse,calls=true,false,0
    function ConvertWorldToScreen(x,y)
        calls=calls+1
        for idx,w in ipairs(F.Geometry.sampleOrder) do if w.x==x and w.y==y then
            if idx==25 and fail then return nil end
            if coarse then return 300+(idx==19 and 16 or 0),310,idx==25 and 400 or 1 end
            return 480+100*(x-c.x),320+100*(y-c.y),1
        end end
    end
    assert(c:Step().nativeFailureIndex==25)
    fail,coarse,calls=false,true,0
    local batch=c:Step()
    assert(batch.rigidSource=='native' and batch.total==21 and batch.native==21 and calls==22)
    assert(batch.depthMax==1 and #F.Authority.rows[1].points==9 and #F.Authority.rows[2].points==10)
    calls=0;c:Step();assert(calls==21)
end)
Test('back caption can reappear and follow when the entire arc is outside the viewport',function()
    local c,F,_,P=Boot(true)
    F.State.showFront=false
    local labelX,labelY=470,310
    function ConvertWorldToScreen(x,y)
        local label=F.Geometry.world[18]
        if label and x==label.x and y==label.y then return labelX,labelY,1 end
        return -20,-20,1
    end
    c:Step()
    assert(P.visiblePoints==0 and P.labels.back.root.visible and P.host.visible,'visible back caption lost its host')
    labelX=-50;c:Step();assert(not P.host.visible)
    labelX=600;c.targetId=25;c.x=c.x+3;c:Step()
    assert(P.host.visible and P.labels.back.root.x==labelX-27 and not P.labels.front.root.visible)
    c.targetId=0;c:Step();assert(not P.host.visible)
end)

Test('a frame with only a visible back label survives projection and presentation',function()
    local c,F,S,P=Boot(true)
    F.State.showFront=false
    function S.Services.ScreenProjectionV3:ProjectWorldBatch(points)
        local projected={}
        for i=1,#points-1 do projected[i]={visible=false} end
        projected[#points]={visible=true,x=230,y=170}
        return projected,'native',{rigidSource='native'}
    end
    c:Step()
    assert(F.Authority.status=='ready' and F.Authority.rows[1].key=='back','visible label discarded by feature')
    assert(P.host.visible and P.visiblePoints==0 and P.labels.back.root.visible)
end)
Test('a failed front widget on first draw leaves the back arc and caption available',function()
    local c,F,S=Boot(false)
    local create=S.UI.CreateLabel
    function S.UI:CreateLabel(parent,id,...)
        if id=='v3_facing_front_1' or id=='v3_facing_front_label' then return nil,'front widget unavailable' end
        return create(self,parent,id,...)
    end
    dofile('presentation/v3/widgets/rs_v3_facing_indicator.lua')
    local P=S.UIV3.FacingIndicatorV3
    c:Step()
    assert(P.host.visible and P.visiblePoints==9 and P.labels.back.root.visible,'front failure hid healthy back side')
    S.UI.CreateLabel=create;c:Step()
    assert(P.visiblePoints==18 and P.labels.front.root.visible and P.labels.back.root.visible)
end)
Test('fresh load respects back-only settings and draws the first selected target',function()
    local _,F,suite,_,storage=Boot(true)
    for key,value in pairs({radius=4,arcDegrees=160,pointSize=6,angleOffset=-90,refreshMs=12,opacity=1}) do
        assert(F.Commands:SetValue(key,value))
    end
    assert(F.Commands:SetSideEnabled('front',false))
    assert(suite.Persistence:Flush() and storage.writes>0)
    local c,reloaded,S,P=Boot(true,storage.disk)
    assert(not reloaded.State.showFront and reloaded.State.showBack and reloaded.State.angleOffset==-90)
    assert(S.Scheduler.tasks[TASK].intervalMs==12)
    c.targetId=0;c:Step()
    assert(not P.host.visible)
    c.targetId=42;c.angle=1.5;c:Step()
    assert(P.host.visible and P.visiblePoints==17 and P.visibleLabels==1)
    assert(P.labels.back.root.visible and not P.labels.front)
    assert(reloaded.Commands:SetSideEnabled('front',true))
    assert(P.host.visible and P.visibleLabels==2 and P.labels.front.root.visible)
end)
print('FACING_HOTPATH_RESULT passed='..passed..' failed='..failed)
assert(failed==0,'facing hotpath regressions')
