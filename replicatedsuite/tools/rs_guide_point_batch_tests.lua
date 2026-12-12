-- 三个战斗 HUD 共用真实投影、事件和调度。替换原生界面，逐帧对照旧标签与批量绘点。
local H=dofile("tools/rs_udf_numeric_test_host.lua")
local base="presentation/v3/widgets/"
local features="features/combat/"
local function Boot(useLines,profile)
    local S=H.Boot()
    local c={frame=0,phase=0,width=1280,height=768,ox=7,oy=11,revision=1,
        labels=0,lines=0,anchors=0,uploads=0,world=0,units=0}
    local offsets={player=0,target=18,targettarget=29,watchtarget=-18,watchtargettarget=-29}
    local function Missing(token)
        return c.noTarget and (token=="target" or token=="targettarget")
    end
    local function Pose(token)
        assert(offsets[token],"unexpected unit "..tostring(token))
        local t=c.phase
        local swing=token=="target" and math.floor(t/25)%3*18 or 0
        return offsets[token]+swing+math.sin(t/39)*14,32+math.cos(t/31)*5,0,t*0.027
    end
    local function Project(x,y,z)
        return c.width/2+x*9+math.sin(c.phase/36)*230+(c.pan or 0),c.height/2+(y-32)*5-z,1
    end
    X2Unit={GetTargetUnitId=function()if not c.noTarget then return math.floor(c.phase/25)%100+1 end end,
        GetUnitWorldPositionByTarget=function(_,token)c.units=c.units+1;if not Missing(token) then return Pose(token) end end,
        GetUnitScreenPosition=function(_,token)c.units=c.units+1;if not Missing(token) then return Project(Pose(token)) end end,
        UnitDistance=function(_,token)assert(offsets[token]);return math.abs(offsets[token])end}
    ConvertWorldToScreen=function(...)c.world=c.world+1;return Project(...)end
    UIParent={GetScreenWidth=function()return c.width end,GetScreenHeight=function()return c.height end,
        GetViewCameraPos=function()return {x=0,y=-45,z=5}end,GetViewCameraDir=function()return {x=0,y=1,z=0}end,
        GetViewCameraFov=function()return 1.57 end}
    S.NowMs=function()return c.frame*16 end
    S.Layout={GetContext=function()return {screenWidth=c.width,screenHeight=c.height,uiScale=1}end,
        GetUiParentLocalOrigin=function()return c.ox,c.oy,true end,
        GetUiEnvironmentRevision=function()return c.revision end}
    S.FeatureRuntime.IsEnabled=function(_,id)return S.Features[id] and S.Features[id].enabled end
    local driver={SetExtent=function()end,AddAnchor=function()end,Show=function()end,
        SetHandler=function(self,_,fn)self.update=fn end}
    S.NativeObjectFactory={CreateEmptyWidget=function()return driver end}
    local function NewLine(_,kind,id,_,visible)
        assert(kind=="line" and not visible)
        c.lines=c.lines+1
        return {id=id,visible=false,EnablePick=function(_,v)assert(v==false)end,
            SetExtent=function(w,x,y)w.width,w.height=x,y end,
            SetLineColor=function(w,...)w.color={...}end,SetLineThickness=function(w,n)w.size=n end,
            ClearPoints=function(w)w.drawn={} end,SetPoints=function(w,points)
                -- 模拟接口正常返回、范围圆图层却没有墨迹的客户端。
                if id:match("^rangeBatch_") then return end
                if c.reject==id then return false end
                c.uploads=c.uploads+1
                for i,p in ipairs(points) do w.drawn[i]={p.beginX,p.beginY,p.endX,p.endY} end
            end,Show=function(w,v)if not v and c.blockHide==id then return false end;w.visible=v end}
    end
    S.NativeObjectFactory.CreateChild=function(_,host,...)return host:CreateChildWidget(...)end
    local U=S.UI
    if profile then dofile("ui/rs_ui_framework.lua") end
    local function Offset(w)
        if not w.parent then return c.ox,c.oy end
        if w.stuckX then return w.stuckX,w.stuckY end
        local x,y=Offset(w.parent)
        return x+w.x,y+w.y
    end
    local function ReadOffset(w)
        c.readbacks=(c.readbacks or 0)+1
        return Offset(w)
    end
    U.CreateOverlayWindow=function()return {CreateChildWidget=useLines and NewLine or nil,GetEffectiveOffset=ReadOffset} end
    U.CreateLabel=function(_,parent,id)c.labels=c.labels+1;return {parent=parent,id=id,GetEffectiveOffset=ReadOffset}end
    U.EnsureAnchor=function(_,w,parent,x,y)
        c.anchors=c.anchors+1;w.parent,w.x,w.y=parent,x,y
        w.stuckX,w.stuckY=nil,nil
        -- 模拟成功接受相对锚点、只在写入时计算一次实际位置的客户端。
        if profile=="stuck" and parent.parent then w.stuckX,w.stuckY=Offset(w) end
        return true,true
    end
    U.SetAnchor=U.EnsureAnchor
    U.EnsureVisible=function(_,w,v)
        local changed=w.visible~=v
        if w.Show then w:Show(v) else w.visible=v end
        return true,changed
    end
    U.SetVisible=U.EnsureVisible
    U.NativeVisibleReadback=function(_,w)return w.visible,true end
    U.SetPickable=function(_,w,v)if w.EnablePick then w:EnablePick(v) end;return true end
    U.EnsurePickable=U.SetPickable
    U.EnsureFontSize=function()return true end
    U.SetFontSize=U.EnsureFontSize
    U.SetColor=function(w,item,r,g,b,a)item.color={r,g,b,a};return true end
    S.Events,S.Scheduler=nil,nil
    dofile("core/rs_events.lua")
    dofile("core/rs_scheduler.lua")
    dofile("services/rs_screen_projection_v3.lua")
    dofile("features/shared/rs_feature_slice_factory.lua")
    dofile("features/shared/rs_shared_bounds.lua")
    for _,name in ipairs({"unit_lines","range_assist","facing_indicator"}) do
        dofile(features..name.."/rs_"..name.."_feature.lua")
        local f=S.Features["combat_"..name]
        assert(f:Initialize())
        local s=f.State
        if name=="range_assist" then
            s.refreshMs=26;s.circles={}
            for i,r in ipairs({22,5,28,15}) do
                s.circles[i]={id=i,enabled=true,radius=r,pointCount=i==3 and 73 or 80,pointSize=14,
                    opacity=(i==2 or i==3) and 0.68 or 1,color={0.2*i,0.82,1}}
            end
            if profile then s.circles={{id=1,enabled=true,radius=15,pointCount=20,pointSize=5,opacity=1,color={1,0.28,0.28}}} end
        elseif name=="unit_lines" then
            s.refreshMs,s.opacity=26,0.8
            s.pairPoints={target=24,targettarget=48,focus=24,focustarget=24}
            s.pairSizes={target=4,targettarget=10,focus=4,focustarget=10}
        else
            s.radius,s.arcDegrees,s.pointSize,s.angleOffset,s.refreshMs,s.opacity=4,160,6,-90,12,1
            if profile then s.pointSize=3 end
        end
        assert(f:Enable())
    end
    dofile(base.."rs_v3_guide_point_batch.lua")
    dofile(base.."rs_v3_combat_visual_guides.lua")
    dofile(base.."rs_v3_facing_indicator.lua")
    assert(S.Scheduler:Start())
    function c:Step(t)
        self.frame=self.frame+1;self.phase=t
        if t>0 and t%25==0 then S.Events:Dispatch("TARGET_CHANGED") end
        driver.update(driver,16)
        assert(not S.LastInternalEventError)
    end
    return c,S.UIV3.CombatVisualGuidesV3,S.UIV3.FacingIndicatorV3,S
end

-- 每个可见点的中心与颜色都必须匹配；排序仅用于测试，允许控件复用顺序不同。
local function Snapshot(c,g,p,useLines)
    local points={}
    local function Add(x,y,color)
        points[#points+1]=string.format("%g,%g/%.2f,%.2f,%.2f,%.2f",x,y,unpack(color))
    end
    local function Label(w,host)
        if not w.visible or not host.visible then return end
        if w.stuckX then return w.stuckX,w.stuckY end
        local x,y=0,0
        repeat x,y=x+w.x,y+w.y;w=w.parent until w==host
        return x+c.ox,y+c.oy
    end
    local function Group(state,pools,host)
        if not host or not host.visible then return end
        if state and useLines then
            for _,slot in ipairs(state.slots) do
                local w=slot.widget
                if w.visible then
                    for _,s in ipairs(w.drawn) do
                        assert(s[2]==s[4] and s[3]-s[1]==w.size)
                        Add((s[1]+s[3])/2+w.x+c.ox,w.height-s[2]+w.y+c.oy,w.color)
                    end
                end
            end
        else
            for _,pool in pairs(pools) do for _,dot in ipairs(pool) do
                local x,y=Label(dot.root,host)
                if x then Add(x,y,dot.root.color) end
            end end
        end
    end
    Group(g.unitBatch,g.unitPools,g.unitHost)
    Group(nil,g.rangePools,g.rangeHost)
    Group(nil,p.pools,p.host)
    for _,item in pairs(p.labels) do
        local x,y=Label(item.root,p.host)
        if x then Add(x,y,item.root.color) end
    end
    table.sort(points)
    return table.concat(points,"|"),#points
end

local frames=tonumber(arg[1]) or 240
local reference={}
do
    local expected={}
    for _,mode in ipairs({"normal","stuck"}) do
        local c,g,p,S=Boot(false,mode)
        for i=1,25 do c:Step(0) end
        assert(g.lastRangeSampling.points==20 and p.visiblePoints>0 and g.lastUnitSampling.visibleDots>0)
        for i=1,frames do
            c.pan=i<=12 and i*6 or 0
            local before=c.anchors
            c:Step(i<=12 and 0 or i)
            local trace=Snapshot(c,g,p,false)
            if mode=="normal" then expected[i]=trace
            else assert(trace==expected[i],"guide points left behind after pan at frame "..i) end
            if i<=12 and mode=="normal" then
                assert(c.anchors-before<=9,"healthy groups rewrote all points during translation")
            end
            if i==12 then assert(c.readbacks==14,"expected two readbacks per group, once") end
            if i>12 then
                assert(S.Features.combat_facing_indicator.Geometry.centerX==X2Unit:GetUnitWorldPositionByTarget("target"))
            end
        end
    end
end
local function CheckRangeDots(g,rows)
    local sample=g.lastRangeSampling
    local total=0
    for _,row in ipairs(rows) do
        local pool=g.rangePools[row.circleKey] or {}
        local visible=0
        for _,point in ipairs(row.points) do
            if point.x>=0 and point.x<=sample.viewportWidth and point.y>=0 and point.y<=sample.viewportHeight then
                visible=visible+1
                local widget=assert(pool[visible]).root
                local x,y=widget.x,widget.y
                assert(widget.visible and widget.color[4]==row.opacity)
                if widget.parent~=g.rangeHost then
                    local parent=widget.parent
                    assert(parent==pool[1].root and parent.parent==g.rangeHost and parent.visible)
                    x,y=x+parent.x,y+parent.y
                end
                assert(x==math.floor(point.x-sample.hostOriginX+0.5) and y==math.floor(point.y-sample.hostOriginY+0.5))
            end
        end
        assert(#pool==visible)
        total=total+visible
    end
    assert(sample.points==total and g.rangeHost.visible==(total>0))
end
do
    local c,g,p,S=Boot(true)
    c:Step(0);c:Step(0)
    local lines=S.Features.combat_unit_lines
    local facing=S.Features.combat_facing_indicator
    c.phase=25
    S.Events:Dispatch("TARGET_CHANGED")
    local x,y=X2Unit:GetUnitScreenPosition("target")
    local row=assert(lines.Authority.rows[1])
    assert(row.x2==x and row.y2==y,"target line still points at previous enemy before next tick")
    assert(facing.Geometry.centerX==X2Unit:GetUnitWorldPositionByTarget("target"))
    local drawn=g.unitBatch.slots[1].widget.drawn
    local last=drawn[#drawn]
    assert((last[1]+last[3])/2==math.floor(x+.5) and c.height-last[2]==math.floor(y+.5))
    c.noTarget=true
    S.Events:Dispatch("TARGET_CHANGED")
    assert(not p.host.visible and g.rangeHost.visible and g.unitHost.visible)
    assert(#lines.Authority.rows==2 and lines.Authority.rows[1].pairKey=="focus" and lines.Authority.rows[2].pairKey=="focustarget")
    assert(not g.unitBatch.slots[3].widget.visible and not g.unitBatch.slots[4].widget.visible)
    c.noTarget=false
    lines.State.showTarget,lines.State.showTargetTarget=false,false
    local rev=lines.Authority.revision
    S.Events:Dispatch("TARGET_CHANGED")
    assert(lines.Authority.revision==rev,"focus-only lines resampled on target change")
    assert(lines:Disable());assert(g:Reconcile("disable"))
    rev=lines.Authority.revision
    lines.State.showTarget=true
    S.Events:Dispatch("TARGET_CHANGED")
    assert(lines.Authority.revision==rev and not g.unitHost.visible,"disabled lines resampled on target change")
end
for _,batched in ipairs({false,true}) do
    local c,g,p,S=Boot(batched)
    -- 让旧标签池先经历同样的最长连线，避免把旧池逐帧扩容时的临时稀疏采样当作几何基准。
    for i=1,frames do c:Step(i) end
    for i=1,25 do c:Step(0) end
    assert(g.rangeHost.visible and g.lastRangeSampling.circles==4 and #g.rangeDots==192,
        "range reports ready without four visible label rings")
    local idle=c.uploads
    for i=1,12 do c:Step(0) end
    assert(c.uploads==idle)
    local anchors,uploads=c.anchors,c.uploads
    local peak=0
    for t=1,frames do
        if t==50 then c.ox,c.oy,c.revision=20.5,13.5,2 end
        if t==110 then c.width,c.height,c.revision=960,600,3 end
        if t==125 or t==140 then S.Features.combat_facing_indicator.State.showFront=t==140 end
        c:Step(t)
        CheckRangeDots(g,S.Features.combat_range_assist.Authority.rows)
        local trace,n=Snapshot(c,g,p,batched)
        peak=math.max(peak,n)
        if batched then
            local old=reference[t]
            if trace~=old.trace then
                local delta={}
                for v in trace:gmatch("[^|]+") do delta[v]=(delta[v] or 0)+1 end
                for v in old.trace:gmatch("[^|]+") do delta[v]=(delta[v] or 0)-1 end
                for v,d in pairs(delta) do if d~=0 then print("difference",d,v) end end
                error("point, color or label mismatch at frame "..t)
            end
            assert(c.units==old.units and c.world==old.world,"sampling schedule changed at frame "..t)
        else reference[t]={trace=trace,units=c.units,world=c.world} end
    end
    print(string.format("frames=%d backend=%s dots_and_text_peak=%d physical=%d anchors=%d uploads=%d",
        frames,batched and "line" or "label",peak,c.lines+c.labels,c.anchors-anchors,c.uploads-uploads))
    if batched then
        assert(c.lines==4 and c.labels==#g.rangeDots+#p.pools.front+#p.pools.back+2 and peak>=320)
        local count=c.lines
        assert(g.lastRangeSampling.backend=="label" and g.lastRangeSampling.points>0)
        assert(g.lastUnitSampling.backend=="line" and p.visiblePoints>0 and p.labels.back.root.visible)
        local projection=S.Services.ScreenProjectionV3
        local viewport=projection.GetUiParentViewport
        projection.GetUiParentViewport=function()return nil,nil end
        assert(g:RenderUnit() and p:Render())
        assert(g.lastUnitSampling.backend=="label" and p.visiblePoints>0)
        for _,slot in ipairs(g.unitBatch.slots) do assert(not slot.widget.visible) end
        projection.GetUiParentViewport=viewport
        assert(g:RenderUnit() and p:Render())
        assert(g.lastUnitSampling.backend=="line" and p.visiblePoints>0 and c.lines==count)
        for _,pool in pairs(g.unitPools) do
            for _,item in ipairs(pool) do assert(not item.root.visible) end
        end
        c.reject="unitBatch_2";c.blockHide="unitBatch_1"
        for i=1,8 do c:Step(frames+i) end
        assert(not g.unitHost.visible and g.rangeHost.visible and g.lastRangeSampling.circles==4)
        c.blockHide=nil
        for i=9,16 do c:Step(frames+i) end
        assert(g.lastUnitSampling.backend=="label" and g.lastUnitSampling.visibleDots>0 and c.lines==count)
        for _,slot in ipairs(g.unitBatch.slots) do assert(not slot.widget.visible) end
        assert(S.Features.combat_facing_indicator:Disable());assert(p:Reconcile())
        assert(not p.host.visible)
        for _,pool in pairs(p.pools) do
            for _,item in ipairs(pool) do assert(not item.root.visible) end
        end
        assert(not p.labels.front.root.visible and not p.labels.back.root.visible)
    end
end
print("PASS combined guide geometry, sampling cadence, bounded widgets, idle writes and isolated fallback")
