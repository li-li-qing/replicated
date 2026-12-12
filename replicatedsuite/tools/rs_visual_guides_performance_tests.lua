-- 战斗视觉引导性能契约：真实 Feature/Service/Presenter；仅 Native/UI/时钟由宿主替换。
-- 不进 toc，不访问 UDF。操作计数检查每行样式解析，不把离线耗时当成 RU 帧率。
local passed,failed=0,0
local function Test(name,fn)
    local ok,err=xpcall(fn,debug.traceback)
    if ok then passed=passed+1;print('PASS visual-guides-performance '..name)
    else failed=failed+1;print('FAIL visual-guides-performance '..name..': '..tostring(err))end
end
local H=dofile('tools/rs_udf_numeric_test_host.lua')
local function Boot()
    local c={width=2559,height=1439,originX=0,originY=0,uiScale=1,revision=1,now=0,
        failAnchor=false,failShow=false,failFont=false,anchors=0,fonts=0,shows=0,reads=0,created=0,
        screen={player={300,400,1},target={900,600,1}},world={player={0,10,0},target={10,10,0}}}
    X2Unit={GetUnitScreenPosition=function(_,token)c.reads=c.reads+1;local p=c.screen[token];if p then return p[1],p[2],p[3]end end,
        GetUnitWorldPositionByTarget=function(_,token)c.reads=c.reads+1;local p=c.world[token];if p then return p[1],p[2],p[3]end end}
    UIParent={GetScreenWidth=function()return c.width end,GetScreenHeight=function()return c.height end,
        GetViewCameraPos=function()return{x=0,y=0,z=0}end,GetViewCameraDir=function()return{x=0,y=1,z=0}end,
        GetViewCameraFov=function()return 1.57 end}
    ConvertWorldToScreen=function(x,y,z)return 500+x,400+y,1 end
    local S,_,disk=H.Boot()
    S.NowMs=function()return c.now end
    S.FeatureRuntime.IsEnabled=function(_,id)return S.Features[id]and S.Features[id].enabled==true end
    S.Scheduler={tasks={},AddHighFrequencyTask=function(self,id,ms,fn)self.tasks[id]={ms=ms,fn=fn};return true end,
        RemoveTask=function(self,id)self.tasks[id]=nil;return true end,SetTaskModule=function()return true end}
    S.Layout={GetContext=function()return{screenWidth=c.width,screenHeight=c.height,logicalWidth=c.width/c.uiScale,
        logicalHeight=c.height/c.uiScale,uiScale=c.uiScale,addonScale=1.7}end,
        GetUiParentLocalOrigin=function()return c.originX,c.originY,true end,
        GetUiEnvironmentRevision=function()return c.revision,'test' end}
    local UI=S.UI
    UI.NativeStateCache={}
    UI.CreateOverlayWindow=function()c.created=c.created+1;return{visible=false}end
    UI.CreateLabel=function()c.created=c.created+1;local w={visible=false};UI.NativeStateCache[w]={fontSize=15};return w end
    UI.EnsureVisible=function(_,w,v)
        c.shows=c.shows+1
        if not w or(c.failShow and v)then return false,false,'rejected'end
        local changed=w.visible~=v;w.visible=v;return true,changed
    end
    UI.SetVisible=function(self,w,v)local accepted,changed=self:EnsureVisible(w,v);return accepted and changed end
    UI.EnsureAnchor=function(_,w,parent,x,y)
        c.anchors=c.anchors+1;if c.failAnchor then return false,false,'rejected'end
        local changed=w.parent~=parent or w.x~=x or w.y~=y;w.parent,w.x,w.y=parent,x,y;return true,changed
    end
    UI.SetAnchor=function(self,...)local accepted=self:EnsureAnchor(...);return accepted end
    UI.SetFontSize=function(_,w,size)
        c.fonts=c.fonts+1;if c.failFont then return false end
        UI.NativeStateCache[w]=UI.NativeStateCache[w]or{};UI.NativeStateCache[w].fontSize=size;w.fontSize=size;return true
    end
    UI.SetColor=function(_,w,r,g,b,a)w.color={r,g,b,a};return true end
    UI.NativeVisibleReadback=function(_,w)return w and w.visible or false,w~=nil end
    UI.InvalidateNativeState=function(_,w)UI.NativeStateCache[w]=nil end
    dofile('services/rs_screen_projection_v3.lua')
    dofile('features/shared/rs_feature_slice_factory.lua')
    dofile('features/shared/rs_shared_bounds.lua')
    dofile('features/combat/unit_lines/rs_unit_lines_feature.lua')
    dofile('features/combat/range_assist/rs_range_assist_feature.lua')
    dofile('presentation/v3/widgets/rs_v3_combat_visual_guides.lua')
    return S,S.UIV3.CombatVisualGuidesV3,S.Features.combat_unit_lines,S.Features.combat_range_assist,c,disk
end
local function UnitRows(F,count)
    F.Authority.status='ready';F.Authority.rows={};F.State.opacity=0.37;F.State.refreshMs=16
    for i,key in ipairs({'target','targettarget','focus','focustarget'})do
        F.State.pairPoints[key]=count or 160;F.State.pairSizes[key]=7
        F.Authority.rows[i]={key='unit_line:'..key,pairKey=key,x1=40,y1=100*i,x2=1200,y2=100*i+20}
    end
end
local function RangeRows(F,count)
    F.Authority.status='ready';F.Authority.rows={};F.State.circles={}
    for i=1,3 do
        F.State.circles[i]={id=i,enabled=true}
        local points={};for j=1,count or 64 do points[j]={x=300+j*2,y=150*i+j}end
        F.Authority.rows[i]={key='self_radius_'..i,circleKey='circle_'..i,points=points,
            pointSize=7,opacity=0.37,color={0.2,0.82,1}}
    end
end
local function Warm(P,kind)
    assert(P:EnsureHost(kind));P[kind=='unit'and'unitHeld'or'rangeHeld']=true
    for i=1,20 do
        if kind=='unit'then assert(P:RenderUnit())else assert(P:RenderRange())end
    end
end
local function CountStyle(fn)
    local min,number=math.min,tonumber
    local sizes,opacity=0,0
    math.min=function(a,b,...)if a==24 and b==7 then sizes=sizes+1 end;return min(a,b,...)end
    tonumber=function(value,...)if value==0.37 then opacity=opacity+1 end;return number(value,...)end
    local ok,err=pcall(fn);math.min,tonumber=min,number;assert(ok,err)
    return sizes,opacity
end
local function NumericStrings(fn)
    local original=tostring;local calls=0
    tostring=function(value)if type(value)=='number'then calls=calls+1 end;return original(value)end
    local ok,err=pcall(fn);tostring=original;assert(ok,err);return calls
end
local function WorldPoint(w)
    local x,y=0,0
    while w do x,y=x+(w.x or 0),y+(w.y or 0);w=w.parent end
    return x,y
end
local function ReferenceUnique(P,c)
    assert(c.originX==0 and c.originY==0)
    local seen,n={},0
    for _,pool in pairs(P.unitPools)do for _,dot in ipairs(pool)do if dot.root.visible then
        local x,y=WorldPoint(dot.root)
        local key=tostring(x)..','..tostring(y)
        if not seen[key]then seen[key]=true;n=n+1 end
    end end end
    return n
end
Test('moving four lines updates four anchors and preserves every sampled pixel',function()
    local _,P,U,_,c=Boot();UnitRows(U,48);Warm(P,'unit')
    local anchors=c.anchors
    for _,row in ipairs(U.Authority.rows) do row.x1,row.x2=row.x1+7,row.x2+7 end
    assert(P:RenderUnit())
    for _,row in ipairs(U.Authority.rows) do
        local pool=P.unitPools[row.pairKey]
        for i=1,pool.activeCount do
            local t=(i-1)/(pool.activeCount-1)
            local x,y=WorldPoint(pool[i].root)
            assert(x==math.floor(row.x1+(row.x2-row.x1)*t+.5) and y==math.floor(row.y1+(row.y2-row.y1)*t+.5))
        end
    end
    assert(c.anchors-anchors==4,'anchor calls for four translated lines: '..(c.anchors-anchors))
end)
Test('unit style parsing scales with four rows instead of 640 dots',function()
    local S,P,U=Boot();UnitRows(U);Warm(P,'unit')
    local size,alpha=CountStyle(function()assert(P:RenderUnit())end)
    assert(size<=8 and alpha<=4,'per-dot style parsing size='..size..' opacity='..alpha)
    assert(P.lastUnitSampling.visibleDots==640)
end)
Test('settled retired unit dots are not visited when one or no lines are visible',function()
    local S,P,U=Boot();UnitRows(U);Warm(P,'unit')
    local visits=0
    local cache=S.UI.NativeStateCache
    S.UI.NativeStateCache=setmetatable({},{__index=function(_,widget)
        visits=visits+1;return cache[widget]
    end})
    assert(P:RenderUnit() and visits==640)
    local row=U.Authority.rows[1]
    local first=P.unitPools.target[1].root
    local x=first.x
    U.Authority.rows={row}
    row.x1,row.x2=row.x1+7,row.x2+7
    assert(P:RenderUnit() and first.x==x+7 and P.lastUnitSampling.visibilityWrites==480)
    visits=0
    assert(P:RenderUnit() and P.lastUnitSampling.visibleDots==160)
    assert(visits==160,'one settled line still visited '..visits..' dots')
    U.Authority.rows={}
    assert(P:RenderUnit() and not P.unitHost.visible)
    visits=0
    assert(P:RenderUnit() and visits==0,'empty frame still visited '..visits..' dots')
end)
Test('unit line keeps its other dots aligned when its first anchor fails then recovers',function()
    local S,P,U=Boot();UnitRows(U,24);Warm(P,'unit')
    local pool=P.unitPools.target
    local row=U.Authority.rows[1]
    local anchor,refused=S.UI.EnsureAnchor,true
    function S.UI:EnsureAnchor(widget,...)
        if widget==pool[1].root and refused then return false,false end
        return anchor(self,widget,...)
    end
    row.x1,row.x2=row.x1+12,row.x2+19
    for pass=1,2 do
        assert(P:RenderUnit() and pool[1].root.visible==(pass==2))
        for i=2,pool.activeCount do
            local x,y=WorldPoint(pool[i].root)
            local t=(i-1)/(pool.activeCount-1)
            assert(pool[i].root.visible and x==math.floor(row.x1+(row.x2-row.x1)*t+.5) and y==math.floor(row.y1+(row.y2-row.y1)*t+.5))
        end
        refused=false
    end
end)
Test('a refused unit retirement retries without delaying current endpoint placement',function()
    for _,refusal in ipairs({'rejected','still_visible'}) do
        local S,P,U=Boot();UnitRows(U);Warm(P,'unit')
        local retired=P.unitPools.targettarget[1].root
        local hide,tries,blocked=S.UI.EnsureVisible,0,true
        function S.UI:EnsureVisible(widget,visible,...)
            if widget==retired and not visible then
                tries=tries+1
                if blocked then
                    if refusal=='still_visible' then return true,true end
                    return false,false,'rejected'
                end
            end
            return hide(self,widget,visible,...)
        end
        local row=U.Authority.rows[1]
        U.Authority.rows={row}
        local live=P.unitPools.target[1].root
        local x=live.x
        row.x1,row.x2=row.x1+7,row.x2+7
        assert(P:RenderUnit() and live.x==x+7)
        assert(retired.visible and not P.unitHost.visible and tries==1 and P.lastUnitSampling.visibleDots==0)
        blocked=false
        assert(P:RenderUnit() and not retired.visible and P.unitHost.visible and tries==2)
        assert(P.lastUnitSampling.visibleDots==160)
        assert(P:RenderUnit() and tries==2)
    end
end)
Test('unit dot can keep tracking on the host when its relative anchor is rejected',function()
    local S,P,U=Boot();UnitRows(U,160);Warm(P,'unit')
    local row,dot=U.Authority.rows[1],P.unitPools.target[160].root
    local anchor,tries=S.UI.EnsureAnchor,0
    function S.UI:EnsureAnchor(widget,parent,...)
        if widget==dot and parent~=P.unitHost then tries=tries+1;return false,false end
        return anchor(self,widget,parent,...)
    end
    for i=1,4 do
        row.x2=row.x2-3
        assert(P:RenderUnit() and dot.visible and dot.parent==P.unitHost and dot.x==row.x2 and dot.y==row.y2)
    end
    assert(tries==1)
end)
Test('UI environment revalidates hidden unit dots and disabled cleanup settles without sampling',function()
    local S,P,U,R,c=Boot();UnitRows(U);Warm(P,'unit')
    local retired=P.unitPools.targettarget[1].root
    U.Authority.rows={U.Authority.rows[1]}
    assert(P:RenderUnit() and not retired.visible)
    local hide,tries,blocked=S.UI.EnsureVisible,0,true
    function S.UI:EnsureVisible(widget,visible,...)
        if widget==retired and not visible then
            tries=tries+1
            if blocked then return false,false,'rejected' end
        end
        return hide(self,widget,visible,...)
    end
    retired.visible=true;c.revision=c.revision+1
    assert(P:RenderUnit() and retired.visible and not P.unitHost.visible and tries==1)
    assert(P:ReconcileOne(U,'combat_unit_lines',P.unitToken,'unitHeld','unit'))
    assert(not P.unitHeld and retired.visible and tries==2)
    local reads=c.reads
    blocked=false;P:ConvergeTick()
    assert(not retired.visible and not P.unitHost.visible and tries==3 and c.reads==reads)
    P:ConvergeTick();assert(tries==3 and c.reads==reads)
end)
Test('range style parsing scales with three rows instead of 192 dots',function()
    local S,P,U,R=Boot();RangeRows(R);Warm(P,'range')
    local size,alpha=CountStyle(function()assert(P:RenderRange())end)
    assert(size<=3 and alpha<=3,'per-dot style parsing size='..size..' opacity='..alpha)
    assert(P.lastRangeSampling.points==192)
end)
Test('fully visible packed rings draw without a second coordinate copy',function()
    local _,P,_,R=Boot();RangeRows(R,48);Warm(P,'range')
    local function Render()
        local writes=0
        P.rangePointBuffer=setmetatable({}, {__newindex=function(t,k,v)
            writes=writes+1;rawset(t,k,v)
        end})
        assert(P:RenderRange());return writes
    end
    local visible=Render()
    R.Authority.rows[2].points[46].x=-5
    local clipped=Render()
    print(('RANGE_SCRATCH all_visible_writes=%d clipped_writes=%d'):format(visible,clipped))
    assert(visible==0 and clipped<=47*2)
    assert(P.lastRangeSampling.points==143 and P.lastRangeSampling.offscreenPoints==1)
end)
Test('range packed render snapshot is detached and draws exactly like the legacy snapshot',function()
    local S,P,U,R,c=Boot();RangeRows(R)
    local legacy=R:GetRenderProjection()
    local packed=R:GetRenderProjection('packed')
    assert(legacy.rows[1].points[1].x==302 and legacy.rows[1].pointXY==nil)
    for _,row in ipairs(packed.rows) do
        assert(row.pointCount==64 and #row.pointXY==128 and row.points==nil)
        for _,value in ipairs(row.pointXY) do assert(type(value)=='number') end
    end
    packed.rows[1].pointXY[1]=1000
    assert(R.Authority.rows[1].points[1].x==302 and R:GetRenderProjection('packed').rows[1].pointXY[1]==302)
    R.Authority.rows[1].points[1].x=-1
    R.Authority.rows[1].points[2].x=0/0
    assert(legacy.rows[1].points[1].x==302 and packed.rows[1].pointXY[3]==304)
    local getter,format=R.GetRenderProjection,nil
    function R:GetRenderProjection(request) format=request;return getter(self,request) end
    Warm(P,'range')
    assert(format=='packed' and P.lastRangeSampling.points==190)
    local sample=P.lastRangeSampling
    assert(sample.invalidPoints==1 and sample.offscreenPoints==1 and sample.first=='306,153')
    local pool=P.rangePools.circle_1
    local function CheckVisibleArc()
        assert(#pool==62)
        for i,dot in ipairs(pool) do
            local x,y=WorldPoint(dot.root)
            assert(dot.root.visible and x==300+(i+2)*2 and y==150+i+2)
        end
    end
    CheckVisibleArc()
    function R:GetRenderProjection() return getter(self) end -- 旧宿主忽略额外参数。
    assert(P:RenderRange())
    for _,key in ipairs({'points','invalidPoints','offscreenPoints','first','status','requestedPoints'}) do
        assert(sample[key]==P.lastRangeSampling[key])
    end
    CheckVisibleArc()
end)
Test('range resolves the current host origin once per render batch',function()
    local S,P,U,R,c=Boot()
    RangeRows(R);Warm(P,'range')
    c.originX,c.originY=17.375,19.625
    local number,conversions=tonumber,0
    tonumber=function(value,...)
        if value==c.originX or value==c.originY then conversions=conversions+1 end
        return number(value,...)
    end
    local ok,rendered=pcall(P.RenderRange,P);tonumber=number
    assert(ok and rendered)
    assert(conversions<=8,'host origin conversions per frame='..conversions)
    for k,row in ipairs(R.Authority.rows) do
        for i,point in ipairs(row.points) do
            local root=P.rangePools['circle_'..k][i].root
            local x,y=WorldPoint(root)
            assert(root.visible and x==math.floor(point.x-c.originX+0.5) and y==math.floor(point.y-c.originY+0.5))
        end
    end
end)
Test('only visible arcs allocate dots and rotating the camera restores every current point immediately',function()
    local S,P,U,R,c=Boot()
    RangeRows(R)
    assert(P:EnsureHost('range'));P.rangeHeld=true
    local createdBefore=c.created
    local function Frame(offset,visible)
        for k,row in ipairs(R.Authority.rows) do
            for i,point in ipairs(row.points) do point.x=i<=visible and offset+i or -10;point.y=120*k+i end
        end
        assert(P:RenderRange())
        local sample=P.lastRangeSampling
        assert(sample.points==3*visible and sample.requestedPoints==192 and sample.offscreenPoints==192-3*visible)
        assert(sample.status=='ready' and sample.lastError==nil)
        for k=1,3 do
            local seen=0
            for _,dot in ipairs(P.rangePools['circle_'..k] or {}) do
                if dot.root.visible then
                    seen=seen+1
                    local x,y=WorldPoint(dot.root)
                    assert(x==offset+seen and y==120*k+seen,'arc lagged or changed shape')
                end
            end
            assert(seen==visible)
        end
    end
    Frame(100,0);local empty=c.created-createdBefore
    Frame(110,8);local partial=c.created-createdBefore
    print('RANGE_CLIPPED total=192 offscreenCreated='..empty..' visible24Created='..partial)
    assert(empty==0 and partial==24,'allocated controls for clipped points')
    Frame(120,64);assert(c.created-createdBefore==192)
    Frame(200,0);Frame(210,1);Frame(220,64);assert(c.created-createdBefore==192)
end)
Test('moving a visible range circle updates anchors without rechecking each dot for show',function()
    local S,P,U,R,c=Boot();RangeRows(R);Warm(P,'range')
    local setter,shows,anchors=P.SetDotVisible,0,c.anchors
    function P:SetDotVisible(dot,visible)
        if visible then shows=shows+1 end
        return setter(self,dot,visible)
    end
    for _,row in ipairs(R.Authority.rows) do
        for _,point in ipairs(row.points) do point.x=point.x+10 end
    end
    assert(P:RenderRange() and P.lastRangeSampling.points==192)
    assert(c.anchors-anchors==3 and shows==0,'expected one anchor per translated circle and no Show calls')
    for k,row in ipairs(R.Authority.rows) do
        for i,dot in ipairs(P.rangePools['circle_'..k]) do
            local x,y=WorldPoint(dot.root)
            assert(x==row.points[i].x and y==row.points[i].y)
        end
    end
end)
Test('a rejected circle anchor leaves every other point at its current projected location',function()
    local S,P,_,R=Boot();RangeRows(R,5);Warm(P,'range')
    local pool=P.rangePools.circle_1
    local ensure=S.UI.EnsureAnchor
    local refuseFirst,attempts=true,0
    function S.UI:EnsureAnchor(widget,parent,...)
        if widget==pool[1].root and refuseFirst then return false,false end
        if widget==pool[2].root and parent==pool[1].root then attempts=attempts+1;return false,false end
        return ensure(self,widget,parent,...)
    end
    for step=1,4 do
        for i,point in ipairs(R.Authority.rows[1].points) do point.x=point.x+i;point.y=point.y-step end
        assert(P:RenderRange() and P.rangeHost.visible)
        for i,dot in ipairs(pool) do
            assert(dot.root.visible==(i>1 or not refuseFirst))
            if dot.root.visible then
                local x,y=WorldPoint(dot.root);local point=R.Authority.rows[1].points[i]
                assert(x==point.x and y==point.y)
            end
        end
        refuseFirst=false
    end
    assert(attempts==1 and pool[2].root.parent==P.rangeHost)
end)
Test('first visible arc uses its actual host origin and clipped frames skip the origin read',function()
    local S,P,U,R,c=Boot();RangeRows(R,3)
    P.rangeHeld=true
    local originReads=0
    function S.Layout:GetUiParentLocalOrigin(host)
        originReads=originReads+1
        if not host then return nil,nil,false end
        return 15,30,true
    end
    for _,row in ipairs(R.Authority.rows) do for _,point in ipairs(row.points) do point.x=-1 end end
    assert(P:RenderRange() and originReads==0 and not P.rangeHost)
    local point=R.Authority.rows[1].points[1]
    point.x=60
    assert(P:RenderRange() and originReads==1 and P.lastRangeSampling.points==1)
    local root=P.rangePools.circle_1[1].root
    assert(root.x==45 and root.y==point.y-30 and root.visible)
    point.x=-1
    assert(P:RenderRange() and originReads==1 and not P.rangeHost.visible)
end)
Test('clipped dot with a rejected hide is isolated until its hide succeeds',function()
    local S,P,U,R,c=Boot();RangeRows(R);Warm(P,'range')
    local retired=P.rangePools.circle_1[64].root
    local setter,blocked=S.UI.EnsureVisible,true
    function S.UI:EnsureVisible(widget,visible,...)
        if widget==retired and not visible and blocked then return false,false,'rejected' end
        return setter(self,widget,visible,...)
    end
    R.Authority.rows[1].points[1].x=-1
    assert(P:RenderRange() and P.lastRangeSampling.lastError=='range_retired_hide_pending' and not P.rangeHost.visible)
    blocked=false
    R.Authority.rows[1].points[1].x=305
    local created=c.created
    assert(P:RenderRange() and P.rangeHost.visible and P.lastRangeSampling.points==192 and c.created==created)
    assert(P.rangePools.circle_1[1].root.x==305 and not next(P.rangePendingHides))
end)
Test('successive circle identities reuse the same native dots without visiting retired pools',function()
    local S,P,U,R,c=Boot();RangeRows(R)
    R.State.circles[2],R.State.circles[3],R.Authority.rows[2],R.Authority.rows[3]=nil,nil,nil,nil
    local create,ids=S.UI.CreateLabel,{}
    function S.UI:CreateLabel(parent,id,...)
        assert(not ids[id],'duplicate Native label identity '..id)
        ids[id]=true
        return create(self,parent,id,...)
    end
    Warm(P,'range')
    local initial=c.created
    local row=R.Authority.rows[1]
    for id=2,32 do
        row.key,row.circleKey='self_radius_'..id,'circle_'..id
        R.State.circles[1].id=id
        assert(P:RenderRange() and P.lastRangeSampling.points==64)
    end
    local active=assert(P.rangePools.circle_32)
    assert(#active==64 and P.rangePool==active and P:Describe().rangeDots==64)
    local visits,visible=0,P.SetDotVisible
    function P:SetDotVisible(...) visits=visits+1;return visible(self,...) end
    assert(P:RenderRange() and P.lastRangeSampling.points==64)
    assert(c.created==initial and visits==0,'unexpected visibility checks or widget growth: '..visits..'/'..c.created)
end)
Test('same-frame replacement and density redistribution still render all 192 range dots',function()
    local S,P,U,R,c=Boot();RangeRows(R)
    Warm(P,'range')
    local initial=c.created
    local a,b,d=unpack(R.Authority.rows)
    a.key,a.circleKey='new_radius','circle_4'
    R.State.circles[1].id=4
    for i=65,96 do a.points[i]={x=300+i*2,y=150+i} end
    for i=64,33,-1 do b.points[i]=nil end
    a.color,a.pointSize={0.7,0.4,0.2},9
    assert(P:RenderRange())
    assert(P.lastRangeSampling.points==192 and c.created==initial)
    local pool=assert(P.rangePools.circle_4)
    assert(#pool==96 and #P.rangePools.circle_2==32 and #P.rangePools.circle_3==64)
    local x,y=WorldPoint(pool[96].root)
    assert(x==492 and y==246 and pool[96].root.fontSize==37)
    assert(pool[96].root.color[1]==0.7 and d.points[1].x==302)
end)
Test('a refused retired hide is quarantined until recovery without showing old points',function()
    local S,P,U,R,c=Boot();RangeRows(R,24)
    R.State.circles[2],R.State.circles[3],R.Authority.rows[2],R.Authority.rows[3]=nil,nil,nil,nil
    Warm(P,'range')
    local retired=P.rangePools.circle_1[1].root
    local hide,tries,refuse=S.UI.EnsureVisible,0,true
    function S.UI:EnsureVisible(widget,visible,...)
        if widget==retired and not visible then
            tries=tries+1
            if refuse then return true,true end -- 兼容 Native 返回 false 作为最终状态，实际读回仍显示。
        end
        return hide(self,widget,visible,...)
    end
    local row=R.Authority.rows[1]
    row.key,row.circleKey='new_radius','circle_2';R.State.circles[1].id=2
    assert(P:RenderRange())
    assert(retired.visible and not P.rangeHost.visible and tries==1)
    for _,dot in ipairs(assert(P.rangePools.circle_2)) do assert(dot.root~=retired) end
    refuse=false
    assert(P:RenderRange())
    assert(not retired.visible and P.rangeHost.visible and tries==2 and P.lastRangeSampling.points==24)
end)
Test('exhausted range pool waits for a refused hide without allocating beyond 192',function()
    local S,P,U,R,c=Boot();RangeRows(R)
    Warm(P,'range')
    local created=c.created
    local retired=P.rangePools.circle_1[1].root
    local hide,refuse=S.UI.EnsureVisible,true
    function S.UI:EnsureVisible(widget,visible,...)
        if widget==retired and not visible and refuse then return false,false,'rejected' end
        return hide(self,widget,visible,...)
    end
    local row=R.Authority.rows[1]
    row.key,row.circleKey='new_radius','circle_4';R.State.circles[1].id=4
    local ok,err=P:RenderRange()
    assert(ok==false and err=='range_pool_capacity_pending_hide')
    assert(not P.rangeHost.visible and c.created==created and P:Describe().rangeDots==192)
    refuse=false
    assert(P:RenderRange() and P.rangeHost.visible and P.lastRangeSampling.points==192 and c.created==created)
end)
Test('disabled watchdog and UI environment only revalidate hides and keep the inactive pool',function()
    local S,P,U,R,c=Boot();RangeRows(R,24)
    Warm(P,'range')
    local retired=P.rangePools.circle_1[1].root
    local hide,refuse,reads=S.UI.EnsureVisible,true,0
    function S.UI:EnsureVisible(widget,visible,...)
        if widget==retired and not visible then
            reads=reads+1
            if refuse then return false,false,'rejected' end
        end
        return hide(self,widget,visible,...)
    end
    assert(P:ReconcileOne(R,'combat_range_assist',P.rangeToken,'rangeHeld','range'))
    assert(not P.rangeHost.visible and retired.visible and not P.rangeHeld and reads==1)
    refuse=false
    P:ConvergeTick()
    assert(not retired.visible and not P.rangeHost.visible and reads==2)
    P:ConvergeTick();assert(reads==2,'settled disabled watchdog still touched Native')
    retired.visible=true
    c.revision=c.revision+1
    assert(P:RenderUnit()) -- Shared UI environment invalidation can originate on the UnitLines lane.
    P:ConvergeTick()
    assert(not retired.visible and reads==3 and not P.rangeHeld)
end)
local function UseRealFramework(S)
    dofile('ui/rs_ui_framework.lua')
    local ui,calls=S.UI,{resolves=0,removes=0,adds=0}
    local function BindNative(widget,parent)
        widget.rsUiParent=parent
        function widget:Show(visible)
            if not visible then
                self.hideAttempts=(self.hideAttempts or 0)+1
                if self.refuseHide then self.refuseHide=false;return false end
            end
            self.visible=visible
        end
        function widget:IsVisible()
            return self.visible and (self.rsUiParent==nil or self.rsUiParent.visible==true)
        end
        function widget:SetColor() end
        function widget:RemoveAllAnchors() calls.removes=calls.removes+1 end
        function widget:AddAnchor(_,parent,x,y)
            self.parent,self.x,self.y=parent,x,y
            calls.adds=calls.adds+1
        end
        widget.style={SetFontSize=function() end}
        return widget
    end
    local createLabel,createOverlay=ui.CreateLabel,ui.CreateOverlayWindow
    function ui:CreateLabel(parent,...) return BindNative(createLabel(self,parent,...),parent) end
    function ui:CreateOverlayWindow(...) return BindNative(createOverlay(self,...)) end
    local resolve=ui.ResolveNativeAnchorTarget
    function ui:ResolveNativeAnchorTarget(...)
        calls.resolves=calls.resolves+1
        return resolve(self,...)
    end
    return calls
end
Test('effective visibility under a hidden host cannot accept an earlier rejected child hide',function()
    for _,kind in ipairs({'unit','range'}) do
        local S,P,U,R=Boot();UseRealFramework(S)
        UnitRows(U);RangeRows(R)
        Warm(P,kind)
        local render=kind=='unit' and P.RenderUnit or P.RenderRange
        local host=kind=='unit' and P.unitHost or P.rangeHost
        local retired
        if kind=='unit' then
            retired=P.unitPools.targettarget[1].root
            U.Authority.rows={U.Authority.rows[1]}
        else
            retired=P.rangePools.circle_2[1].root
            R.Authority.rows={R.Authority.rows[1]}
        end
        local before=retired.hideAttempts
        retired.refuseHide=true
        assert(render(P) and retired.visible and not host.visible and retired.hideAttempts==before+1)
        assert(render(P) and not retired.visible and host.visible and retired.hideAttempts==before+2,
            kind..' host revealed a retired dot from a rejected earlier hide')
    end
end)
Test('moving unit and range dots resolve each real RSUI anchor parent once',function()
    local S,P,U,R=Boot()
    local calls=UseRealFramework(S)
    UnitRows(U);RangeRows(R);Warm(P,'unit');Warm(P,'range')
    local line,ring=P.unitPools.target[1].root,P.rangePools.circle_1[1].root
    local lineX,lineY,ringX,ringY=line.x,line.y,ring.x,ring.y
    calls.resolves,calls.removes,calls.adds=0,0,0
    assert(P:RenderUnit() and P:RenderRange())
    assert(calls.resolves==0 and calls.removes==0 and calls.adds==0)
    for _,row in ipairs(U.Authority.rows) do row.x1,row.x2=row.x1+7,row.x2+7 end
    for _,row in ipairs(R.Authority.rows) do
        for _,point in ipairs(row.points) do point.x=point.x+7 end
    end
    assert(P:RenderUnit() and P:RenderRange())
    assert(P.lastUnitSampling.visibleDots==640 and P.lastRangeSampling.points==192)
    assert(line.x==lineX+7 and line.y==lineY and ring.x==ringX+7 and ring.y==ringY)
    local expected=4+3 -- 四条连线和三个圆，每组只写首点。
    assert(calls.adds==expected and calls.removes==expected)
    assert(calls.resolves==expected,'moving parent resolutions: '..calls.resolves)
end)
Test('known small viewport avoids per-dot coordinate string diagnostics',function()
    local S,P,U=Boot();UnitRows(U);Warm(P,'unit')
    local calls=NumericStrings(function()assert(P:RenderUnit())end)
    assert(calls<32,'numeric tostring calls='..calls)
end)
Test('deduplication agrees with string reference across rounding duplicates and viewport boundaries',function()
    local S,P,U,R,c=Boot();UnitRows(U,24);Warm(P,'unit')
    for _,wh in ipairs({{2559,1439},{32768,32768},{32769,32769},{65536,65536}})do
        c.width,c.height=wh[1],wh[2]
        for frame=1,10 do
            for i,row in ipairs(U.Authority.rows)do row.x1=-0.75+frame/10;row.x2=c.width+0.75;row.y1=frame/3;row.y2=c.height-0.2 end
            assert(P:RenderUnit());assert(P.lastUnitSampling.uniquePositions==ReferenceUnique(P,c),'unique mismatch '..c.width)
        end
    end
end)
Test('unknown and oversized viewport retain negative coordinate string fallback',function()
    local S,P,U,R,c=Boot();UnitRows(U,24);Warm(P,'unit')
    S.Services.ScreenProjectionV3.GetUiParentViewport=function()return nil,nil end
    for _,row in ipairs(U.Authority.rows)do row.x1=-300.5;row.x2=-100.2;row.y1=-20.7;row.y2=30.1 end
    local calls=NumericStrings(function()assert(P:RenderUnit())end)
    assert(calls>=P.lastUnitSampling.visibleDots*2)
    assert(P.lastUnitSampling.uniquePositions==ReferenceUnique(P,c))
    S.Services.ScreenProjectionV3.GetUiParentViewport=function()return 65536,65536 end
    for _,row in ipairs(U.Authority.rows)do row.x1=0;row.x2=65535;row.y1=32768;row.y2=32768 end
    calls=NumericStrings(function()assert(P:RenderUnit())end)
    assert(calls>=P.lastUnitSampling.visibleDots*2)
    assert(P.lastUnitSampling.uniquePositions==ReferenceUnique(P,c))
end)
Test('runtime style host origin and UI environment changes apply on the next frame',function()
    local S,P,U,R,c=Boot();UnitRows(U,24);RangeRows(R,24);Warm(P,'unit');Warm(P,'range')
    c.originX,c.originY,c.uiScale,c.revision=21,33,0.5,2
    U.State.pairSizes.target=10;U.State.opacity=0.42;U.State.colors.target={0.1,0.2,0.3}
    R.Authority.rows[1].pointSize=2;R.Authority.rows[1].opacity=0.55;R.Authority.rows[1].color={0.6,0.7,0.8}
    assert(P:RenderUnit());assert(P:RenderRange())
    local u,r=P.unitPools.target[1],P.rangePools.circle_1[1]
    assert(u.root.x==19 and u.root.y==67 and u.root.fontSize==40 and u.root.color[1]==0.1 and u.root.color[4]==0.42)
    assert(r.root.x==281 and r.root.y==118 and r.root.fontSize==16 and r.root.color[1]==0.6 and r.root.color[4]==0.55)
end)
Test('anchor visibility and font refusals retry unchanged dots on the next frame',function()
    local S,P,U,R,c=Boot();UnitRows(U,24);RangeRows(R,24);Warm(P,'unit');Warm(P,'range')
    for _,kind in ipairs({'unit','range'})do
        local pool=kind=='unit'and P.unitPools.target or P.rangePools.circle_1
        local dot=pool[1];dot.renderState.x=nil;c.failAnchor=true
        if kind=='unit'then assert(P:RenderUnit())else assert(P:RenderRange())end
        assert(dot.renderState.x==nil and not dot.root.visible)
        c.failAnchor=false;c.failShow=true
        if kind=='unit'then assert(P:RenderUnit())else assert(P:RenderRange())end
        assert(not dot.root.visible and dot.renderState.visible==false)
        c.failShow=false
        if kind=='unit'then assert(P:RenderUnit())else assert(P:RenderRange())end
        assert(dot.root.visible)
        S.UI.NativeStateCache[dot.root].fontSize=15;c.failFont=true
        local attempts=c.fonts
        if kind=='unit'then assert(P:RenderUnit())else assert(P:RenderRange())end
        assert(c.fonts>attempts)
        assert(S.UI.NativeStateCache[dot.root].fontSize==15)
        c.failFont=false;attempts=c.fonts
        if kind=='unit'then assert(P:RenderUnit())else assert(P:RenderRange())end
        assert(c.fonts>attempts and S.UI.NativeStateCache[dot.root].fontSize==31)
    end
end)
Test('public raw placement methods preserve conversion defaults and rejection results',function()
    local S,P,U,R,c=Boot();assert(P:EnsureHost('unit'));assert(P:EnsureHost('range'))
    local u,r={root={visible=false}},{root={visible=false}}
    local transform={originX='21',originY='33'}
    local aw,sw,vw,placed=P:PlaceUnitDot(u,'500','400','7','0.37','target',nil,nil,nil,transform)
    assert(placed and u.root.x==479 and u.root.y==367 and u.root.fontSize==31 and u.root.color[4]==0.37)
    assert(P:PlaceDot(r,'500','400','7','0.37','range',nil,nil,nil,nil,transform))
    assert(r.root.x==479 and r.root.y==367 and r.root.fontSize==31 and r.root.color[4]==0.37)
    c.failAnchor=true;u.renderState.x=nil;r.renderState.x=nil
    aw,sw,vw,placed=P:PlaceUnitDot(u,500,400,7,0.37,'target',nil,nil,nil,transform)
    assert(placed==false and u.renderState.x==nil and not u.root.visible)
    assert(P:PlaceDot(r,500,400,7,0.37,'range',nil,nil,nil,nil,transform)==false and r.renderState.x==nil)
    assert(P:PlaceUnitDot(nil,0,0,4,1)==0 and P:PlaceDot(nil,0,0,4,1)==false)
end)
Test('invalid behind and lost targets never keep old output or skip fresh service reads',function()
    local S,P,U,R,c=Boot();assert(U:Initialize());assert(U:Enable())
    U.State.showTargetTarget=false;U.State.showFocusTarget=false;U.State.showFocusTargetTarget=false
    assert(U:AcquireConsumer('performance_test'));P.unitHeld=true;assert(P:EnsureHost('unit'));assert(P:RenderUnit())
    local reads=c.reads;assert(U.Authority:Refresh('same_frame'));assert(c.reads>reads)
    c.screen.target[3]=-1;assert(U.Authority:Refresh('behind'));assert(P:RenderUnit());assert(P.lastUnitSampling.visibleDots==0)
    c.screen.target=nil;c.world.target=nil;assert(U.Authority:Refresh('lost'));assert(P:RenderUnit());assert(P.lastUnitSampling.visibleDots==0)
    U.Authority.rows={{pairKey='target',x1=0,y1=0,x2=0/0,y2=10},{pairKey='focus',x1=0,y1=0,x2=math.huge,y2=10}}
    assert(P:RenderUnit());assert(P.lastUnitSampling.uniquePositions==0)
end)
Test('release disable and fresh reload retain no prepared style state or visible old pools',function()
    local S,P,U,R,c,disk=Boot();UnitRows(U,24);RangeRows(R,24);Warm(P,'unit');Warm(P,'range')
    P.unitHeld=false;P.rangeHeld=false;assert(P:RenderUnit());assert(P:RenderRange())
    assert(not P.unitHost.visible and not P.rangeHost.visible and P.unitRenderPlanCache==nil)
    for _,pools in ipairs({P.unitPools,P.rangePools})do for _,pool in pairs(pools)do for _,dot in ipairs(pool)do assert(not dot.root.visible)end end end
    assert(U:Initialize());assert(U:Enable());assert(U:AcquireConsumer('performance_test'));assert(U:ReleaseConsumer('performance_test'));assert(U:Disable())
    assert(S.Scheduler.tasks.v3_business_unit_lines_refresh==nil)
    local S2,P2,U2,R2,c2=Boot();assert(P2~=P and P2.unitHeld==false and P2.rangeHeld==false and next(P2.unitPools)==nil)
    UnitRows(U2,24);Warm(P2,'unit');assert(P2.unitPools.target[1].root.fontSize==31)
    assert(disk.writes==0 and disk.clears==0)
end)
print(string.format('VISUAL GUIDES PERFORMANCE RESULT %d passed / %d failed (%s)',passed,failed,_VERSION))
if failed>0 then os.exit(1)end
