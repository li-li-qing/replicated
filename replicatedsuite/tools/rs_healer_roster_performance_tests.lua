-- Replicated Suite · 治疗名单快照性能回归
-- 真实 Lua 5.1 Store/Roster/Recommendation/Feature/Presenter + 既有 Native 宿主。
-- 仅验证操作数量、快照隔离与显示契约；不证明 RU 帧率，不进入 toc.g。
local passed, failed = 0, 0
local function Test(name, callback)
    local ok, err = xpcall(callback, debug.traceback)
    if ok then passed=passed+1; print("PASS healer-roster " .. name)
    else failed=failed+1; print("FAIL healer-roster " .. name .. ": " .. tostring(err)) end
end

local Host = dofile("tools/rs_gear_page_test_host.lua")
local function Boot(count)
    local h=Host({width=1280,height=768}); h.page:OnDeactivated()
    local S=h.S
    UIParent=h.Native(nil,"healer_roster_ui_parent",0,0,1280,768)
    S.UI.TrySetUILayer=function() return true end
    -- 宿主模拟 accepted=true, changed=false 的已确认格式。
    S.UI.SetFontSize=function(_,widget,size) widget.fontSize=size; return true end
    S.UI.EnsureFontSize=function(_,widget,size) widget.fontSize=size; return true,false end
    dofile("core/rs_demand.lua")
    for _, path in ipairs({
        "features/combat/healer/rs_healer_store.lua",
        "features/combat/healer/rs_healer_roster_v3.lua",
        "features/combat/healer/rs_healer_recommendation_v3.lua",
        "features/combat/healer/rs_healer_feature.lua",
    }) do dofile(path) end
    local F=S.Features.Healer; assert(F:EnsureStoreLoaded())
    local R,D=F.Roster,F.Recommendation
    for i=1,(count or 100) do
        local member={key="member:"..i,name="Member "..i,unitToken="team_"..i,
            teamIndex=math.floor((i-1)/50)+1,memberIndex=((i-1)%50)+1,isSelf=i==1,role=1}
        R.members[i]=member; R.byKey[member.key]=member
        D.healthSnapshot[member.key]={currentHealth=500,maxHealth=1000,healthPercent=50,distance=10}
        if i<=10 then D.recommendations[i]={key=member.key,rank=i,color={r=1,g=0,b=0,a=0.7}} end
    end
    R.revision=1; D.revision=1
    dofile("presentation/v3/widgets/rs_v3_healer_raid_overlay.lua")
    local P=S.UIV3.HealerRaidOverlay
    F.State.presentation.raid.mode="dual"
    P.settings=F:GetPresentationProjection("raid")
    P.bindings=F:GetEffectivePanelBindings()
    assert(P:EnsurePanels(P.bindings)); P.running=true
    local snapshot=R.GetSnapshot
    h.snapshots,h.memberRowCopies=0,0
    R.GetSnapshot=function(self,...)
        h.snapshots=h.snapshots+1; h.memberRowCopies=h.memberRowCopies+#self.members
        return snapshot(self,...)
    end
    return h,S,F,P,R,D
end

Test("one 100-member refresh copies the roster once", function()
    local h,S,F,P=Boot(100)
    assert(P:RefreshProjection())
    assert(h.snapshots==1,"expected 1 current roster snapshot, got "..h.snapshots)
    assert(h.memberRowCopies==100,"duplicated member copies: "..h.memberRowCopies)
    assert(P.rosterCount==100 and #P.displayRows==100 and #P.candidates==10)
end)

Test("primary projection shape stays unchanged and public snapshots are detached", function()
    local h,S,F,P,R=Boot(100)
    local projection,roster=F:GetRaidOverlayProjection()
    local expected={revision=true,rosterCount=true,candidateCount=true,rows=true}; local keys=0
    for key in pairs(projection) do assert(expected[key],"new primary projection field "..key); keys=keys+1 end
    assert(keys==4 and projection.rosterCount==100 and projection.candidateCount==10)
    assert(type(roster)=="table" and roster.members~=R.members and roster.members[1]~=R.members[1])
    roster.members[1].name="caller mutation"; roster.members[1].memberIndex=49
    projection.rows[1].color.r=-1; projection.rows[1].key="caller mutation"
    assert(R.members[1].name=="Member 1" and R.members[1].memberIndex==1)
    local fresh,freshRoster=F:GetRaidOverlayProjection()
    assert(fresh.rows[1].key=="member:1" and fresh.rows[1].color.r==1)
    assert(freshRoster.members[1].name=="Member 1" and freshRoster.members[1].memberIndex==1)
end)

Test("slot movement and member removal are visible on the next refresh", function()
    local h,S,F,P,R=Boot(100); assert(P:RefreshProjection())
    assert(P.selfSlot.id=="A" and P.selfSlot.index==1)
    R.members[1].memberIndex=31; R.revision=R.revision+1
    assert(P:RefreshProjection()); assert(P.selfSlot.id=="A" and P.selfSlot.index==31)
    assert(not P.panels.A.slots[1].shown and P.panels.A.slots[31].shown)
    table.remove(R.members,1); R.revision=R.revision+1
    assert(P:RefreshProjection()); assert(P.selfSlot==nil and P.rosterCount==99)
end)

Test("absent Recommendation retains current detached roster and empty rows", function()
    local h,S,F,P,R=Boot(100); F.Recommendation=nil
    local projection,roster=F:GetRaidOverlayProjection()
    assert(#projection.rows==0 and projection.rosterCount==100 and projection.candidateCount==0)
    assert(type(roster)=="table" and roster.count==100 and roster.members~=R.members)
    h.snapshots=0; assert(P:RefreshProjection()); assert(h.snapshots==1)
    assert(#P.displayRows==0 and #P.candidates==0 and P.activePanels.A and P.activePanels.B)
end)

Test("legacy primary-only facade falls back to a current detached roster", function()
    local h,S,F,P=Boot(100); local get=F.GetRaidOverlayProjection
    F.GetRaidOverlayProjection=function(self) local projection=get(self); return projection end
    assert(P:RefreshProjection())
    assert(h.snapshots==2 and P.activePanels.A and P.activePanels.B and P.rosterCount==100)
    assert(P.selfSlot.id=="A" and P.selfSlot.index==1)
end)

Test("stopped overlay does not request projections or copy members", function()
    local h,S,F,P=Boot(100); P.running=false
    assert(P:RefreshProjection()==false and h.snapshots==0 and h.memberRowCopies==0)
end)

Test("empty current roster clears old rows ranks slots and panel activity", function()
    local h,S,F,P,R=Boot(100); assert(P:RefreshProjection())
    R.members={}; R.byKey={}; R.revision=R.revision+1; h.snapshots=0
    assert(P:RefreshProjection()); assert(h.snapshots==1)
    assert(P.rosterCount==0 and #P.displayRows==0 and #P.candidates==0 and P.selfSlot==nil)
    assert(next(P.activePanels)==nil)
    for _,panel in pairs(P.panels) do
        assert(not panel.window.shown)
        for i=1,50 do assert(not panel.slots[i].shown and not panel.ranks[i].shown) end
    end
end)

Test("source mutations do not alter returned snapshots or current displayed facts", function()
    local h,S,F,P,R,D=Boot(100); assert(P:RefreshProjection())
    local projection,roster=F:GetRaidOverlayProjection()
    R.members[1].name="New name"; R.members[1].memberIndex=31
    D.recommendations[1].color.r=0.25
    assert(roster.members[1].name=="Member 1" and roster.members[1].memberIndex==1)
    assert(projection.rows[1].color.r==1 and P.displayRows[1].color.r==1)
    assert(P:RefreshProjection()); assert(P.displayRows[1].color.r==0.25 and P.selfSlot.index==31)
end)

Test("nested reads cannot share or poison another caller's temporary snapshot", function()
    local h,S,F,P,R,D=Boot(100)
    local get=D.GetRaidDisplayProjection; local inside=false; local nestedRoster
    D.GetRaidDisplayProjection=function(self,...)
        if not inside then
            inside=true
            local nested; nested,nestedRoster=F:GetRaidOverlayProjection()
            nestedRoster.members[1].memberIndex=49; nested.rows[1].color.r=-1
            inside=false
        end
        return get(self,...)
    end
    local projection,roster=F:GetRaidOverlayProjection()
    assert(h.snapshots==2 and roster~=nestedRoster and roster.members~=nestedRoster.members)
    assert(roster.members[1].memberIndex==1 and projection.rows[1].color.r==1)
    assert(R.members[1].memberIndex==1 and D.recommendations[1].color.r==1)
end)

local function CountLayoutCalls(ui)
    local calls={anchor=0,extent=0,font=0}
    for method,key in pairs({SetAnchor="anchor",EnsureAnchor="anchor",SetExtent="extent",EnsureExtent="extent",
        SetFontSize="font",EnsureFontSize="font"}) do
        local original, counter=ui[method],key
        ui[method]=function(...)
            calls[counter]=calls[counter]+1
            return original(...)
        end
    end
    return calls
end

Test("unchanged dual-panel layout skips geometry while each publication updates highlights and ranks", function()
    local h,S,F,P,R,D=Boot(100)
    local calls=CountLayoutCalls(S.UI)
    assert(P:RefreshProjection())
    assert(calls.anchor==312 and calls.extent==312 and calls.font==100)
    local panel=P.panels.A
    assert(panel.slots[1].x==4 and panel.slots[1].y==22 and panel.slots[26].y==226)
    local r=panel.ranks[1]
    assert(r.text=="1" and r.x==46 and r.y==23 and r.fontSize==10)
    S.UI.SetColor=function(_,widget,red) widget.red=red; return true end
    D.recommendations[1].rank=2
    D.recommendations[1].color.r=0.25
    assert(P:RefreshProjection())
    assert(r.text=="2" and panel.slots[1].red==0.25)
    assert(calls.anchor==312 and calls.extent==312 and calls.font==100,
        "unchanged layout called wrappers: "..calls.anchor.."/"..calls.extent.."/"..calls.font)
end)

Test("a rejected rank anchor retries on the next publication and then settles", function()
    local h,S,F,P=Boot(100)
    local rank=P.panels.A.ranks[1]
    assert(P:RefreshProjection() and rank.x==46)
    P.settings.rankOffsetX=7
    local attempts,reject=0,true
    for _,method in ipairs({"SetAnchor","EnsureAnchor"}) do
        local original=S.UI[method]
        S.UI[method]=function(self,widget,...)
            if widget==rank then attempts=attempts+1; if reject then return false end end
            return original(self,widget,...)
        end
    end
    assert(P:RefreshProjection() and rank.x==46 and attempts==1)
    reject=false
    assert(P:RefreshProjection() and rank.x==40 and attempts==2)
    assert(P:RefreshProjection() and attempts==2)
end)

Test("single-panel layout observes settings and restores geometry after a UI environment reset", function()
    local h,S,F,P=Boot(100)
    F.State.presentation.raid.mode="single"
    P.bindings=F:GetEffectivePanelBindings()
    local environment,invalidations=1,0
    S.Layout={GetUiEnvironmentRevision=function() return environment end}
    S.UI.InvalidateNativeState=function() invalidations=invalidations+1 end
    assert(P:RefreshProjection() and not P.panels.B.window.shown)
    local rank=P.panels.A.ranks[1]
    P.settings.rankCorner,P.settings.rankFontSize=4,13
    assert(P:RefreshProjection())
    assert(rank.x==40 and rank.y==38 and rank.width==26 and rank.height==17 and rank.fontSize==13)
    rank.x,rank.fontSize=0,nil
    environment=2
    assert(P:RefreshProjection() and rank.x==40 and rank.fontSize==13)
    assert(invalidations>0)
end)

Test("calibration drag keeps the native lease until stop and can restore unchanged saved geometry", function()
    local h,S,F,P=Boot(100)
    F.State.presentation.raid.calibration=true
    P.settings=F:GetPresentationProjection("raid")
    local panel=P.panels.A
    local root=panel.window
    local leased=false
    S.UI.BeginNativeGeometryLease=function(_,widget)
        assert(widget==root and not leased); leased=true; return true
    end
    S.UI.EndNativeGeometryLease=function(_,widget)
        assert(widget==root and leased); leased=false; return true
    end
    S.Layout={GetWindowLogicalRect=function(_,widget)
        return widget.x,widget.y,widget.width,widget.height,{effectiveScale=1}
    end}
    F.Commands.SetRaidPanelRect=function(_,id,rect)
        assert(id=="A" and rect.x==300 and not leased)
        return false,"test save rejected"
    end
    assert(P:RefreshProjection() and root.x==0)
    local calls=CountLayoutCalls(S.UI)
    assert(root.events.OnDragStart() and leased)
    root.x=300
    assert(P:RefreshProjection() and root.x==300 and leased and calls.anchor==0)
    assert(root.events.OnDragStop() and root.x==0 and not leased)
    local anchors=calls.anchor
    assert(anchors>0 and P:RefreshProjection() and calls.anchor==anchors)
end)

local function UseStrictContent(S, P)
    local ui = S.UI
    S.UI = {}
    dofile("ui/rs_ui_framework.lua")
    local strict = S.UI
    S.UI = ui
    for _, name in ipairs({"SetVisible", "EnsureVisible", "NativeVisibleReadback", "ReleaseFocusWithin", "DisarmInputWithin",
        "SetColor", "EnsureColor", "SetText", "EnsureText", "AdoptInputDraftText", "InvalidateNativeState"}) do
        ui[name] = strict[name]
    end
    local function Visible(widget)
        return widget.shown == true and (widget.parent == nil or widget.parent == UIParent or widget.parent.shown == true)
    end
    local function Color(widget, r, g, b, a)
        widget.red, widget.green, widget.blue, widget.alpha = r, g, b, a
    end
    for _, panel in pairs(P.panels) do
        panel.window.IsVisible = Visible
        panel.calibrationBg.IsVisible, panel.calibrationBg.SetColor = Visible, Color
        panel.title.IsVisible = Visible
        for _, border in ipairs(panel.borders) do border.IsVisible, border.SetColor = Visible, Color end
        for i, slot in ipairs(panel.slots) do
            slot.IsVisible, slot.SetColor = Visible, Color
            panel.ranks[i].IsVisible, panel.calibrationLabels[i].IsVisible = Visible, Visible
            panel.ranks[i].style = {SetColor=Color}
        end
    end
end

Test("warm 100-member refresh and animation skip unchanged child wrappers and repeated slot mapping", function()
    local h,S,F,P=Boot(100)
    UseStrictContent(S,P)
    P.settings.effectMode=3
    h.ms=1200
    assert(P:RefreshProjection())
    local counts={visible=0,color=0,text=0,maps=0,raises=0}
    for method, key in pairs({SetVisible="visible",EnsureVisible="visible",SetColor="color",EnsureColor="color",SetText="text",EnsureText="text"}) do
        local original, kind=S.UI[method],key
        S.UI[method]=function(...)
            counts[kind]=counts[kind]+1
            return original(...)
        end
    end
    local map=P.GetOverlaySlot
    function P:GetOverlaySlot(row) counts.maps=counts.maps+1;return map(self,row) end
    for _, panel in pairs(P.panels) do panel.window.Raise=function()counts.raises=counts.raises+1 end end
    assert(P:RefreshProjection())
    print(string.format("HEALER_RAID_WARM members=100 visibility=%d color=%d text=%d slot_maps=%d", counts.visible,counts.color,counts.text,counts.maps))
    assert(counts.visible==2 and counts.color==0 and counts.text==0 and counts.maps==200 and counts.raises==2)
    counts.maps,counts.color=0,0
    assert(P:AnimateTick() and counts.maps==0 and counts.color==0)
    h.ms=1500
    assert(P:AnimateTick() and counts.maps==0 and counts.color==10)
    assert(math.abs(P.panels.A.slots[1].alpha-0.7*0.48)<0.00001 and P.panels.A.ranks[1].text=="1")
    P.locateUntil=2000
    assert(P:RefreshHighlights(1500) and P.panels.A.slots[1].alpha==0.95 and counts.maps==0)
    assert(P:RefreshHighlights(2000) and P.panels.A.slots[1].red==1 and counts.maps==0)
end)

Test("rejected child text color and false-returning hide retry and settle", function()
    local h,S,F,P,R,D=Boot(100)
    UseStrictContent(S,P)
    assert(P:RefreshProjection())
    local slot,rank=P.panels.A.slots[1],P.panels.A.ranks[1]
    local setColor,setText,show=slot.SetColor,rank.SetText,rank.Show
    local reject,colors,texts,hides=true,0,0,0
    function slot:SetColor(...)
        colors=colors+1
        if reject then return false end
        return setColor(self,...)
    end
    function rank:SetText(...)
        texts=texts+1
        if reject then return false end
        return setText(self,...)
    end
    function rank:Show(visible)
        if visible==false then
            hides=hides+1
            if reject then return false end
        end
        show(self,visible)
        return visible
    end
    D.recommendations[1].rank,D.recommendations[1].color.r=2,0.25
    assert(P:RefreshProjection() and colors==1 and texts==1 and rank.text=="1" and slot.red==1)
    reject=false
    assert(P:RefreshProjection() and colors==2 and texts==2 and rank.text=="2" and slot.red==0.25)
    assert(P:RefreshProjection() and colors==2 and texts==2)
    P.settings.showRanks=false;reject=true
    assert(P:RefreshProjection() and hides==1 and rank.shown==true)
    reject=false
    P.activePanels.A=false
    assert(P:RefreshHighlights() and hides==2 and rank.shown==false)
    assert(P:RefreshHighlights() and hides==2)
    P.settings.showRanks=true
    assert(P:RefreshProjection() and rank.shown==true)
    P.settings.showRanks=false;P.activePanels.A=false;reject=true
    assert(P:RefreshHighlights() and hides==3 and rank.shown==true)
    assert(P:RefreshHighlights() and hides==3)
    P.activePanels.A=true;reject=false
    assert(P:RefreshHighlights() and hides==4 and rank.shown==false)
end)

Test("animation and publication restore child content after a UI generation change", function()
    local h,S,F,P=Boot(100)
    UseStrictContent(S,P)
    P.settings.effectMode=3
    P.settings.rankAlpha=0.75
    h.ms=1200
    local revision=1
    S.Layout={GetUiEnvironmentRevision=function() return revision end}
    assert(P:RefreshProjection())
    local panel=P.panels.A
    local slot,rank=panel.slots[1],panel.ranks[1]
    assert(slot.alpha==0.7 and rank.style.alpha==0.75 and rank.text=="1")
    slot.alpha,rank.style.alpha,rank.text=-1,-1,""
    revision=2
    assert(P:AnimateTick() and slot.alpha==0.7)
    assert(P:RefreshProjection() and rank.style.alpha==0.75 and rank.text=="1")
    slot.alpha,rank.style.alpha,rank.text=-1,-1,""
    S.Generation=S.Generation+1
    assert(P:RefreshHighlights() and slot.alpha==0.7 and rank.style.alpha==0.75 and rank.text=="1")
end)

print(string.format("HEALER ROSTER RESULT %d passed / %d failed",passed,failed))
if failed>0 then os.exit(1) end
