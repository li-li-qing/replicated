-- Replicated Suite · 共享屏幕投影
-- 作者：Replicated
-- QQ群：1104129461
-- 共用单位/世界投影读取，节奏由各 Feature 的 Demand 决定；游戏 API 统一经 S.Api。
if ReplicatedSuite == nil or ReplicatedSuite.BootError ~= nil then return end
local S = ReplicatedSuite
S.Services = S.Services or {}
S.Services.ScreenProjectionV3 = S.Services.ScreenProjectionV3 or {}
local P = S.Services.ScreenProjectionV3
-- 直接使用 Native 屏幕坐标，不额外缩放或按视口拒绝，只按非正 depth 剔除后方。
-- rp_api.lua 和 easypull.lua 均直接锚到 UIParent；逻辑视口启发式曾与 RU 空间冲突，产生大量假失败。
P.version = 19
P.NativeScreenIndependentWorldContractVersion = 1
P.NativeDepthVetoContractVersion = 1
P.presentationBoundary = "service_only"
P.EasyPullWorldToScreenContractVersion = 3
P.RangeMetricCalibrationContractVersion = 1
P.RangeMetricScreenScaleContractVersion = 1
P.RangeRigidBatchContractVersion = 1
P.RangeAnchorStabilityContractVersion = 1
P.RangeAspectSafeCameraContractVersion = 1
P.RangeProjectionStabilityContractVersion = 1
P.RangeCameraPlaneFactsContractVersion = 1
P.UiParentScreenCoordinateContractVersion = 1
P.presentationDebt = nil
P.metrics = P.metrics or { unitReads=0, worldReads=0, distanceReads=0, nativeProjects=0, cameraProjects=0, cameraBatches=0, failures=0,
    unitBatches=0, behindCameraRejects=0, nativeScaleReconciles=0, nativeConsistencyFallbacks=0, worldAliasGuards=0, nativeCameraFallbacks=0,
    rangeMetricSamples=0, rangeMetricAccepted=0, rangeProjectionScaleAccepted=0 }
P.metrics.failuresByReason = P.metrics.failuresByReason or {}

local function N(v) v=tonumber(v); if v==nil or v~=v or v==math.huge or v==-math.huge then return nil end; return v end

-- 只在玩家和镜头静止时平滑 Native 锚点抖动。移动时沿用旧平移差会使圆心落后数帧。
function P:_StabilizeRangeAnchorOffset(frame, rawDx, rawDy, ax, ay, az)
    rawDx,rawDy=N(rawDx),N(rawDy)
    if type(frame)~="table" or rawDx==nil or rawDy==nil then return rawDx,rawDy,nil end
    local state=type(self.rangeAnchorStabilizer)=="table" and self.rangeAnchorStabilizer or nil
    if state==nil then
        state={samples={}}
        self.rangeAnchorStabilizer=state
    end
    local now=S.NowMs and math.max(0,N(S.NowMs()) or 0) or 0
    local count=state.sampleCount or 0
    if count>0 and (state.ax~=ax or state.ay~=ay or state.az~=az
        or state.cx~=frame.cx or state.cy~=frame.cy or state.cz~=frame.cz
        or state.fx~=frame.fx or state.fy~=frame.fy or state.fz~=frame.fz
        or state.width~=frame.screenW or state.height~=frame.screenH or state.focal~=frame.focal
        or math.abs(rawDx-state.stableDx)>12 or math.abs(rawDy-state.stableDy)>12
        or now<state.lastAt or now-state.lastAt>500) then
        count=0
    end
    state.ax,state.ay,state.az=ax,ay,az
    state.cx,state.cy,state.cz=frame.cx,frame.cy,frame.cz
    state.fx,state.fy,state.fz=frame.fx,frame.fy,frame.fz
    state.width,state.height,state.focal=frame.screenW,frame.screenH,frame.focal
    -- 固定六个槽。重置后从第一个槽重新写入，不为每个移动帧创建新表。
    local samples=state.samples
    local index=count==0 and 1 or (state.index%6+1)
    local sample=samples[index]
    if not sample then sample={};samples[index]=sample end
    sample.x,sample.y=rawDx,rawDy
    count=math.min(6,count+1)
    local sx,sy=0,0
    for i=1,count do sx=sx+samples[i].x;sy=sy+samples[i].y end
    local stableDx,stableDy=sx/count,sy/count
    state.lastRawDx,state.lastRawDy=rawDx,rawDy
    state.stableDx,state.stableDy=stableDx,stableDy
    state.sampleCount,state.index=count,index
    state.lastAt=now
    return stableDx,stableDy,state
end

-- 视口与 Camera frame 同源，使用 UIParent raw 尺寸，不取 Layout logical 或再除缩放。
-- 读失败返回 unknown，下游可停裁剪但保留有限坐标绘制，不另建尺寸缓存。
function P:GetUiParentViewport()
    if UIParent==nil or type(UIParent.GetScreenWidth)~="function" or type(UIParent.GetScreenHeight)~="function" then return nil,nil end
    local okW,w=pcall(UIParent.GetScreenWidth,UIParent)
    local okH,h=pcall(UIParent.GetScreenHeight,UIParent)
    w,h=N(w),N(h)
    if not okW or not okH or w==nil or h==nil or w<=1 or h<=1 then return nil,nil end
    return w,h
end

local function RecordFailure(reason)
    reason = tostring(reason or "unknown")
    local byReason = P.metrics.failuresByReason
    byReason[reason] = (tonumber(byReason[reason]) or 0) + 1
    P.metrics.failures = (tonumber(P.metrics.failures) or 0) + 1
    P.metrics.lastFailure = { reason = reason, at = (S.NowMs and S.NowMs() or 0) }
end

function P:ProjectUnit(unitToken)
    unitToken = tostring(unitToken or "")
    if unitToken == "" then return nil,nil,nil,"unit_token_required" end
    if S.Api == nil or type(S.Api.CallCapability) ~= "function" then return nil,nil,nil,"api_unavailable" end
    self.metrics.unitReads = (tonumber(self.metrics.unitReads) or 0) + 1
    -- 参考 rp_api.lua:53-58：直接原生读取，不换算缩放、不按视口拒绝，depth<=0 是唯一剔除条件。
    local ok, x, err, y, depth = S.Api:CallCapability("X2Unit:GetUnitScreenPosition", X2Unit, "GetUnitScreenPosition", unitToken)
    x, y, depth = N(x), N(y), N(depth)
    if ok ~= true or x == nil or y == nil then
        RecordFailure("unit_screen:" .. tostring(err or "unavailable"))
        return nil,nil,nil,err or "unit_screen_position_unavailable"
    end
    if depth ~= nil and depth <= 0 then
        self.metrics.behindCameraRejects = (tonumber(self.metrics.behindCameraRejects) or 0) + 1
        return nil,nil,nil,"behind_camera"
    end
    return x, y, depth or 1, nil
end

function P:GetUnitWorldPosition(unitToken, isLocal)
    unitToken = tostring(unitToken or "")
    if unitToken == "" then return nil,nil,nil,"unit_token_required" end
    if S.Api == nil or type(S.Api.CallCapability) ~= "function" then return nil,nil,nil,"api_unavailable" end
    self.metrics.worldReads = (tonumber(self.metrics.worldReads) or 0) + 1
    -- Native 第四个数据值是弧度朝向，在此放第五返回位，保留 x/y/z/error 兼容；缺 angle 不补 0。
    local ok, x, err, y, z, angle = S.Api:CallCapability("X2Unit:GetUnitWorldPositionByTarget", X2Unit, "GetUnitWorldPositionByTarget", unitToken, isLocal == true)
    x, y, z = N(x), N(y), N(z)
    if ok ~= true or x == nil or y == nil or z == nil then
        RecordFailure("unit_world:" .. tostring(err or "unavailable"))
        return nil,nil,nil,err or "unit_world_position_unavailable"
    end
    return x, y, z, nil, N(angle)
end

-- 朝向事实只归属共享投影服务，不新增轮询或保存；没有合法角度时返回未知，
-- 坐标仍能供旧范围圆/连线使用。调用者负责目标身份边界，不能缓存上一目标的朝向。
function P:GetUnitPose(unitToken, isLocal)
    local x, y, z, err, angle = self:GetUnitWorldPosition(unitToken, isLocal)
    if x == nil then return nil, err end
    if angle == nil then return nil, "unit_orientation_unavailable" end
    return { x=x, y=y, z=z, angle=angle % (2 * math.pi) }, nil
end

-- 游戏米数取 UnitDistance，世界坐标只用于几何；读失败留 nil，不能把未知当 0。
function P:GetUnitDistanceMeters(unitToken)
    unitToken = tostring(unitToken or "")
    if unitToken == "" then return nil,"unit_token_required" end
    if S.Api == nil or type(S.Api.CallCapability) ~= "function" then return nil,"api_unavailable" end
    self.metrics.distanceReads = (tonumber(self.metrics.distanceReads) or 0) + 1
    local ok, raw, err = S.Api:CallCapability("X2Unit:UnitDistance", X2Unit, "UnitDistance", unitToken)
    local value = raw
    if type(raw) == "table" then value = raw.distance end
    value = N(value)
    if ok ~= true or value == nil or value < 0 then
        RecordFailure("unit_distance:" .. tostring(err or "unavailable"))
        return nil,err or "unit_distance_unavailable"
    end
    return value,nil
end

function P:_BuildCameraFrame()
    if S.Api == nil or type(S.Api.CallCapability) ~= "function" then return nil,"api_unavailable" end
    local okP, camPos = S.Api:CallCapability("UIParent:GetViewCameraPos", UIParent, "GetViewCameraPos")
    local okD, camDir = S.Api:CallCapability("UIParent:GetViewCameraDir", UIParent, "GetViewCameraDir")
    if okP ~= true or okD ~= true or type(camPos) ~= "table" or type(camDir) ~= "table" then return nil,"camera_basis_unavailable" end
    local cx,cy,cz=N(camPos.x),N(camPos.y),N(camPos.z); local fx,fy,fz=N(camDir.x),N(camDir.y),N(camDir.z)
    if cx==nil or cy==nil or cz==nil or fx==nil or fy==nil or fz==nil then return nil,"camera_basis_invalid" end
    local fLen=math.sqrt(fx*fx+fy*fy+fz*fz); if fLen<0.001 then return nil,"camera_direction_invalid" end
    fx,fy,fz=fx/fLen,fy/fLen,fz/fLen
    local screenW,screenH,scale,logicalW,logicalH = nil,nil,1,nil,nil
    if S.Api and type(S.Api.GetUiMetrics)=="function" then screenW,screenH,scale,logicalW,logicalH=S.Api:GetUiMetrics() end
    screenW,screenH,scale=N(screenW),N(screenH),N(scale) or 1
    logicalW,logicalH=N(logicalW),N(logicalH)
    -- 已证明摄像机兜底取 UIParent:GetScreenWidth/GetScreenHeight 构造 frame，不取 GetUiMetrics。uiScale!=1
    -- 时两来源可不一致，必须优先已验证来源，避免环大小错误。
    local frameW, frameH = nil, nil
    if UIParent ~= nil and type(UIParent.GetScreenWidth) == "function" then
        local okW, w = pcall(function() return UIParent:GetScreenWidth() end)
        local okH, h = pcall(function() return UIParent:GetScreenHeight() end)
        if okW == true and okH == true then frameW, frameH = N(w), N(h) end
    end
    if frameW == nil or frameH == nil or frameW <= 0 or frameH <= 0 then frameW, frameH = screenW, screenH end
    if frameW==nil or frameH==nil then return nil,"screen_metrics_unavailable" end
    local fov=1.57
    local okF, fovValue = S.Api:CallCapability("UIParent:GetViewCameraFov", UIParent, "GetViewCameraFov")
    if okF==true and N(fovValue)~=nil then fov=N(fovValue) end
    fov=math.max(0.2,math.min(3.0,fov))
    local rx,ry,rz=fy,-fx,0
    local rLen=math.sqrt(rx*rx+ry*ry+rz*rz); if rLen<0.001 then return nil,"camera_right_invalid" end
    rx,ry,rz=rx/rLen,ry/rLen,rz/rLen
    local ux=ry*fz-rz*fy; local uy=rz*fx-rx*fz; local uz=rx*fy-ry*fx
    return { cx=cx,cy=cy,cz=cz,fx=fx,fy=fy,fz=fz,rx=rx,ry=ry,rz=rz,ux=ux,uy=uy,uz=uz,
        screenW=frameW,screenH=frameH,focal=1/math.tan(fov/2),uiScale=scale }
end

function P:_ProjectWithCameraFrame(frame, wx, wy, wz)
    if type(frame)~="table" then return nil,nil,nil end
    local dx,dy,dz=wx-frame.cx,wy-frame.cy,wz-frame.cz
    local distance=math.sqrt(dx*dx+dy*dy+dz*dz); if distance < 0.1 then return nil,nil,nil end
    local forward=dx*frame.fx+dy*frame.fy+dz*frame.fz; if forward <= 0.001 then return nil,nil,nil end
    local rComp=dx*frame.rx+dy*frame.ry+dz*frame.rz; local uComp=dx*frame.ux+dy*frame.uy+dz*frame.uz
    local sx=(frame.screenW/2)+((rComp/forward)*frame.focal*(frame.screenH/2))
    local sy=(frame.screenH/2)-((uComp/forward)*frame.focal*(frame.screenH/2))
    return sx,sy,distance
end


-- EasyPull 兼容数学来自 Strawberry-devs/ArcheRage-addons globals/WorldToScreen.lua：不归一化 camDir、不夹 FOV。
-- 它与 _BuildCameraFrame 不同，RU 无 ConvertWorldToScreen 时仍需保留这条已验证路径。
function P:_BuildEasyPullCameraFrame()
    if S.Api == nil or type(S.Api.CallCapability) ~= "function" then return nil,"api_unavailable" end
    local okP, camPos = S.Api:CallCapability("UIParent:GetViewCameraPos", UIParent, "GetViewCameraPos")
    local okD, camDir = S.Api:CallCapability("UIParent:GetViewCameraDir", UIParent, "GetViewCameraDir")
    if okP ~= true or okD ~= true or type(camPos) ~= "table" or type(camDir) ~= "table" then return nil,"camera_basis_unavailable" end
    local cx,cy,cz=N(camPos.x),N(camPos.y),N(camPos.z)
    local fx,fy,fz=N(camDir.x),N(camDir.y),N(camDir.z)
    if cx==nil or cy==nil or cz==nil or fx==nil or fy==nil or fz==nil then return nil,"camera_basis_invalid" end

    local screenW, screenH = nil, nil
    if UIParent ~= nil and type(UIParent.GetScreenWidth) == "function" and type(UIParent.GetScreenHeight) == "function" then
        local okW,w=pcall(function() return UIParent:GetScreenWidth() end)
        local okH,h=pcall(function() return UIParent:GetScreenHeight() end)
        if okW==true and okH==true then screenW,screenH=N(w),N(h) end
    end
    if screenW==nil or screenH==nil or screenW<=0 or screenH<=0 then return nil,"screen_metrics_unavailable" end

    local fov=1.57
    local okF,fovValue=S.Api:CallCapability("UIParent:GetViewCameraFov", UIParent, "GetViewCameraFov")
    local fovVerified=okF==true and N(fovValue)~=nil
    if fovVerified then fov=N(fovValue) end
    local tanHalf=math.tan(fov/2)
    if tanHalf==0 or tanHalf~=tanHalf then return nil,"camera_fov_invalid" end

    -- 参考：right=camDir x worldUp(0,0,1)，只归一化 right。
    local rx,ry,rz=fy,-fx,0
    local rLen=math.sqrt(rx*rx+ry*ry+rz*rz)
    if rLen<0.001 then return nil,"camera_right_invalid" end
    rx,ry,rz=rx/rLen,ry/rLen,rz/rLen
    local ux=ry*fz-rz*fy
    local uy=rz*fx-rx*fz
    local uz=rx*fy-ry*fx
    return { cx=cx,cy=cy,cz=cz,fx=fx,fy=fy,fz=fz,rx=rx,ry=ry,rz=rz,ux=ux,uy=uy,uz=uz,
        screenW=screenW,screenH=screenH,focal=1/tanHalf,fov=fov,fovVerified=fovVerified }
end

function P:_ProjectWithEasyPullCameraFrame(frame, wx, wy, wz)
    if type(frame)~="table" then return nil,nil,nil,"camera_frame_unavailable" end
    local dx,dy,dz=wx-frame.cx,wy-frame.cy,wz-frame.cz
    local distance=math.sqrt(dx*dx+dy*dy+dz*dz)
    if distance<0.1 then return nil,nil,nil,"camera_point_too_close" end
    local forward=dx*frame.fx+dy*frame.fy+dz*frame.fz
    if forward<=0 then return nil,nil,nil,"behind_camera" end
    if forward<=0.001 then return nil,nil,nil,"camera_forward_too_small" end
    local rightComponent=dx*frame.rx+dy*frame.ry+dz*frame.rz
    local upComponent=dx*frame.ux+dy*frame.uy+dz*frame.uz
    local screenX=(frame.screenW/2)+((rightComponent/forward)*frame.focal*(frame.screenH/2))
    local screenY=(frame.screenH/2)-((upComponent/forward)*frame.focal*(frame.screenH/2))
    return screenX,screenY,distance
end

-- 范围刚性批次的 camera basis 须正交归一；camDir 长度不为 1 时，只归一 right 会扭曲横纵比例。
-- 精确 EasyPull 消费者仍可用 _BuildEasyPullCameraFrame；地面透视压缩不能强行修成屏幕正圆。
function P:_BuildRangeAspectSafeCameraFrame()
    local base, err = self:_BuildEasyPullCameraFrame()
    if type(base) ~= "table" then return nil, err end
    -- 范围相机缺 FOV 时不绘制，不能用 EasyPull 默认 1.57 画另一尺寸的圈；Native 整批成功则不依赖 FOV。
    if base.fovVerified~=true then return nil,"camera_fov_unavailable" end
    if N(base.fov)==nil or base.fov<0.2 or base.fov>3 then return nil,"camera_fov_invalid" end
    local fx,fy,fz=N(base.fx),N(base.fy),N(base.fz)
    if fx==nil or fy==nil or fz==nil then return nil,"camera_basis_invalid" end
    local dirLen=math.sqrt(fx*fx+fy*fy+fz*fz)
    if dirLen<0.001 then return nil,"camera_direction_invalid" end
    fx,fy,fz=fx/dirLen,fy/dirLen,fz/dirLen
    local rx,ry,rz=fy,-fx,0
    local rightLen=math.sqrt(rx*rx+ry*ry+rz*rz)
    if rightLen<0.001 then return nil,"camera_right_invalid" end
    rx,ry,rz=rx/rightLen,ry/rightLen,rz/rightLen
    local ux=ry*fz-rz*fy
    local uy=rz*fx-rx*fz
    local uz=rx*fy-ry*fx
    return {
        cx=base.cx,cy=base.cy,cz=base.cz,fx=fx,fy=fy,fz=fz,
        rx=rx,ry=ry,rz=rz,ux=ux,uy=uy,uz=uz,
        screenW=base.screenW,screenH=base.screenH,focal=base.focal,fov=base.fov,fovVerified=true,
        rawCameraDirLength=dirLen,aspectSafe=true,
    }
end

-- 这里只测量同刻 UnitDistance、世界距离和 Camera/Native 相对向量，得到米数与投影比例。
-- GetRangeMetricCalibration 负责中位数和节流：默认 500ms，可设 250..5000ms，forceSample 可跳过等待。
function P:MeasureRangeMetricCalibration(options)
    options = type(options) == "table" and options or {}
    self.metrics.rangeMetricSamples = (tonumber(self.metrics.rangeMetricSamples) or 0) + 1
    local anchorUnit = tostring(options.anchorUnit or "player")
    local targetUnit = tostring(options.targetUnit or "target")
    local worldZOffset = N(options.worldZOffset) or 0.25
    local sample = {
        at = (S.NowMs and S.NowMs() or 0),
        anchorUnit = anchorUnit, targetUnit = targetUnit,
        worldScaleStatus = "unavailable", projectionScaleStatus = "unavailable",
        worldUnitsPerMeter = nil, projectionScale = nil,
    }

    local anchorWorld = type(options.anchorWorld) == "table" and options.anchorWorld or nil
    local awx,awy,awz = anchorWorld and N(anchorWorld.x) or nil, anchorWorld and N(anchorWorld.y) or nil, anchorWorld and N(anchorWorld.z) or nil
    if awx == nil or awy == nil or awz == nil then
        awx,awy,awz,sample.anchorWorldError = self:GetUnitWorldPosition(anchorUnit, true)
    end
    local targetWorld = type(options.targetWorld) == "table" and options.targetWorld or nil
    local twx,twy,twz = targetWorld and N(targetWorld.x) or nil, targetWorld and N(targetWorld.y) or nil, targetWorld and N(targetWorld.z) or nil
    if twx == nil or twy == nil or twz == nil then
        twx,twy,twz,sample.targetWorldError = self:GetUnitWorldPosition(targetUnit, true)
    end
    local gameDistance = N(options.gameDistanceMeters)
    if gameDistance == nil then gameDistance,sample.distanceError = self:GetUnitDistanceMeters(targetUnit) end
    sample.gameDistanceMeters = gameDistance

    if awx ~= nil and awy ~= nil and awz ~= nil and twx ~= nil and twy ~= nil and twz ~= nil and gameDistance ~= nil then
        local dx,dy,dz = twx-awx,twy-awy,twz-awz
        local worldDistance = math.sqrt(dx*dx+dy*dy+dz*dz)
        local verticalRatio = worldDistance > 0 and math.abs(dz)/worldDistance or 1
        sample.worldDistanceUnits = worldDistance
        sample.verticalRatio = verticalRatio
        if gameDistance < 3 then
            sample.worldScaleStatus = "rejected"; sample.worldScaleReason = "target_too_close"
        elseif gameDistance > 120 then
            sample.worldScaleStatus = "rejected"; sample.worldScaleReason = "target_too_far"
        elseif worldDistance < 0.01 then
            sample.worldScaleStatus = "rejected"; sample.worldScaleReason = "world_distance_too_small"
        elseif verticalRatio > 0.35 then
            sample.worldScaleStatus = "rejected"; sample.worldScaleReason = "vertical_delta_too_large"
        else
            local ratio = worldDistance / gameDistance
            if ratio >= 0.001 and ratio <= 1000 then
                sample.worldScaleStatus = "accepted"
                sample.worldUnitsPerMeter = ratio
                self.metrics.rangeMetricAccepted = (tonumber(self.metrics.rangeMetricAccepted) or 0) + 1
            else
                sample.worldScaleStatus = "rejected"; sample.worldScaleReason = "world_scale_out_of_bounds"
            end
        end
    else
        sample.worldScaleReason = sample.distanceError or sample.targetWorldError or sample.anchorWorldError or "metric_facts_unavailable"
    end

    local aspectSafeCamera = options.aspectSafeCamera == true
    local frame, frameErr
    if aspectSafeCamera then frame,frameErr=self:_BuildRangeAspectSafeCameraFrame()
    else frame,frameErr=self:_BuildEasyPullCameraFrame() end
    sample.projectionFrameError = frameErr
    sample.aspectSafeCamera = aspectSafeCamera
    sample.rawCameraDirLength = type(frame)=="table" and N(frame.rawCameraDirLength) or nil
    local uiScale = 1
    if S.Api ~= nil and type(S.Api.GetUiMetrics) == "function" then
        local okMetrics,_,_,scale = pcall(function() return S.Api:GetUiMetrics() end)
        if okMetrics == true and N(scale) ~= nil then uiScale = N(scale) end
    end
    if type(frame) == "table" then
        -- FOV 已进入每次 Camera 透视计算，不是 raw screen 坐标比例的失效条件。
        -- 旧 key 包含精确 focal；无目标时镜头变化会把已校准比例瞬间重置为 1，导致圈跳缩。
        sample.projectionContextKey = string.format("%dx%d/u%.4f/a%d",
            math.floor(N(frame.screenW) or 0), math.floor(N(frame.screenH) or 0), uiScale, aspectSafeCamera and 1 or 0)
        sample.cameraFov = N(frame.fov)
    end

    if sample.worldScaleStatus ~= "accepted" then
        -- 高度差/近距离已被米标定拒绝的样本，不能绕到屏幕比例去放大/缩小整圈。
        sample.projectionScaleStatus = sample.worldScaleStatus=="rejected" and "rejected" or "unavailable"
        sample.projectionScaleReason = frameErr or sample.worldScaleReason or "world_metric_unverified"
    elseif type(frame) == "table" and awx ~= nil and awy ~= nil and awz ~= nil and twx ~= nil and twy ~= nil and twz ~= nil then
        local nativeAnchorX,nativeAnchorY,_,anchorScreenErr = self:ProjectUnit(anchorUnit)
        local nativeTargetX,nativeTargetY,_,targetScreenErr = self:ProjectUnit(targetUnit)
        local cameraAnchorX,cameraAnchorY = self:_ProjectWithEasyPullCameraFrame(frame,awx,awy,awz+worldZOffset)
        local cameraTargetX,cameraTargetY = self:_ProjectWithEasyPullCameraFrame(frame,twx,twy,twz+worldZOffset)
        if nativeAnchorX ~= nil and nativeAnchorY ~= nil and nativeTargetX ~= nil and nativeTargetY ~= nil
            and cameraAnchorX ~= nil and cameraAnchorY ~= nil and cameraTargetX ~= nil and cameraTargetY ~= nil then
            local cdx,cdy = cameraTargetX-cameraAnchorX,cameraTargetY-cameraAnchorY
            local ndx,ndy = nativeTargetX-nativeAnchorX,nativeTargetY-nativeAnchorY
            local cameraLen2 = cdx*cdx+cdy*cdy
            local nativeLen2 = ndx*ndx+ndy*ndy
            local cameraLen,nativeLen = math.sqrt(cameraLen2),math.sqrt(nativeLen2)
            sample.cameraVectorPixels = cameraLen; sample.nativeVectorPixels = nativeLen
            if cameraLen >= 12 and nativeLen >= 12 then
                local scale = (cdx*ndx+cdy*ndy)/cameraLen2
                local rx,ry = ndx-scale*cdx,ndy-scale*cdy
                local residualRatio = math.sqrt(rx*rx+ry*ry)/nativeLen
                sample.projectionScale = scale; sample.projectionResidualRatio = residualRatio
                if scale >= 0.25 and scale <= 4 and residualRatio <= 0.20 then
                    sample.projectionScaleStatus = "accepted"
                    self.metrics.rangeProjectionScaleAccepted = (tonumber(self.metrics.rangeProjectionScaleAccepted) or 0) + 1
                else
                    sample.projectionScaleStatus = "rejected"
                    if scale < 0.25 or scale > 4 then sample.projectionScaleReason = "projection_scale_out_of_bounds" else sample.projectionScaleReason = "projection_vector_residual" end
                end
            else
                sample.projectionScaleStatus = "rejected"; sample.projectionScaleReason = "screen_vector_too_short"
            end
        else
            sample.projectionScaleReason = targetScreenErr or anchorScreenErr or "screen_projection_facts_unavailable"
        end
    else
        sample.projectionScaleReason = frameErr or sample.targetWorldError or sample.anchorWorldError or "projection_frame_unavailable"
    end
    return sample
end

function P:GetRangeMetricCalibration(options)
    options = type(options) == "table" and options or {}
    local now = math.max(0,N(S.NowMs and S.NowMs()) or 0)
    local intervalMs = math.max(250,math.min(5000,N(options.intervalMs) or 500))
    local state = type(self.rangeMetricCalibration) == "table" and self.rangeMetricCalibration or nil
    if state == nil then
        state = { worldSamples={}, projectionSamples={}, worldUnitsPerMeter=1, projectionScale=1,
            worldScaleStatus="default", projectionScaleStatus="default", lastAttemptAt=-1000000 }
        self.rangeMetricCalibration = state
    end

    local function Median(samples)
        local copy={}
        for i=1,#samples do if N(samples[i])~=nil then copy[#copy+1]=N(samples[i]) end end
        table.sort(copy)
        local count=#copy
        if count<=0 then return nil end
        local middle=math.floor((count+1)/2)
        if count%2==1 then return copy[middle] end
        return (copy[middle]+copy[middle+1])/2
    end
    local function Push(samples,value)
        value=N(value); if value==nil then return end
        samples[#samples+1]=value
        while #samples>5 do table.remove(samples,1) end
    end
    local function Snapshot(sampled)
        return {
            at=now, sampled=sampled==true,
            worldUnitsPerMeter=N(state.worldUnitsPerMeter) or 1,
            projectionScale=N(state.projectionScale) or 1,
            worldScaleStatus=tostring(state.worldScaleStatus or "default"),
            projectionScaleStatus=tostring(state.projectionScaleStatus or "default"),
            worldSampleCount=#state.worldSamples, projectionSampleCount=#state.projectionSamples,
            projectionContextKey=state.projectionContextKey,
            lastSample=state.lastSample, lastAcceptedAt=state.lastAcceptedAt,
            lastReason=state.lastReason,
        }
    end

    if options.forceSample ~= true and now-(N(state.lastAttemptAt) or 0) < intervalMs then return Snapshot(false) end
    state.lastAttemptAt=now
    local sample=self:MeasureRangeMetricCalibration(options)
    state.lastSample=sample
    local sampleContext=type(sample)=="table" and sample.projectionContextKey or nil
    if sampleContext~=nil and state.projectionContextKey~=nil and sampleContext~=state.projectionContextKey then
        -- 分辨率/UI Scale/投影算法改变使旧 screen scale 失效；FOV 由本帧透视处理，世界单位保留。
        state.projectionSamples={}; state.projectionScale=1; state.projectionScaleStatus="default"
    end
    if sampleContext~=nil then state.projectionContextKey=sampleContext end
    if type(sample)=="table" and sample.worldScaleStatus=="accepted" and N(sample.worldUnitsPerMeter)~=nil then
        Push(state.worldSamples,sample.worldUnitsPerMeter)
        state.worldUnitsPerMeter=Median(state.worldSamples) or 1
        state.worldScaleStatus="calibrated"
        state.lastAcceptedAt=now
    end
    if type(sample)=="table" and sample.projectionScaleStatus=="accepted" and N(sample.projectionScale)~=nil then
        Push(state.projectionSamples,sample.projectionScale)
        state.projectionScale=Median(state.projectionSamples) or 1
        state.projectionScaleStatus="calibrated"
        state.lastAcceptedAt=now
    end
    if type(sample)=="table" then
        state.lastReason=sample.worldScaleReason or sample.projectionScaleReason
    end
    return Snapshot(true)
end
function P:_ProjectWithCamera(wx, wy, wz)
    local frame=self:_BuildCameraFrame(); if frame==nil then return nil,nil,nil end
    return self:_ProjectWithCameraFrame(frame,wx,wy,wz)
end

local function ReadRigidNativePoint(point)
    local wx,wy,wz=N(point and point.x),N(point and point.y),N(point and point.z)
    if wx==nil or wy==nil or wz==nil then return nil,0 end
    local ok,sx,_,sy,depth=S.Api:CallGlobalCapability("ConvertWorldToScreen",wx,wy,wz)
    sx,sy,depth=N(sx),N(sy),N(depth)
    if ok~=true or sx==nil or sy==nil or depth==nil or depth<=0 then return nil,1 end
    return {visible=true,x=sx,y=sy,depth=depth,source="native"},1
end

-- selectDetail 返回互异的候选输入索引。输出保留输入索引，未选中的位置为 nil；
-- 实际点数由 facts.total 给出。nil 取完整后缀，空数组不取补点。
local NO_DETAIL={}
local function SelectDetail(options,points,scale,dx,dy,width,height)
    if type(options.selectDetail)=="function" then return options:selectDetail(points,scale,dx,dy,width,height) end
    if not options:needsDetail(points,scale,dx,dy,width,height) then return NO_DETAIL end
end

-- 范围圈每样本可投影数十点；可选全局 projector 不可用时，整个批次只捕获一次摄像机基向量，不能每点调用三个 getter。
function P:ProjectWorldBatch(points, options)
    options = type(options) == "table" and options or {}
    local source=type(points)=="table" and points or {}
    local out={}
    if #source==0 then
        local facts={ at=(S.NowMs and S.NowMs() or 0), total=0, native=0, nativeAttempts=0, camera=0, nativeRejected=0, cameraRejected=0,
            mode=options.easyPullCompat==true and "easypull_native_then_worldtoscreen" or (options.nativeOnly==true and "native_only" or "native_then_camera") }
        self.lastWorldBatch=facts
        return out,"empty",facts
    end

    local nativeOnly = options.nativeOnly == true
    local easyPullCompat = options.easyPullCompat == true
    local rigidBatch = options.rigidBatch == true
    local aspectSafeCamera = options.aspectSafeCamera == true
    local nativeAvailable = S.Api~=nil and type(S.Api.CallGlobalCapability)=="function"
    local frame, frameErr, frameTried = nil, nil, false
    local nativeAccepted, cameraAccepted, nativeRejected, cameraRejected = 0, 0, 0, 0
    local nativeAttempts, nativeFailureIndex = 0, nil
    local cameraRejectedBehind, cameraRejectedNear = 0, 0
    local depthMin, depthMax = nil, nil
    local rigidSource = nil
    local total=#source
    local selective=type(options.selectDetail)=="function"
    local prefix=(selective or type(options.needsDetail)=="function") and tonumber(options.samplePrefix) or nil
    if not rigidBatch or not prefix or prefix<1 or prefix>=total or prefix%1~=0 then prefix=nil end
    local finishCamera

    -- rigidBatch 不能混用两套投影，否则单点在 Native 恢复时跳动。先验整批 Native，任一点不完整就整批用同一 Camera frame。
    -- 其它调用默认保留逐点策略。
    if rigidBatch then
        local nativeRows, allNative = {}, nativeAvailable == true
        if allNative then
            -- 调用者可提前验证上一批失败的点。每个点仍读当前帧的数据，存放顺序保持输入索引。
            local probe = N(options.nativeProbeIndex)
            if probe == nil or probe <= 1 or probe > #source or probe % 1 ~= 0 then probe = nil end
            -- 失败点优先探测。只有本帧也选中它，才把探测结果计入输出及深度范围。
            local probeRow
            if probe then
                probeRow,nativeAttempts=ReadRigidNativePoint(source[probe])
                if not probeRow then allNative=false;nativeFailureIndex=probe end
            end
            local checkPrefix=prefix and (selective or not probe or probe<=prefix)
            local step,selected=1,nil
            while allNative and step<=total do
                if checkPrefix and step==prefix+1 then
                    local width,height=self:GetUiParentViewport()
                    selected=SelectDetail(options,nativeRows,1,0,0,width,height)
                    if selected then
                        total=prefix+#selected
                        if step>total then break end
                    end
                end
                local index=selected and selected[step-prefix] or step
                local row=probeRow
                if index~=probe then
                    local attempts
                    row,attempts=ReadRigidNativePoint(source[index])
                    nativeAttempts=nativeAttempts+attempts
                end
                if not row then allNative=false;nativeFailureIndex=index;break end
                nativeRows[index]=row
                local depth=row.depth
                if depthMin==nil or depth<depthMin then depthMin=depth end
                if depthMax==nil or depth>depthMax then depthMax=depth end
                step=step+1
            end
        end
        if allNative then
            out=nativeRows;nativeAccepted=total;rigidSource="native"
            self.metrics.nativeProjects=(tonumber(self.metrics.nativeProjects) or 0)+total
        else
            depthMin,depthMax=nil,nil
            total=#source -- Camera 按自己的本帧校准结果重新选段。
            nativeRejected=total;rigidSource="camera"
            frameTried=true
            if easyPullCompat then
                if aspectSafeCamera then frame,frameErr=self:_BuildRangeAspectSafeCameraFrame()
                else frame,frameErr=self:_BuildEasyPullCameraFrame() end
            else frame,frameErr=self:_BuildCameraFrame() end
            local function ProjectCameraPoints(first,last,selected)
                for i=first,last do
                    local index=selected and selected[i] or i
                    local point=source[index]
                    local wx,wy,wz=N(point and point.x),N(point and point.y),N(point and point.z)
                    local sx,sy,depth,pointErr
                    if frame~=nil and wx~=nil and wy~=nil and wz~=nil then
                        if easyPullCompat then sx,sy,depth,pointErr=self:_ProjectWithEasyPullCameraFrame(frame,wx,wy,wz)
                        else sx,sy,depth=self:_ProjectWithCameraFrame(frame,wx,wy,wz) end
                    end
                    if sx~=nil and sy~=nil and depth~=nil and depth>0 then
                        out[index]={visible=true,x=sx,y=sy,depth=depth,source=easyPullCompat and "easypull_camera" or "camera_per_point"}
                        cameraAccepted=cameraAccepted+1
                        if depthMin==nil or depth<depthMin then depthMin=depth end
                        if depthMax==nil or depth>depthMax then depthMax=depth end
                        self.metrics.cameraProjects=(tonumber(self.metrics.cameraProjects) or 0)+1
                    else
                        cameraRejected=cameraRejected+1
                        if pointErr=="behind_camera" then cameraRejectedBehind=cameraRejectedBehind+1
                        elseif pointErr=="camera_forward_too_small" or pointErr=="camera_point_too_close" then cameraRejectedNear=cameraRejectedNear+1 end
                        out[index]={visible=false,reason=frameErr or pointErr or "camera_projection_unavailable"}
                    end
                end
            end
            ProjectCameraPoints(1,prefix or total)
            if prefix then
                if cameraAccepted==0 or (cameraRejected>0 and not selective) then ProjectCameraPoints(prefix+1,total)
                else finishCamera=ProjectCameraPoints end
            end
        end
    else
    for index=1,#source do
        local point=source[index]
        local wx,wy,wz=N(point and point.x),N(point and point.y),N(point and point.z)
        if wx==nil or wy==nil or wz==nil then
            out[index]={visible=false,reason="invalid_world_point"}
        else
            local placed=false
            local nativeReturnedPoint=false
            if nativeAvailable then
                nativeAttempts = nativeAttempts + 1
                local ok,sx,_,sy,depth=S.Api:CallGlobalCapability("ConvertWorldToScreen",wx,wy,wz)
                sx,sy,depth=N(sx),N(sy),N(depth)
                -- EasyPull ProjectWorldToScreen 在三个值齐全时立即返回原生结果；正 depth 剔除归调用者，不通
                -- 过更换 projector 处理。
                if ok==true and sx~=nil and sy~=nil and depth~=nil then
                    nativeReturnedPoint=true
                    if depth>0 then
                        out[index]={visible=true,x=sx,y=sy,depth=depth,source="native"}
                        nativeAccepted=nativeAccepted+1
                        if depthMin==nil or depth<depthMin then depthMin=depth end
                        if depthMax==nil or depth>depthMax then depthMax=depth end
                        self.metrics.nativeProjects=(tonumber(self.metrics.nativeProjects) or 0)+1
                        placed=true
                    else
                        out[index]={visible=false,reason="native_depth_rejected",depth=depth,source="native"}
                        nativeRejected=nativeRejected+1
                    end
                else
                    nativeRejected=nativeRejected+1
                end
            else
                nativeRejected=nativeRejected+1
            end

            -- 精确 EasyPull 兜底只在原生 projector 未给完整点时启用；完整负 depth 原生点仍剔除，与
            -- easypull.lua 一致。
            local mayFallback = placed~=true and nativeReturnedPoint~=true and nativeOnly~=true
            if mayFallback then
                if frameTried~=true then
                    frameTried=true
                    if easyPullCompat then
                        if aspectSafeCamera then frame,frameErr=self:_BuildRangeAspectSafeCameraFrame()
                        else frame,frameErr=self:_BuildEasyPullCameraFrame() end
                    else frame,frameErr=self:_BuildCameraFrame() end
                end
                local sx,sy,depth
                if frame~=nil then
                    if easyPullCompat then sx,sy,depth=self:_ProjectWithEasyPullCameraFrame(frame,wx,wy,wz)
                    else sx,sy,depth=self:_ProjectWithCameraFrame(frame,wx,wy,wz) end
                end
                if sx~=nil and sy~=nil and depth~=nil and depth>0 then
                    out[index]={visible=true,x=sx,y=sy,depth=depth,source=easyPullCompat and "easypull_camera" or "camera_per_point"}
                    cameraAccepted=cameraAccepted+1
                    if depthMin==nil or depth<depthMin then depthMin=depth end
                    if depthMax==nil or depth>depthMax then depthMax=depth end
                    self.metrics.cameraProjects=(tonumber(self.metrics.cameraProjects) or 0)+1
                    placed=true
                else
                    cameraRejected=cameraRejected+1
                    out[index]={visible=false,reason=frameErr or "camera_projection_unavailable"}
                end
            elseif placed~=true and nativeOnly==true and nativeReturnedPoint~=true then
                out[index]={visible=false,reason=nativeAvailable and "native_projection_rejected" or "native_projection_unavailable"}
            end
        end
    end
    end

    if frameTried==true then self.metrics.cameraBatches=(tonumber(self.metrics.cameraBatches) or 0)+1 end

    -- 全 Camera 批次可因主点与 Native 锚点原点不同而整圈偏移；用一个世界中心对齐一个 Native 玩家锚点，全批同移。
    -- 不逐点混合或缩放，每次刷新重算校准。
    local calibrationStatus, calibrationDx, calibrationDy, calibrationErr = "not_requested", nil, nil, nil
    local calibrationRawDx,calibrationRawDy,calibrationStableDx,calibrationStableDy,calibrationStableSamples=nil,nil,nil,nil,nil
    local calibrationAnchorX,calibrationAnchorY=nil,nil
    local anchorUnit=tostring(options.anchorUnit or "")
    local anchorWorld=type(options.anchorWorld)=="table" and options.anchorWorld or nil
    if easyPullCompat and cameraAccepted>0 and nativeAccepted==0 and anchorUnit~="" and anchorWorld~=nil then
        calibrationStatus="unavailable"
        local awx,awy,awz=N(anchorWorld.x),N(anchorWorld.y),N(anchorWorld.z)
        local anchorX,anchorY,_,anchorErr=self:ProjectUnit(anchorUnit)
        local projectedX,projectedY=nil,nil
        if frame~=nil and awx~=nil and awy~=nil and awz~=nil then
            projectedX,projectedY=self:_ProjectWithEasyPullCameraFrame(frame,awx,awy,awz)
        end
        if anchorX~=nil and anchorY~=nil and projectedX~=nil and projectedY~=nil then
            local rawDx,rawDy=anchorX-projectedX,anchorY-projectedY
            local dx,dy=rawDx,rawDy
            local stabilizer=nil
            if options.stabilizeAnchor==true then dx,dy,stabilizer=self:_StabilizeRangeAnchorOffset(frame,rawDx,rawDy,awx,awy,awz) end
            calibrationRawDx,calibrationRawDy=rawDx,rawDy
            calibrationStableDx,calibrationStableDy=dx,dy
            calibrationStableSamples=type(stabilizer)=="table" and tonumber(stabilizer.sampleCount) or nil
            local boundW=math.max(1024,N(frame.screenW) or 0)
            local boundH=math.max(768,N(frame.screenH) or 0)
            local absX,absY=math.abs(dx),math.abs(dy)
            -- 扩展界面尺寸只会放宽界限；偏移已在本帧视口内时无需重复读取 Native。
            if (absX>boundW or absY>boundH) and S.Api and type(S.Api.GetUiMetrics)=="function" then
                local okMetrics,sw,sh,_,lw,lh=pcall(S.Api.GetUiMetrics,S.Api)
                if okMetrics then
                    boundW=math.max(boundW,N(sw) or 0,N(lw) or 0)
                    boundH=math.max(boundH,N(sh) or 0,N(lh) or 0)
                end
            end
            if absX<=boundW and absY<=boundH then
                calibrationStatus="applied"
                calibrationDx,calibrationDy=dx,dy
                calibrationAnchorX,calibrationAnchorY=anchorX,anchorY
            else
                calibrationStatus="rejected"
                calibrationErr="anchor_delta_out_of_bounds"
            end
        else
            calibrationErr=tostring(anchorErr or "anchor_projection_unavailable")
        end
    elseif easyPullCompat and cameraAccepted>0 and nativeAccepted>0 and anchorUnit~="" then
        -- 不能只平移半个环；混合 Native/camera 批次保留原点，并在遥测暴露条件。
        calibrationStatus="mixed_source_skipped"
    end

    -- 平移不能修焦距比例；仅全 Camera 且 Native 玩家锚点成功时，才围绕该锚点等比缩放。
    -- 倍率取上方 UnitDistance/target 校准，Native 或混合批次不缩放。
    local metricScreenScale=N(options.metricScreenScale)
    local metricScreenScaleStatus=metricScreenScale~=nil and "pending" or "not_requested"
    local metricAnchorX,metricAnchorY=nil,nil
    if metricScreenScale~=nil then
        if metricScreenScale<0.25 or metricScreenScale>4 then
            metricScreenScaleStatus="rejected"
        elseif easyPullCompat and cameraAccepted>0 and nativeAccepted==0 and calibrationStatus=="applied" then
            -- 复用本批锚点校准已经读取的 Native player screen；禁止为了 screen scale 再做一次 20Hz Native read。
            local anchorX,anchorY=calibrationAnchorX,calibrationAnchorY
            if anchorX~=nil and anchorY~=nil then
                metricAnchorX,metricAnchorY=anchorX,anchorY
                if math.abs(metricScreenScale-1)<=0.0001 then
                    metricScreenScaleStatus="identity"
                else
                    metricScreenScaleStatus="applied"
                end
            else
                metricScreenScaleStatus="anchor_unavailable"
            end
        elseif nativeAccepted>0 then
            metricScreenScaleStatus="native_or_mixed_skipped"
        else
            metricScreenScaleStatus="camera_unavailable"
        end
    end

    -- 用本批实际校准的间距与边界决定是否补点；追加点沿用同一镜头、原生锚点和缩放。
    if finishCamera then
        local scale=metricScreenScaleStatus=="applied" and metricScreenScale or 1
        local dx=(calibrationDx or 0)*scale+(metricAnchorX or 0)*(1-scale)
        local dy=(calibrationDy or 0)*scale+(metricAnchorY or 0)*(1-scale)
        local selected=SelectDetail(options,out,scale,dx,dy,frame.screenW,frame.screenH)
        if selected then
            finishCamera(1,#selected,selected)
            total=prefix+#selected
        else
            finishCamera(prefix+1,total)
        end
        nativeRejected=total
    end

    -- 平移和绕锚点缩放共用一次遍历，保持原先逐点的运算次序。
    if calibrationStatus=="applied" then
        local scaleApplied=metricScreenScaleStatus=="applied"
        for index=1,#source do
            local row=out[index]
            if row and row.visible==true and row.source=="easypull_camera" then
                local x,y=row.x+calibrationDx,row.y+calibrationDy
                if scaleApplied then
                    x=metricAnchorX+(x-metricAnchorX)*metricScreenScale
                    y=metricAnchorY+(y-metricAnchorY)*metricScreenScale
                end
                row.x,row.y=x,y
            end
        end
    end

    local mode=easyPullCompat and "easypull_native_then_worldtoscreen" or (nativeOnly and "native_only" or "native_then_camera")
    local facts={ at=(S.NowMs and S.NowMs() or 0), total=total, native=nativeAccepted,
        nativeAttempts=nativeAttempts, nativeFailureIndex=nativeFailureIndex, camera=cameraAccepted, nativeRejected=nativeRejected, cameraRejected=cameraRejected, frameErr=frameErr,
        cameraRejectedBehind=cameraRejectedBehind, cameraRejectedNear=cameraRejectedNear,
        depthMin=depthMin, depthMax=depthMax, mode=mode, calibrationStatus=calibrationStatus,
        calibrationDx=calibrationDx, calibrationDy=calibrationDy, calibrationErr=calibrationErr,
        calibrationRawDx=calibrationRawDx, calibrationRawDy=calibrationRawDy,
        calibrationStableDx=calibrationStableDx, calibrationStableDy=calibrationStableDy, calibrationStableSamples=calibrationStableSamples,
        rigidBatch=rigidBatch, rigidSource=rigidSource,
        aspectSafeCamera=aspectSafeCamera, rawCameraDirLength=type(frame)=="table" and N(frame.rawCameraDirLength) or nil,
        cameraFov=type(frame)=="table" and N(frame.fov) or nil,
        cameraPosition=type(frame)=="table" and {x=frame.cx,y=frame.cy,z=frame.cz} or nil,
        cameraDirection=type(frame)=="table" and {x=frame.fx,y=frame.fy,z=frame.fz} or nil,
        anchorWorld=anchorWorld and {x=N(anchorWorld.x),y=N(anchorWorld.y),z=N(anchorWorld.z)} or nil,
        viewportWidth=type(frame)=="table" and N(frame.screenW) or nil,
        viewportHeight=type(frame)=="table" and N(frame.screenH) or nil,
        anchorWorldZ=anchorWorld and N(anchorWorld.z) or nil,
        metricScreenScale=metricScreenScale, metricScreenScaleStatus=metricScreenScaleStatus,
        metricAnchorX=metricAnchorX, metricAnchorY=metricAnchorY,
        sample=(out[1]~=nil) and (tostring(math.floor(tonumber(out[1].x) or 0))..","..tostring(math.floor(tonumber(out[1].y) or 0)).."/"..tostring(out[1].source or (out[1].visible==true and "native" or out[1].reason))) or nil }
    -- 只从本批已有 frame/anchor 取证，诊断不追加 Native 读数；可区分镜头碰撞拉近与错误缩放。
    local ax,ay,az=anchorWorld and N(anchorWorld.x),anchorWorld and N(anchorWorld.y),anchorWorld and N(anchorWorld.z)
    if type(frame)=="table" and ax~=nil and ay~=nil and az~=nil then
        local dx,dy,dz=ax-frame.cx,ay-frame.cy,az-frame.cz
        facts.cameraAnchorDistance=math.sqrt(dx*dx+dy*dy+dz*dz)
        facts.cameraAnchorForward=dx*frame.fx+dy*frame.fy+dz*frame.fz
    end
    self.lastWorldBatch=facts
    if nativeAccepted<=0 and cameraAccepted<=0 then
        local failure=nativeOnly and "native_world_projection_unavailable" or (frameErr or "world_projection_unavailable")
        RecordFailure(failure)
        return out,failure,facts
    end
    return out,(nativeAccepted>0 and "native" or (easyPullCompat and "easypull_camera" or "camera")),facts
end

local function ProjectWorld(self, wx, wy, wz, cameraSample)
    wx,wy,wz=N(wx),N(wy),N(wz); if wx==nil or wy==nil or wz==nil then return nil,nil,nil,"world_point_required" end
    if S.Api ~= nil and type(S.Api.CallGlobalCapability) == "function" then
        local ok, sx, err, sy, depth = S.Api:CallGlobalCapability("ConvertWorldToScreen", wx, wy, wz)
        sx,sy,depth=N(sx),N(sy),N(depth)
        if ok==true and sx~=nil and sy~=nil then
            self.metrics.nativeProjects=(tonumber(self.metrics.nativeProjects) or 0)+1
            return sx,sy,depth~=nil and depth or 1,nil
        end
    end
    local sx,sy,depth
    if cameraSample == nil then
        sx,sy,depth=self:_ProjectWithCamera(wx,wy,wz)
    else
        -- 只有本点的 Native 投影失败时才读取相机；失败的相机读也只在当前批次复用。
        if not cameraSample.attempted then
            cameraSample.attempted = true
            cameraSample.frame = self:_BuildCameraFrame()
        end
        if cameraSample.frame ~= nil then sx,sy,depth=self:_ProjectWithCameraFrame(cameraSample.frame,wx,wy,wz) end
    end
    if sx~=nil and sy~=nil then
        self.metrics.cameraProjects=(tonumber(self.metrics.cameraProjects) or 0)+1
        return sx,sy,depth or 1,nil
    end
    RecordFailure("world_projection_unavailable")
    return nil,nil,nil,"world_projection_unavailable"
end

function P:ProjectWorld(wx, wy, wz)
    return ProjectWorld(self,wx,wy,wz)
end

function P:ProjectUnitFlexible(unitToken)
    local x,y,depth,err = self:ProjectUnit(unitToken)
    if x ~= nil and y ~= nil then return x,y,depth,nil,"native_unit" end
    local wx,wy,wz,worldErr = self:GetUnitWorldPosition(unitToken, false)
    if wx == nil then return nil,nil,nil,worldErr or err end
    local sx,sy,projectDepth,projectErr = self:ProjectWorld(wx,wy,wz + 1)
    if sx == nil then return nil,nil,nil,projectErr or err end
    return sx,sy,projectDepth,nil,"world_fallback"
end


local function CameraForwardDistance(frame, wx, wy, wz)
    if type(frame) ~= "table" then return nil end
    wx,wy,wz=N(wx),N(wy),N(wz)
    if wx==nil or wy==nil or wz==nil then return nil end
    return (wx-frame.cx)*frame.fx + (wy-frame.cy)*frame.fy + (wz-frame.cz)*frame.fz
end

-- RU 后方单位可能仍返回正 depth 和镜像点，夹到视口会画出假角落线。
-- 连线批次捕获一次摄像机基、去重 token，并校验世界前半球；不跨调用缓存。
function P:ProjectUnitBatch(unitTokens, options)
    options = type(options) == "table" and options or {}
    local source = type(unitTokens) == "table" and unitTokens or {}
    local out, ordered, seen = {}, {}, {}
    for _, raw in ipairs(source) do
        local token=tostring(raw or "")
        if token~="" and seen[token]~=true then seen[token]=true; ordered[#ordered+1]=token end
    end
    if #ordered==0 then return out,"empty" end

    local requireFront = options.requireFrontHemisphere == true
    local worldZOffset = tonumber(options.worldZOffset) or 1
    local frontEpsilon = math.max(0.001, tonumber(options.frontEpsilon) or 0.05)
    -- 兼容参数 validateNativeAgainstCamera/reconcileNativeScale 仍接受但忽略。
    -- Native 屏幕优先，Camera 只补缺；不同 token 世界坐标接近 0.15 单位内可能是切目标临时别名，不能把正常近邻都判成别名。
    local aliasWorldDistance = math.max(0.001, tonumber(options.worldAliasDistance) or 0.15)
    local aliasWorldDistanceSq = aliasWorldDistance * aliasWorldDistance
    local aliasScreenSeparation = math.max(24, tonumber(options.worldAliasScreenSeparation) or 48)
    local aliasScreenSeparationSq = aliasScreenSeparation * aliasScreenSeparation

    local preferCameraFallback = options.preferCameraFallback == true
    local frame, frameErr = nil, nil
    if requireFront or preferCameraFallback then frame,frameErr=self:_BuildCameraFrame() end
    if requireFront and frame==nil then
        -- 优先前半球分类，摄像机基暂时失败不能永久清空连线；本次调用可使用原生单位投影恢复，下一批次能构造
        -- frame 时立即恢复严格摄像机验证。
        local anyVisible = false
        for _,token in ipairs(ordered) do
            local x,y,depth,err=self:ProjectUnit(token)
            if x~=nil and y~=nil then
                out[token]={visible=true,x=x,y=y,depth=depth or 1,source="native_camera_unavailable"}
                anyVisible=true
                self.metrics.nativeCameraFallbacks=(tonumber(self.metrics.nativeCameraFallbacks) or 0)+1
            else out[token]={visible=false,reason=err or frameErr or "camera_visibility_unavailable"} end
        end
        if anyVisible then
            self.metrics.unitBatches=(tonumber(self.metrics.unitBatches) or 0)+1
            return out,"native_camera_unavailable"
        end
        self.metrics.failures=(tonumber(self.metrics.failures) or 0)+1
        return out,frameErr or "camera_visibility_unavailable"
    end
    self.metrics.unitBatches=(tonumber(self.metrics.unitBatches) or 0)+1

    -- 连线使用独立的屏幕坐标。只为缺失的端点尝试世界坐标，有可用的回退点时才读取其余端点以排查别名。
    local screenFirst = options.deferWorldPosition == true and not requireFront and not preferCameraFallback
    local facts
    if screenFirst then
        local needsWorld = false
        for _,token in ipairs(ordered) do
            local x,y,depth,err = self:ProjectUnit(token)
            if x ~= nil then
                out[token] = { visible=true, x=x, y=y, depth=depth, source="native_unit" }
            else
                out[token] = { visible=false, reason=err or "unit_projection_unavailable", nativeError=err }
                if err ~= "behind_camera" then needsWorld = true end
            end
        end
        if not needsWorld then return out,"ready" end

        local hasWorldFallback = false
        for _,token in ipairs(ordered) do
            local row = out[token]
            if not row.visible and row.nativeError ~= "behind_camera" then
                row.wx,row.wy,row.wz,row.worldError = self:GetUnitWorldPosition(token,false)
                if row.wx ~= nil then hasWorldFallback = true end
            end
        end
        if not hasWorldFallback then return out,"ready" end
        -- 复用本批屏幕与世界读数。中间坐标留在私有事实表，对外仍只返回投影和诊断。
        facts, out = out, {}
    else
        facts = {}
    end

    -- 第一遍为尚未读取的端点补世界事实并推导摄像机事实；不跨帧缓存，避免切目标时复用旧坐标。
    for _,token in ipairs(ordered) do
        local fact = facts[token] or {}
        local wx,wy,wz,worldErr
        if screenFirst and not fact.visible and fact.nativeError ~= "behind_camera" then
            wx,wy,wz,worldErr = fact.wx,fact.wy,fact.wz,fact.worldError
        else
            wx,wy,wz,worldErr = self:GetUnitWorldPosition(token,false)
        end
        fact.wx,fact.wy,fact.wz,fact.worldErr = wx,wy,wz,worldErr
        if frame ~= nil then
            fact.forward = CameraForwardDistance(frame,wx,wy,wz)
            if wx ~= nil then
                fact.cameraX,fact.cameraY,fact.cameraDepth = self:_ProjectWithCameraFrame(frame,wx,wy,wz+worldZOffset)
            end
        end
        facts[token] = fact
    end

    -- 先只发现重复候选；单位可真实重合，重复世界坐标本身不能覆盖任何事实。只允许即使世界点在后方也读取原生
    -- 屏幕，先收集独立证据再决定。
    for i=1,#ordered-1 do
        local a=facts[ordered[i]]
        if a.wx~=nil then
            for j=i+1,#ordered do
                local b=facts[ordered[j]]
                if b.wx~=nil then
                    local dx,dy,dz=a.wx-b.wx,a.wy-b.wy,a.wz-b.wz
                    if dx*dx+dy*dy+dz*dz<=aliasWorldDistanceSq then
                        a.aliasCandidate,b.aliasCandidate=true,true
                    end
                end
            end
        end
    end

    -- 第二遍读取原生屏幕事实；唯一且确定后方单位仍优化为不读屏幕直接拒绝。只有世界前向事实可疑的别名候选例外。
    for _,token in ipairs(ordered) do
        local fact=facts[token]
        local worldAvailable=fact.wx~=nil and (not requireFront or fact.forward~=nil)
        local definitelyBehind=requireFront and worldAvailable and fact.forward<=frontEpsilon
        -- 非 strict 可直接用本次 Native screen，world 仅作回退；strict 仍须证明 world/front。
        -- 不能恢复因 RU 空间不一致而停用的全局相机门。
        if screenFirst then
            fact.nativeX,fact.nativeY,fact.nativeDepth,fact.nativeErr=fact.x,fact.y,fact.depth,fact.nativeError
        elseif not requireFront or (worldAvailable and (not definitelyBehind or fact.aliasCandidate==true)) then
            local x,y,depth,err=self:ProjectUnit(token)
            fact.nativeX,fact.nativeY,fact.nativeDepth,fact.nativeErr=x,y,depth,err
        end
    end

    -- 只有独立原生屏幕事实与重复世界事实明显冲突才确认别名，使本批次内屏幕事实能高于 world/camera 一致性。
    for i=1,#ordered-1 do
        local a=facts[ordered[i]]
        if a.aliasCandidate==true and a.nativeX~=nil then
            for j=i+1,#ordered do
                local b=facts[ordered[j]]
                if b.aliasCandidate==true and b.nativeX~=nil and a.wx~=nil and b.wx~=nil then
                    local wdx,wdy,wdz=a.wx-b.wx,a.wy-b.wy,a.wz-b.wz
                    if wdx*wdx+wdy*wdy+wdz*wdz<=aliasWorldDistanceSq then
                        local sdx,sdy=a.nativeX-b.nativeX,a.nativeY-b.nativeY
                        if sdx*sdx+sdy*sdy>=aliasScreenSeparationSq then
                            a.worldAliased,b.worldAliased=true,true
                        end
                    end
                end
            end
        end
    end

    local fallbackCamera
    for _,token in ipairs(ordered) do
        local fact=facts[token]
        local wx,forward=fact.wx,fact.forward
        if requireFront and (wx==nil or forward==nil) then
            out[token]={visible=false,reason=fact.worldErr or "unit_world_position_unavailable"}
        elseif requireFront and forward<=frontEpsilon and fact.worldAliased~=true then
            self.metrics.behindCameraRejects=(tonumber(self.metrics.behindCameraRejects) or 0)+1
            out[token]={visible=false,reason="behind_camera",forward=forward}
        elseif fact.nativeErr=="behind_camera" then
            -- Native 明确给非正 depth 时已证明不可见，不能用 world fallback 复活端点；缺 depth 仍兼容未知，不伪造 behind。
            out[token]={visible=false,reason="behind_camera",forward=forward}
        elseif fact.worldAliased==true then
            -- 此处不能用摄像机投影，它来自已证明不一致的世界事实；原生端点仅本调用有效。
            if fact.nativeX~=nil and fact.nativeY~=nil then
                self.metrics.worldAliasGuards=(tonumber(self.metrics.worldAliasGuards) or 0)+1
                out[token]={visible=true,x=fact.nativeX,y=fact.nativeY,depth=fact.nativeDepth or 1,
                    source="native_world_alias_guard",forward=forward,worldAliased=true}
            else
                out[token]={visible=false,reason=fact.nativeErr or "world_alias_native_unavailable",forward=forward,worldAliased=true}
            end
            else
            local cameraX,cameraY,cameraDepth=fact.cameraX,fact.cameraY,fact.cameraDepth
            local x,y,depth,err=fact.nativeX,fact.nativeY,fact.nativeDepth,fact.nativeErr
            local sourceName="native_unit"

            if fact.aliasCandidate==true then
                -- 疑似别名的 world 不能再推导 Camera 兜底，否则连线可能缩回自身。
                -- 只接受独立 Native 屏幕证据，缺失或无法消除歧义时拒绝该端点。
                if x~=nil and y~=nil then
                    self.metrics.aliasNativeKept=(tonumber(self.metrics.aliasNativeKept) or 0)+1
                    out[token]={visible=true,x=x,y=y,depth=depth or 1,
                        source="native_alias_candidate",forward=forward,aliasCandidate=true}
                else
                    self.metrics.aliasNativeRejects=(tonumber(self.metrics.aliasNativeRejects) or 0)+1
                    out[token]={visible=false,reason=err or "alias_candidate_native_unavailable",
                        forward=forward,aliasCandidate=true}
                end
            else

            -- Native 坐标优先，不能因与 Camera 差超视口 10% 就替换；错误空间也可能在 Camera 侧。兼容校验参数继续忽略。
            if x~=nil and y~=nil then
            elseif cameraX~=nil and cameraY~=nil then
                x,y,depth=cameraX,cameraY,cameraDepth
                sourceName="camera_world"
            end

            if (x==nil or y==nil) and wx~=nil then
                if cameraX~=nil and cameraY~=nil then
                    x,y,depth=cameraX,cameraY,cameraDepth
                    sourceName="camera_world"
                elseif frame~=nil then
                    x,y,depth=self:_ProjectWithCameraFrame(frame,wx,fact.wy,fact.wz+worldZOffset)
                    sourceName="camera_world"
                else
                    fallbackCamera = fallbackCamera or { attempted=preferCameraFallback }
                    x,y,depth,err=ProjectWorld(self,wx,fact.wy,fact.wz+worldZOffset,fallbackCamera)
                    sourceName="world_fallback"
                end
            end
            if x~=nil and y~=nil and (depth==nil or depth>0) then
                out[token]={visible=true,x=x,y=y,depth=depth or 1,source=sourceName,forward=forward}
            elseif depth~=nil and depth<=0 then
                -- 同一可见性约束也应用于world Native返回值，不能把负深度标成visible。
                out[token]={visible=false,reason="behind_camera",forward=forward}
            else
                out[token]={visible=false,reason=err or "unit_projection_unavailable",forward=forward}
            end
            end
        end
    end
    -- 仅返还本次端点证据，不跨帧缓存目标或打印聊天。调用方最多保留自身有限token；
    -- screen/world错误分开，避免下一次仍只收到 unit_projection_unavailable 无法定位层级。
    for _,token in ipairs(ordered) do
        local row,fact=out[token],facts[token]
        if row and fact then row.nativeError=fact.nativeErr;row.worldError=fact.worldErr end
    end
    return out,"ready"
end

P.FrontHemisphereBatchContractVersion = 1
P.UnitProjectionConsistencyContractVersion = 1
P.UnitWorldAliasGuardContractVersion = 1
P.WorldBatchIndexContractVersion = 1
P.WorldBatchFactsContractVersion = 2
P.WorldBatchAnchorCalibrationContractVersion = 2
P.RangeMetricWorldUnitContractVersion = 1
P.RangeMetricScreenScaleApplyContractVersion = 1
P.CameraUnavailableNativeFallbackContractVersion = 1

function P:GetHealth()
    return { version=self.version, unitReads=tonumber(self.metrics.unitReads) or 0, worldReads=tonumber(self.metrics.worldReads) or 0,
        distanceReads=tonumber(self.metrics.distanceReads) or 0, rangeMetricSamples=tonumber(self.metrics.rangeMetricSamples) or 0,
        rangeMetricAccepted=tonumber(self.metrics.rangeMetricAccepted) or 0, rangeProjectionScaleAccepted=tonumber(self.metrics.rangeProjectionScaleAccepted) or 0,
        rangeMetricCalibration=self.rangeMetricCalibration,
        nativeProjects=tonumber(self.metrics.nativeProjects) or 0, cameraProjects=tonumber(self.metrics.cameraProjects) or 0,
        cameraBatches=tonumber(self.metrics.cameraBatches) or 0, failures=tonumber(self.metrics.failures) or 0,
        failuresByReason=self.metrics.failuresByReason, lastFailure=self.metrics.lastFailure,
        unitBatches=tonumber(self.metrics.unitBatches) or 0, behindCameraRejects=tonumber(self.metrics.behindCameraRejects) or 0,
        nativeScaleReconciles=tonumber(self.metrics.nativeScaleReconciles) or 0,
        nativeConsistencyFallbacks=tonumber(self.metrics.nativeConsistencyFallbacks) or 0,
        worldAliasGuards=tonumber(self.metrics.worldAliasGuards) or 0,
        aliasNativeKept=tonumber(self.metrics.aliasNativeKept) or 0,
        aliasNativeRejects=tonumber(self.metrics.aliasNativeRejects) or 0,
        nativeCameraFallbacks=tonumber(self.metrics.nativeCameraFallbacks) or 0,
        viewportRejects=tonumber(self.metrics.viewportRejects) or 0 }
end
