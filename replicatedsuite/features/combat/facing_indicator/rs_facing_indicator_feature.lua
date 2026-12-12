-- Replicated Suite · 朝向指示功能入口
-- 作者：Replicated
-- QQ群：1104129461
-- 当前目标正面/背面可视提示的独立 Feature。
-- Native 坐标/角度/深度归属 ScreenProjectionV3，几何与配置归属本 Feature，UI 只消费 detached 帧。
-- 仅观察 target，不枚举附近单位、不推断技能背击范围；存档不包含目标、角度或投影结果。
if ReplicatedSuite == nil or ReplicatedSuite.BootError ~= nil then return end
local S = ReplicatedSuite
local Factory = S.FeatureSliceFactory
if type(Factory) ~= "table" then error("FeatureSliceFactory unavailable for combat_facing_indicator") end
local TASK, INTERVAL, COUNT = "v3_facing_indicator_refresh", 16, 17
-- 侧显示属于本 Feature 永久设置；旧存档缺字段时两侧默认开，
-- 明确 false 必须原样回读，不能以 and/or fallback 把用户关闭意图恢复成 true；数值校准不改。
-- refreshMs只属于绘制采样设置，旧配置默认16ms；实际调度不能再忽略玩家保存的间隔。
local DEFAULT = { radius=2, arcDegrees=90, pointSize=4, opacity=0.85, angleOffset=-90, showFront=true, showBack=true, refreshMs=16 }
local LIMITS = { radius={0.5,50}, arcDegrees={20,160}, pointSize={2,10}, opacity={0.1,1}, angleOffset={-180,180}, refreshMs={1,60000} }
local SIDES = { {key="front",setting="showFront",label="正面",color={1,0.28,0.22},sign=1}, {key="back",setting="showBack",label="背面",color={0.25,1,0.4},sign=-1} }
local COARSE_COUNT=(COUNT+1)/2
local SIDE_PREFIX=COARSE_COUNT+1 -- 九个奇数序号弧点及文字，包含中心方向和两端。
local DUAL_PREFIX=2*SIDE_PREFIX

local function SelectArcDetails(options,points,scale,shiftX,shiftY,width,height)
    if not width or not height then return nil end -- 无视口依据时保留全部候选点。
    local gap=options.maxArcGap
    -- 同一批的平移/比例一致，把边缘带换到投影坐标后，端点只需判断一次。
    local margin=gap/scale
    local limit=margin*margin
    local left,right=(gap-shiftX)/scale,(width-gap-shiftX)/scale
    local top,bottom=(gap-shiftY)/scale,(height-gap-shiftY)/scale
    local outerLeft,outerRight=(-gap-shiftX)/scale,(width+gap-shiftX)/scale
    local outerTop,outerBottom=(-gap-shiftY)/scale,(height+gap-shiftY)/scale
    local selected,count={},0
    for side=0,1 do
        local previous,previousEdge
        for i=1,COARSE_COUNT do
            local point=points[side*SIDE_PREFIX+i]
            local atEdge=true -- 无投影的端点只影响和它相接的段。
            if point and point.visible then
                local x,y=point.x,point.y
                atEdge=(x<left or y<top or x>right or y>bottom)
                    and x>=outerLeft and y>=outerTop and x<=outerRight and y<=outerBottom
            end
            if i>1 then
                local needed=previousEdge or atEdge
                if not needed then
                    local dx,dy=point.x-previous.x,point.y-previous.y
                    needed=dx*dx+dy*dy>limit
                end
                if needed then
                    count=count+1
                    selected[count]=DUAL_PREFIX+side*(COARSE_COUNT-1)+i-1
                end
            end
            previous,previousEdge=point,atEdge
        end
    end
    if count==2*(COARSE_COUNT-1) then return nil end
    return selected
end

-- 非有限数是输入错误；归一只在配置读入/显式事务进行，不在高频路径回写 State。
local function Finite(value)
    local n=tonumber(value)
    if n==nil or n~=n or n==math.huge or n==-math.huge then return nil end
    return n
end
local function Normalize(key, value)
    if type(DEFAULT[key])=="boolean" then
        if type(value)=="boolean" then return value end
        return DEFAULT[key]
    end
    local n=Finite(value) or DEFAULT[key]
    n=math.max(LIMITS[key][1],math.min(LIMITS[key][2],n))
    if key=="pointSize" or key=="refreshMs" then n=math.floor(n) end
    return n
end
local function Frame(feature, rows, status, reason)
    feature.FrameStatus={ status=status, reason=reason, at=S.NowMs and S.NowMs() or 0 }
    return rows,status,reason
end
local function Clear(feature)
    -- 最后租约/停用释放任务及纯数学工作区，同时发布空帧，不能留上一目标的箭头。
    if S.Scheduler then S.Scheduler:RemoveTask(TASK) end
    feature.Geometry,feature.LastBatch,feature.MetricFacts=nil,nil,nil
    feature.Authority.rows,feature.Authority.status,feature.Authority.error={},"idle",nil
    feature.Authority.revision=feature.Authority.revision+1
    if S.Events then S.Events:Publish(feature.UpdateTopic,feature.Authority.revision,"quiesce") end
end
local function Geometry(feature)
    local g=feature.Geometry
    -- 单侧 18 点；双侧 20 个基础点，每段可再投影原弧线上的一个中点。
    -- 不在 Presenter 先算/再丢弃隐藏侧，避免视觉关闭但 Native/数学/复制工作量仍保持双侧。
    if g and g.arcDegrees==feature.State.arcDegrees and g.showFront==feature.State.showFront and g.showBack==feature.State.showBack then return g end
    g={ arcDegrees=feature.State.arcDegrees, showFront=feature.State.showFront,showBack=feature.State.showBack,directions={},world={},sides={},offsetX={},offsetY={} }
    for _,side in ipairs(SIDES)do if feature.State[side.setting]==true then g.sides[#g.sides+1]=side end end
    local half=feature.State.arcDegrees*math.pi/360
    for i=1,COUNT do
        local a=-half+2*half*(i-1)/(COUNT-1)
        g.directions[i]={x=math.cos(a),y=math.sin(a)}
    end
    for i=1,#g.sides*(COUNT+1) do g.world[i]={x=0,y=0,z=0} end
    if #g.sides==2 then
        -- 基础点和补点共用同一组世界坐标；单侧保持原来的顺序与密度。
        g.sampleOrder,g.denseIndices={},{}
        for side=0,1 do
            local start=side*(COUNT+1)
            for i=1,COUNT,2 do
                g.sampleOrder[#g.sampleOrder+1]=g.world[start+i]
                g.denseIndices[start+i]=#g.sampleOrder
            end
            g.sampleOrder[#g.sampleOrder+1]=g.world[start+COUNT+1]
        end
        for side=0,1 do
            local start=side*(COUNT+1)
            for i=2,COUNT,2 do
                g.sampleOrder[#g.sampleOrder+1]=g.world[start+i]
                g.denseIndices[start+i]=#g.sampleOrder
            end
        end
    end
    feature.Geometry=g
    return g
end
local function ClearNativeProbe(geometry)
    if geometry then geometry.nativeProbeIndex,geometry.nativeProbeTargetId=nil,nil end
end

local F=Factory.NewFeature("combat_facing_indicator", {
    apiDependencies={"X2Unit:GetTargetUnitId","X2Unit:GetUnitWorldPositionByTarget","X2Unit:GetUnitScreenPosition","X2Unit:UnitDistance"},
    state=Factory.Copy(DEFAULT), default=Factory.Copy(DEFAULT), observationContractVersion=1,
    apply=function(value,state)
        value=type(value)=="table" and value or {}
        for key in pairs(DEFAULT) do state[key]=Normalize(key,value[key]) end -- 直接读取字段，不能经 or nil 丢掉 false。
        return true
    end,
    event="TARGET_CHANGED",
    onEvent=function(feature)
        ClearNativeProbe(feature.Geometry)
        return feature.Authority:Refresh("target_changed")
    end,
    reconcileDemand=function(feature,before,after)
        local b,a=tonumber(before and before.count) or 0,tonumber(after and after.count) or 0
        if b<=0 and a>0 then
            if S.Scheduler==nil or type(S.Scheduler.AddHighFrequencyTask)~="function" then return false,"正背面刷新 Scheduler 不可用" end
            -- 仅一个共享 Scheduler 高频任务；无目标仍可等待下一目标，关闭/无租约立即停。
            local added=S.Scheduler:AddHighFrequencyTask(TASK,feature.State.refreshMs or INTERVAL,function()
                if feature.enabled~=true or (tonumber(feature.consumerCount) or 0)<=0 then return true end
                local ok,err=xpcall(function()return feature.Authority:Refresh("visual_tick")end,S.SafeTraceback)
                if not ok then
                    -- 采样异常必须清空当前画面；不撤销任务，下一帧可自行恢复，限速输出诊断。
                    feature.Authority.rows,feature.Authority.status,feature.Authority.error={},"unavailable",tostring(err)
                    feature.Authority.revision=feature.Authority.revision+1
                    if S.Events then S.Events:Publish(feature.UpdateTopic,feature.Authority.revision,"visual_tick_error") end
                    if S.DiagnosticsManager and type(S.DiagnosticsManager.WarnRateLimited)=="function" then
                        S.DiagnosticsManager:WarnRateLimited("facing_indicator","REFRESH_FAILED",5000,"正背面采样失败，已隐藏旧标记",{error=tostring(err)})
                    end
                end
                return true
            end,false,feature,"P1",1)
            if added~=true then return false,"正背面刷新任务创建失败" end
            if type(S.Scheduler.SetTaskModule)=="function" then S.Scheduler:SetTaskModule(TASK,feature.Id) end
        elseif b>0 and a<=0 then Clear(feature) end
        return true
    end,
    onDisable=function(feature) Clear(feature);return true end,
    read=function(feature)
        -- Feature 关闭/无 Consumer 时禁止读游戏；GetProjection/设置页读取不触发采样。
        if feature.enabled~=true or (tonumber(feature.consumerCount) or 0)<=0 then return Frame(feature,{},"idle") end
        -- 即使其他调用方暂时仍持有租约，两侧关闭也不读目标/镜头；显示租约会在同次设置事件释放。
        if feature.State.showFront~=true and feature.State.showBack~=true then return Frame(feature,{},"idle","正面和背面均已隐藏") end
        local service=S.Services and S.Services.ScreenProjectionV3
        if type(service)~="table" or type(service.GetUnitPose)~="function" then return Frame(feature,{},"unavailable","目标朝向服务不可用") end
        local okId,id,idErr=Factory.Call("X2Unit:GetTargetUnitId",nil,"GetTargetUnitId")
        local g=feature.Geometry
        if g and (not okId or g.nativeProbeTargetId~=id) then ClearNativeProbe(g) end
        if not okId then return Frame(feature,{},"unavailable",idErr) end
        if id==nil or id=="" or id==0 then return Frame(feature,{},"empty","当前没有目标") end
        local sx,_,_,screenErr=service:ProjectUnit("target")
        if sx==nil then return Frame(feature,{},"unavailable",screenErr) end
        local pose,poseErr=service:GetUnitPose("target",true)
        if pose==nil then return Frame(feature,{},"unavailable",poseErr) end
        local px,py,pz,playerErr=service:GetUnitWorldPosition("player",true)
        if px==nil then return Frame(feature,{},"unavailable",playerErr) end
        -- 米标定复用共享 500ms 有界事实；两种世界指引共享比例，不能另写第二套倍数。
        local metric=service:GetRangeMetricCalibration({anchorUnit="player",targetUnit="target",
            anchorWorld={x=px,y=py,z=pz},targetWorld=pose,intervalMs=500,aspectSafeCamera=true,worldZOffset=0.1})
        feature.MetricFacts=metric
        local radius=feature.State.radius*(Finite(metric.worldUnitsPerMeter) or 1)
        local angle=pose.angle+feature.State.angleOffset*math.pi/180
        g=Geometry(feature)
        -- 两侧互为镜像。只在方向或米半径变化时计算弧线偏移，屏幕投影始终使用本帧姿态。
        local shapeChanged=angle~=g.angle or radius~=g.radius
        if shapeChanged then
            local fx,fy=math.cos(angle),math.sin(angle)
            for i,d in ipairs(g.directions) do
                g.offsetX[i]=(fx*d.x-fy*d.y)*radius
                g.offsetY[i]=(fy*d.x+fx*d.y)*radius
            end
            g.offsetX[COUNT+1],g.offsetY[COUNT+1]=fx*radius*1.3,fy*radius*1.3
            g.angle,g.radius=angle,radius
        end
        local z=pose.z+0.1
        -- 世界点只随目标几何变化；镜头转动或缩放仍在下面用新投影采样。
        if shapeChanged or pose.x~=g.centerX or pose.y~=g.centerY or z~=g.centerZ then
            for sideIndex,side in ipairs(g.sides) do
                local offset=(sideIndex-1)*(COUNT+1)
                for i=1,COUNT+1 do
                    local w=g.world[offset+i]
                    w.x=pose.x+side.sign*g.offsetX[i]
                    w.y=pose.y+side.sign*g.offsetY[i]
                    w.z=z
                end
            end
            g.centerX,g.centerY,g.centerZ=pose.x,pose.y,z
        end
        -- 前弧/后弧/文字同批投影，同一帧源；相机 fallback 使用与范围辅助同源的玩家
        -- 锚点，不能把目标的头顶 screen 点直接当脚底。目标切换时不共用范围圆锚点稳定器。
        -- 先查上一批失败的点；若恢复，服务仍在当前帧验证整批，按输入顺序输出。
        local options={easyPullCompat=true,rigidBatch=true,aspectSafeCamera=true,
            anchorUnit="player",anchorWorld={x=px,y=py,z=pz+0.1},metricScreenScale=metric.projectionScale,nativeProbeIndex=g.nativeProbeIndex}
        if g.sampleOrder then
            options.samplePrefix,options.selectDetail=DUAL_PREFIX,SelectArcDetails
            options.maxArcGap=2*feature.State.pointSize
        end
        local projected,_,batch=service:ProjectWorldBatch(g.sampleOrder or g.world,options)
        g.nativeProbeIndex=type(batch)=="table" and batch.nativeFailureIndex or nil
        g.nativeProbeTargetId=id
        feature.LastBatch=batch
        -- 相机 fallback 若未成功对齐已验证的玩家屏幕锚点，则不能把未校准位置画成脚底。
        -- 保持失败时隐藏和下帧自动重试；Native 整批成功无需这个 fallback 平移校验。
        if type(batch)=="table" and batch.rigidSource=="camera" and batch.calibrationStatus~="applied" then
            return Frame(feature,{},"unavailable","正背面相机锚点暂不可用")
        end
        local okAfter,afterId=Factory.Call("X2Unit:GetTargetUnitId",nil,"GetTargetUnitId")
        if not okAfter or afterId~=id then
            ClearNativeProbe(g)
            return Frame(feature,{},"empty","目标已切换，丢弃旧帧")
        end
        local rows,anyVisible={},false
        for sideIndex,side in ipairs(g.sides) do
            local base=(sideIndex-1)*SIDE_PREFIX
            local start=(sideIndex-1)*(COUNT+1)
            local labelIndex=g.sampleOrder and base+SIDE_PREFIX or COUNT+1
            local row={key=side.key,label=side.label,color=side.color,points={},labelPoint=projected and projected[labelIndex]}
            if row.labelPoint and row.labelPoint.visible==true then anyVisible=true end
            for i=1,COUNT do
                local index=g.denseIndices and g.denseIndices[start+i] or i
                local point=projected and projected[index]
                if point then
                    row.points[#row.points+1]=point
                    if point.visible==true then anyVisible=true end
                end
            end
            rows[#rows+1]=row
        end
        if not anyVisible then return Frame(feature,{},"unavailable","正背面标记投影不可见") end
        return Frame(feature,rows,"ready")
    end,
    projection=function(feature) return {enabled=feature.enabled==true,settings=Factory.Copy(feature.State),frame=feature.FrameStatus} end,
    commands={SetValue=function(feature,key,value)
        value=Finite(value) -- 精确输入可能是数字字符串，后续范围比较统一使用已验证 number。
        if LIMITS[key]==nil or value==nil then return false,"正背面设置值无效" end
        if value<LIMITS[key][1] or value>LIMITS[key][2] then return false,"设置值超出允许范围" end
        local ok,err=Factory.PersistStateMutation(feature,"facing_setting_"..key,function(state)state[key]=Normalize(key,value);return true end)
        if ok then
            if key=="refreshMs" and S.Scheduler and type(S.Scheduler.SetTaskInterval)=="function" then S.Scheduler:SetTaskInterval(TASK,feature.State.refreshMs,true) end
            feature:Refresh("settings_changed")
        end
        return ok,err
    end,SetSideEnabled=function(feature,side,value)
        local key=side=="front" and "showFront" or (side=="back" and "showBack" or nil)
        if not key or type(value)~="boolean" then return false,"正背面显示开关无效" end
        local ok,err=Factory.PersistStateMutation(feature,"facing_side_"..side,function(state)state[key]=value;return true end)
        -- 无消费者时也发布一次只读设置帧，让重新开启一侧立即握手；不能依赖下一次1秒
        -- watchdog 或页面私自 Acquire。Authority 的 idle 路径不读 Native，写保护拒绝时不改变租约。
        if ok then feature.Authority:Refresh("settings_changed") end
        return ok,err
    end},
})
-- 只公开设置契约与只读现有诊断；不在诊断路径 AcquireConsumer 或读 Native。
F.Limits=Factory.Copy(LIMITS)
F.DefaultAngleOffset=DEFAULT.angleOffset
F.FacingIndicatorContractVersion=2 -- 契约增加两侧独立开关；原 Store ID/Schema 与数值设置保持兼容。
local function RenderPoint(point)
    if type(point)~="table" then return nil end
    return {x=point.x,y=point.y,visible=point.visible}
end

function F:GetRenderProjection(format)
    -- 绘制只复制当前屏幕坐标/显隐/样式，去掉逐点深度、
    -- 来源与页面诊断字段。每次返回独立小表，不缓存目标事实，不采样Native、不授予Authority引用。
    local snapshot={revision=self.Authority.revision,status=self.Authority.status,error=self.Authority.error,
        settings={pointSize=self.State.pointSize,opacity=self.State.opacity},rows={}}
    for _,row in ipairs(self.Authority.rows or {}) do
        local count=math.min(COUNT,#row.points)
        local view={key=row.key,label=row.label,color={row.color[1],row.color[2],row.color[3]}}
        if format=="packed" then
            -- 显隐为每点第三项，显式保留点数；被遮挡的点不必有 x/y。
            local xyv={}
            for i=1,count do
                local point=row.points[i]
                if type(point)=="table" then
                    local offset=3*(i-1)
                    xyv[offset+1],xyv[offset+2],xyv[offset+3]=point.x,point.y,point.visible
                end
            end
            view.pointXYV,view.pointCount=xyv,count
            local label=row.labelPoint
            if type(label)=="table" then view.labelX,view.labelY,view.labelVisible=label.x,label.y,label.visible end
        else
            local points={}
            for i=1,count do points[i]=RenderPoint(row.points[i]) end
            view.points,view.labelPoint=points,RenderPoint(row.labelPoint)
        end
        snapshot.rows[#snapshot.rows+1]=view
    end
    return snapshot
end
function F:GetSideVisibility()
    -- Presenter 生命周期只读此设置投影；不复制世界帧、不采样 Native、不授予业务写权限。
    return self.State.showFront==true,self.State.showBack==true
end
if S.ModuleDiagnosticsHub and type(S.ModuleDiagnosticsHub.RegisterProvider)=="function" then
    S.ModuleDiagnosticsHub:RegisterProvider(F.Id,"facing_projection",function()
        return {frame=Factory.Copy(F.FrameStatus),batch=Factory.Copy(F.LastBatch),metric=Factory.Copy(F.MetricFacts),consumerCount=F.consumerCount}
    end)
end
