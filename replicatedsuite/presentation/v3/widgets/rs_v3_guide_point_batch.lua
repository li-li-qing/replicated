-- RU 拍卖图表用一个 Line 提交多条独立线段。每点画一小段，屏外缺口两侧不会被连起来。
if not ReplicatedSuite or ReplicatedSuite.BootError then return end
local S=ReplicatedSuite
S.UIV3=S.UIV3 or {}
local B={}
S.UIV3.GuidePointBatch=B

-- 一组标签整体平移时，旧客户端可能接受相对锚点，却不随首点移动。
-- 首点更新后、其余点改写前，只抽查一个仍处于上帧相对位置的点。用宿主核对绝对
-- 位置，避免把相对坐标缓存命中当成跟随成功。每组在当前 UI 环境只验证一次。
function B:FollowRoot(pool,host)
    local first=pool[1]
    local state=first.renderState or first
    if state.follows==false then return nil end
    if state.follows or not S.UI.NativeAnchorMatches then return first end
    if not state.probeX then
        state.probeX,state.probeY=state.x,state.y
        return first
    end
    -- 小于读回误差的移动不足以验证跟随。累计到足够区分时再读。
    if math.abs(state.x-state.probeX)<3 and math.abs(state.y-state.probeY)<3 then return first end
    local dot=pool[2]
    local child=dot and (dot.renderState or dot)
    if child and child.visible and child.anchorParent==first.root then
        local matches,known=S.UI:NativeAnchorMatches(dot.root,host,state.x+child.x,state.y+child.y)
        state.follows=known and matches==true or false
        if not state.follows then return nil end
    else
        state.probeX,state.probeY=state.x,state.y
    end
    return first
end

local function Accepted(widget,method,...)
    local fn=widget[method]
    if type(fn)~="function" then return false end
    local ok,result=pcall(fn,widget,...)
    return ok and result~=false
end

local function HideSlot(slot)
    if slot.visible==false then return true end
    if S.UI:EnsureVisible(slot.widget,false,slot.owner)~=true then return false end
    if S.UI.NativeVisibleReadback then
        local shown,known=S.UI:NativeVisibleReadback(slot.widget)
        if known and shown then
            if S.UI.InvalidateNativeState then S.UI:InvalidateNativeState(slot.widget,"visible") end
            return false
        end
    end
    slot.visible=false
    return true
end

function B:Hide(state)
    if not state then return true end
    local ok=true
    for i=1,math.min(state.activeCount,#state.slots) do
        if not HideSlot(state.slots[i]) then ok=false end
    end
    if ok then state.activeCount=0 end
    return ok
end

-- nil 时走标签路径。false 表示旧图层尚未成功隐藏，不能叠画新旧两套。
function B:Open(presenter,key,host,w,h,ox,oy,revision,count)
    if not host then return nil end
    local state=presenter[key]
    if not state then
        state={slots={},activeCount=0,host=host,key=key,owner=presenter.owner}
        presenter[key]=state
        if not S.NativeObjectFactory or type(S.NativeObjectFactory.CreateChild)~="function"
            or type(host.CreateChildWidget)~="function" then state.failure="line unavailable" end
    end
    if state.revision~=revision then
        for _,slot in ipairs(state.slots) do
            slot.visible,slot.width,slot.r,slot.thickness=nil,nil,nil,nil
            slot.dirty=true
            if S.UI.InvalidateNativeState then S.UI:InvalidateNativeState(slot.widget) end
        end
        state.usedLabels=state.hasLabels
        state.activeCount=#state.slots
        state.revision=revision
    end
    if state.failure or not w or not h or w<=1 or h<=1 then
        if self:Hide(state) then
            state.usedLabels,state.hasLabels=true,true
            return nil
        end
        return false
    end
    for index=count+1,math.min(state.activeCount,#state.slots) do
        if not HideSlot(state.slots[index]) then return false end
    end
    state.activeCount=count
    state.w,state.h,state.ox,state.oy=w,h,ox,oy
    return state
end

function B:Group(state,index,fontSize)
    local slot=state.slots[index]
    if not slot then
        local widget,err=S.NativeObjectFactory:CreateChild(state.host,"line",S.PhysicalId(state.key.."_"..index),0,false)
        if not widget then state.failure=err or "line creation rejected";return nil end
        slot={widget=widget,owner=state.owner,points={},visible=false}
        state.slots[index]=slot
        if not S.UI:EnsurePickable(widget,false,state.owner) then state.failure="line hit test";return nil end
    end
    -- 原字号描述的是整行字高；点的墨迹只占其中一部分。
    local width=math.max(2,math.floor(fontSize*0.15+0.5))
    slot.count,slot.halfWidth,slot.nextThickness=0,width/2,width
    return slot
end

-- 输入保持旧标签在宿主内取整后的坐标。Line 的 Y 从控件底部向上。
function B:Point(slot,x,y,state)
    x,y=x+state.ox,state.h-(y+state.oy)
    local i=slot.count+1
    slot.count=i
    local entry=slot.points[i]
    if not entry then entry={};slot.points[i]=entry end
    local left,right=x-slot.halfWidth,x+slot.halfWidth
    if entry.beginX~=left or entry.endX~=right or entry.beginY~=y then
        entry.beginX,entry.endX,entry.beginY,entry.endY=left,right,y,y
        slot.dirty=true
    end
end

function B:Submit(state,slot,r,g,b,a)
    local widget=slot.widget
    local count=slot.count
    for i=#slot.points,count+1,-1 do slot.points[i]=nil;slot.dirty=true end
    if count==0 then
        if HideSlot(slot) then return true end
        state.failure="line hide";return false
    end
    if slot.width~=state.w or slot.height~=state.h or slot.ox~=state.ox or slot.oy~=state.oy then
        if not Accepted(widget,"SetExtent",state.w,state.h)
            or S.UI:EnsureAnchor(widget,state.host,-state.ox,-state.oy,state.owner)~=true then
            state.failure="line extent or anchor";return false
        end
        slot.width,slot.height,slot.ox,slot.oy=state.w,state.h,state.ox,state.oy
    end
    if slot.thickness~=slot.nextThickness then
        if not Accepted(widget,"SetLineThickness",slot.nextThickness) then state.failure="SetLineThickness";return false end
        slot.thickness=slot.nextThickness
    end
    if slot.r~=r or slot.g~=g or slot.b~=b or slot.a~=a then
        if not Accepted(widget,"SetLineColor",r,g,b,a) then state.failure="SetLineColor";return false end
        slot.r,slot.g,slot.b,slot.a=r,g,b,a
    end
    if slot.dirty then
        if not Accepted(widget,"ClearPoints") or not Accepted(widget,"SetPoints",slot.points) then
            state.failure="line point submission";return false
        end
        state.uploads=(state.uploads or 0)+1
        slot.dirty=false
    end
    if slot.visible~=true then
        if S.UI:EnsureVisible(widget,true,state.owner)~=true then state.failure="line show";return false end
        slot.visible=true
    end
    return true
end
