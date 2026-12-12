-- Replicated Suite · 治疗头标热路径回归
-- 使用真实 Presenter、Scheduler、Events 和 RSUI 写入边界；只替代 Feature 事实与原生控件。
local passed,failed=0,0
local function Test(name,fn)
    local ok,err=xpcall(fn,debug.traceback)
    if ok then passed=passed+1;print("PASS healer-head "..name)
    else failed=failed+1;print("FAIL healer-head "..name..": "..tostring(err)) end
end

local function Boot(count)
    local c={time=0,environment=0,depth=1,x=500,y=400,projections=0,lease=false,
        members={},settings={enabled=true,count=count,effectMode=1,shapeMode=4,sizes={18,24,30,36},refreshMs=16}}
    local function Widget(id)
        local widget={id=id,shown=true,width=1,height=1,children=0,textWrites=0,colorWrites=0}
        function widget:SetText(value)
            self.textWrites=self.textWrites+1
            if self.rejectText=="error" then error("test text rejected") end
            if self.rejectText then return false end
            self.text=value
        end
        function widget:GetText() return self.text end
        function widget:SetColor(r,g,b,a)
            self.colorWrites=self.colorWrites+1
            if self.rejectColor=="error" then error("test color rejected") end
            if self.rejectColor then return false end
            self.color={r,g,b,a}
        end
        function widget:SetExtent(w,h) self.width,self.height=w,h end
        function widget:GetWidth() return self.width end
        function widget:GetHeight() return self.height end
        function widget:AddAnchor(_,parent,x,y) self.parent,self.x,self.y=parent,x,y end
        function widget:Show(value)
            self.showWrites=(self.showWrites or 0)+1
            if value==false and self.rejectHide=="error" then error("test hide rejected") end
            if value==false and self.rejectHide then return false end
            self.shown=value
        end
        function widget:IsVisible() return self.shown end
        function widget:CreateColorDrawable()
            self.children=self.children+1
            return Widget(self.id..":"..self.children)
        end
        widget.style={SetFontSize=function(_,size) widget.fontSize=size end}
        return widget
    end
    local F={}
    function F:GetPresentationProjection() return c.settings end
    function F:GetProjection()
        local rows={}
        for i,v in ipairs(c.members) do
            rows[i]={unitToken=v.unitToken,rank=v.rank,healthPercent=v.healthPercent,level=v.level,color=v.color}
        end
        return {recommendations=rows}
    end
    function F:ProjectUnitToScreen()
        c.projections=c.projections+1
        return c.x,c.y,c.depth
    end
    function F:AcquireConsumer() c.lease=true;return true end
    function F:ReleaseConsumer() c.lease=false;return true end
    for i=1,count do c.members[i]={unitToken="team"..i,rank=i,healthPercent=50,level=1,color={r=1,g=0.2,b=0.3,a=0.8}} end
    UIParent=Widget("parent")
    local S={Generation=1,SafeTraceback=debug.traceback,UI={},Features={Healer=F},
        FeatureRuntime={IsEnabled=function()return true end},NowMs=function()return c.time end}
    ReplicatedSuite=S
    dofile("core/rs_events.lua")
    dofile("core/rs_scheduler.lua")
    dofile("ui/rs_ui_framework.lua")
    S.Layout={GetUiEnvironmentRevision=function()return c.environment end}
    local U=S.UI
    function U:CreateEmptyWidget(_,id) return Widget(id) end
    function U:CreateLabel(_,id,text)
        local widget=Widget(id)
        widget.text=text
        self:PrimeNativeState(widget,{text=text})
        return widget
    end
    local calls={}
    local function Count(method,key)
        local original=U[method]
        if original then U[method]=function(...) calls[key]=(calls[key] or 0)+1;return original(...) end end
    end
    Count("SetColor","color");Count("EnsureColor","color")
    Count("SetText","text");Count("EnsureText","text")
    local anchor=U.SetAnchor
    function U:SetAnchor(widget,...)
        if widget.id:find("^v3_healer_head_marker_%d+$") then calls.anchor=(calls.anchor or 0)+1 end
        return anchor(self,widget,...)
    end
    dofile("presentation/v3/widgets/rs_v3_healer_head_marker.lua")
    local P=S.UIV3.HealerHeadMarker
    function c:Tick(time)
        self.time=time
        for key in pairs(calls) do calls[key]=nil end
        assert(S.Scheduler.tasks[P.taskName].callback())
        return calls.color or 0,calls.text or 0,calls.anchor or 0
    end
    assert(P.running and c.lease and S.Scheduler.tasks[P.taskName].intervalMs==16)
    return c,P,S
end

Test("settled static head marker styling skips all wrappers while projection follows",function()
    local c,P=Boot(5)
    local m=P.pool[1]
    -- 模拟 CreateLabel 记录初值但 Native 拒写，且当前客户端没有可用的文字回读。
    m.rankLabel.text,m.rankLabel.GetText=nil,nil
    c:Tick(0)
    assert(m.rankLabel.text=="1" and m.infoLabel.text=="50%" and m.window.shown)
    c.x=c.x+13
    local x=m.window.x
    local color,text,anchor=c:Tick(16)
    assert(m.window.x==x+13 and c.projections==10 and anchor==5)
    assert(color==0 and text==0,"steady style wrappers "..color.."/"..text)
end)

Test("the next visible tick updates published rank health and color independently",function()
    local c,P,S=Boot(1)
    c:Tick(0)
    local m=P.pool[1]
    c.members[1].rank,c.members[1].healthPercent=2,37
    c.members[1].color={r=0.4,g=0.3,b=0.1,a=0.8}
    S.Events:Publish("v3.healer.updated")
    assert(m.rankLabel.text=="1" and m.infoLabel.text=="50%")
    c:Tick(16)
    assert(m.rankLabel.text=="2" and m.infoLabel.text=="37%" and m.parts[1].color[1]==0.4)
    c:Tick(32)
    c.depth=-1;c.members[1].healthPercent=24
    S.Events:Publish("v3.healer.updated")
    local color,text=c:Tick(48)
    assert(not m.window.shown and color==0 and text==0 and m.infoLabel.text=="37%")
    c.depth=1;c:Tick(64)
    assert(m.window.shown and m.infoLabel.text=="24%")
end)

Test("blink and breath update foreground alpha without touching settled text or background",function()
    local c,P=Boot(1)
    c.settings.effectMode=3
    c:Tick(0)
    local m=P.pool[1]
    assert(m.parts[1].color[4]==0.8)
    local color,text=c:Tick(100)
    assert(color==0 and text==0)
    color,text=c:Tick(300)
    assert(color==4 and text==0 and m.parts[1].color[4]==0.8*0.48 and m.infoBg.colorWrites==1)
    c.settings.effectMode=2
    c:Tick(350)
    local alpha=m.parts[1].color[4]
    color,text=c:Tick(366)
    assert(color==4 and text==0 and m.parts[1].color[4]~=alpha and m.infoBg.colorWrites==1)
end)

Test("native refusal and exceptions retry only unconfirmed content",function()
    for _,rejection in ipairs({true,"error"}) do
        local c,P,S=Boot(1)
        c:Tick(0)
        local m=P.pool[1]
        m.infoLabel.rejectText,m.parts[2].rejectColor=rejection,rejection
        c.members[1].healthPercent=35
        c.members[1].color={r=0.4,g=0.3,b=0.1,a=0.8}
        S.Events:Publish("v3.healer.updated")
        c:Tick(16)
        assert(m.infoLabel.text=="50%" and m.parts[2].color[1]==1)
        local cache=S.UI.NativeStateCache
        assert(cache[m.infoLabel].text~="35%" and cache[m.parts[2]].colorR~=0.4)
        assert(m.parts[1].color[1]==0.4)
        m.infoLabel.rejectText,m.parts[2].rejectColor=nil,nil
        local color,text=c:Tick(32)
        assert(color==1 and text==1 and m.infoLabel.text=="35%" and m.parts[2].color[1]==0.4)
        color,text=c:Tick(48);assert(color==0 and text==0)
    end
end)

Test("native false from legacy setters cannot prime confirmed text or color",function()
    local c,P,S=Boot(1)
    c:Tick(0)
    local m,ui=P.pool[1],S.UI
    local text,part=m.infoLabel,m.parts[1]
    text.GetText,text.rejectText,part.rejectColor=nil,true,true
    assert(ui:SetText(text,"20%",P.owner)==true and text.text=="50%")
    assert(ui:SetColor(part,0.4,0.3,0.1,0.8,P.owner)==true and part.color[1]==1)
    local textAccepted=ui:EnsureText(text,"20%",P.owner)
    local colorAccepted=ui:EnsureColor(part,0.4,0.3,0.1,0.8,P.owner)
    assert(textAccepted==false and colorAccepted==false,
        "strict calls accepted rejected legacy writes: "..tostring(textAccepted).."/"..tostring(colorAccepted))
    text.rejectText,part.rejectColor=nil,nil
    assert(ui:EnsureText(text,"20%",P.owner)==true and text.text=="20%")
    assert(ui:EnsureColor(part,0.4,0.3,0.1,0.8,P.owner)==true and part.color[1]==0.4)
    local accepted,changed=ui:EnsureText(text,"20%",P.owner)
    assert(accepted==true and changed==false)
    accepted,changed=ui:EnsureColor(part,0.4,0.3,0.1,0.8,P.owner)
    assert(accepted==true and changed==false)
end)

Test("a retired marker retries hiding without sampling its old target",function()
    for _,rejection in ipairs({true,"error"}) do
        local c,P,S=Boot(2)
        c:Tick(0)
        local retired=P.pool[2].window
        retired.rejectHide=rejection
        c.members[2]=nil
        S.Events:Publish("v3.healer.updated")
        c:Tick(16)
        assert(retired.shown and c.projections==3)
        retired.rejectHide=nil
        c:Tick(32)
        assert(not retired.shown and c.projections==4)
        local shows=retired.showWrites
        c:Tick(48)
        assert(retired.showWrites==shows and c.projections==5)
    end
end)

Test("UI environment and stop restart invalidate settled style",function()
    local c,P,S=Boot(1)
    c:Tick(0)
    local m=P.pool[1]
    m.parts[1].color,m.rankLabel.text=nil,"wrong"
    c.environment=c.environment+1
    c:Tick(16)
    assert(m.parts[1].color and m.parts[1].color[1]==1 and m.rankLabel.text=="1")
    assert(P:Stop("test") and not c.lease and not m.window.shown and not S.Scheduler.tasks[P.taskName])
    local shows=m.window.showWrites
    assert(P:Stop("dormant") and m.window.showWrites==shows)
    m.parts[1].color,m.rankLabel.text=nil,"wrong again"
    assert(P:Start("restart"))
    c:Tick(32)
    assert(c.lease and m.window.shown and m.parts[1].color[1]==1 and m.rankLabel.text=="1")
end)

print(string.format("HEALER HEAD RESULT %d passed / %d failed",passed,failed))
if failed>0 then os.exit(1) end
