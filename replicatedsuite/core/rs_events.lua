-- Replicated Suite · 隔离原生事件与内部总线
-- 作者：Replicated
-- QQ群：1104129461
-- 隔离事件总线使用私有隐藏 Window，绝不替换其他插件的 UIParent:SetEventHandler 回调。
if ReplicatedSuite == nil or ReplicatedSuite.BootError ~= nil then return end
local S = ReplicatedSuite

S.Events = {
    version = 4,
    host = nil,
    listeners = {},
    internalListeners = {},
    registered = {},
    ownerModules = {},
    running = false,
    registerFailures = 0,
    unregisterFailures = 0,
    startFailures = 0,
    subscribeFailures = 0,
    optionalTopics = {},
    optionalRegisterFailures = 0,
    optionalUnavailable = {},
    parkedRegistrations = {},
    unregisterCapability = nil,
    unregisterSkipped = 0,
    ownerReleaseContractVersion = 1,
    -- Owner 释放立即取消在途回调；Epoch 区分同代 Stop/Start，事件参数仍保持 owner-first。
    dispatchEpoch = 0,
    -- 全局 UI 事件单独桥接，不能假定私有 Window:RegisterEvent 会收到；每个事件只注册一个可释放的 Native 回调。
    globalBridges = {}, globalRegisterFailures = 0, globalReleaseFailures = 0,
    lifecycleContractVersion = 1,
}
local E = S.Events


local function ListenerListIsOptional(list)
    if type(list) ~= "table" or #list <= 0 then return nil end
    for _, listener in ipairs(list) do
        if listener.optional ~= true then return false end
    end
    return true
end

local function Emit(level, code, message, context)
    local diag = S.DiagnosticsManager
    if type(diag) == "table" and type(diag.RateLimited) == "function" then
        diag:RateLimited(level, "events", code, 3000, message, context)
    elseif type(diag) == "table" and type(diag.Emit) == "function" then
        diag:Emit(level, "events", code, message, context)
    end
end

function E:BindOwner(owner, moduleId)
    if owner == nil or moduleId == nil or tostring(moduleId) == "" then return false end
    self.ownerModules[owner] = tostring(moduleId)
    return true
end

function E:RegisterOptional(eventName)
    eventName = tostring(eventName or "")
    if eventName == "" then return false end
    if self.registered[eventName] == true then
        self.optionalUnavailable[eventName] = nil
        self.parkedRegistrations[eventName] = nil
        return true
    end
    if self.host == nil or type(self.host.RegisterEvent) ~= "function" then
        self.optionalRegisterFailures = self.optionalRegisterFailures + 1
        self.optionalUnavailable[eventName] = (tonumber(self.optionalUnavailable[eventName]) or 0) + 1
        Emit("warning", "OPTIONAL_EVENT_REGISTER_UNAVAILABLE", "可选原生事件不可用，功能将降级", { event = eventName })
        return false
    end
    local ok, result = pcall(function() return self.host:RegisterEvent(eventName) end)
    if ok and result ~= false then
        self.registered[eventName] = true
        self.optionalUnavailable[eventName] = nil
        return true
    end
    self.optionalRegisterFailures = self.optionalRegisterFailures + 1
    self.optionalUnavailable[eventName] = (tonumber(self.optionalUnavailable[eventName]) or 0) + 1
    Emit("warning", "OPTIONAL_EVENT_REGISTER_FAILED", "可选原生事件注册失败，功能将降级", { event = eventName })
    return false
end

function E:SubscribeOptional(eventName, owner, callback)
    if type(eventName) ~= "string" or eventName == "" or type(callback) ~= "function" then return false end
    if self.running == true and self.registered[eventName] ~= true then
        if self:RegisterOptional(eventName) ~= true then return false end
    end
    self.optionalTopics[eventName] = self.optionalTopics[eventName] ~= false
    self.parkedRegistrations[eventName] = nil
    self.listeners[eventName] = self.listeners[eventName] or {}
    local ownerLabel = type(owner) == "table" and (owner.Id or owner.id or owner.Name or owner.name) or nil
    local moduleId = self.ownerModules[owner] or tostring(ownerLabel or "suite")
    table.insert(self.listeners[eventName], { owner = owner, callback = callback, label = tostring(ownerLabel or "listener"), moduleId = moduleId, optional = true })
    return true
end

function E:Subscribe(eventName, owner, callback)
    if type(eventName) ~= "string" or eventName == "" or type(callback) ~= "function" then return false end
    -- RegisterEvent 属于订阅事务；原生注册和必需监听器都提交后，才能把可选主题升级为必需。
    if self.running == true and self.registered[eventName] ~= true then
        if self:Register(eventName) ~= true then
            self.subscribeFailures = self.subscribeFailures + 1
            Emit("error", "EVENT_SUBSCRIBE_REGISTER_FAILED", "原生事件注册失败，订阅未提交", { event = eventName })
            return false
        end
    end
    self.parkedRegistrations[eventName] = nil
    self.listeners[eventName] = self.listeners[eventName] or {}
    local ownerLabel = type(owner) == "table" and (owner.Id or owner.id or owner.Name or owner.name) or nil
    local moduleId = self.ownerModules[owner] or tostring(ownerLabel or "suite")
    table.insert(self.listeners[eventName], { owner = owner, callback = callback, label = tostring(ownerLabel or "listener"), moduleId = moduleId })
    self.optionalTopics[eventName] = false
    return true
end

function E:Unsubscribe(eventName, owner)
    local list = self.listeners[eventName]
    if type(list) ~= "table" then return 0 end
    local kept, removed = {}, 0
    for _, listener in ipairs(list) do
        -- 所有分发快照共用撤销标记；只换 list 无法阻止旧快照继续调用 Owner。
        -- 保留 callback/owner 到当前栈退回，避免破坏正在执行的回调。
        if listener.owner == owner then
            listener.cancelled = true
            removed = removed + 1
        else kept[#kept + 1] = listener end
    end
    if #kept > 0 then
        self.listeners[eventName] = kept
        self.optionalTopics[eventName] = ListenerListIsOptional(kept) == true
    else
        self.listeners[eventName] = nil
        self.optionalTopics[eventName] = nil
        self.optionalUnavailable[eventName] = nil
        self:Unregister(eventName)
    end
    return removed
end

function E:UnsubscribeOwner(owner)
    if owner == nil then return 0 end
    local removed = 0
    for eventName, list in pairs(self.listeners) do
        if type(list) == "table" then
            local kept = {}
            for _, listener in ipairs(list) do
                -- 撤销标记同时使旧分发快照失效；字段留到当前回调结束后回收。
                if listener.owner == owner then
                    listener.cancelled = true
                    removed = removed + 1
                else kept[#kept + 1] = listener end
            end
            if #kept > 0 then
                self.listeners[eventName] = kept
                self.optionalTopics[eventName] = ListenerListIsOptional(kept) == true
            else
                self.listeners[eventName] = nil
                self.optionalTopics[eventName] = nil
                self.optionalUnavailable[eventName] = nil
                self:Unregister(eventName)
            end
        end
    end
    self.ownerModules[owner] = nil
    return removed
end

-- 内部主题不调用 Native RegisterEvent，观察 Feature 不应扩大游戏事件订阅。
function E:SubscribeInternal(topic, owner, callback)
    topic = tostring(topic or "")
    if topic == "" or type(callback) ~= "function" then return false end
    self.internalListeners[topic] = self.internalListeners[topic] or {}
    local list = self.internalListeners[topic]
    list[#list + 1] = { owner = owner, callback = callback }
    return true
end

function E:UnsubscribeInternal(topic, owner)
    topic = tostring(topic or "")
    local list = self.internalListeners[topic]
    if type(list) ~= "table" then return 0 end
    local kept, removed = {}, 0
    for _, listener in ipairs(list) do
        -- 撤销旧快照的执行权，保留当前回调仍在使用的字段。
        if listener.owner == owner then
            listener.cancelled = true
            removed = removed + 1
        else kept[#kept + 1] = listener end
    end
    if #kept > 0 then self.internalListeners[topic] = kept else self.internalListeners[topic] = nil end
    self:ReleaseUnusedGlobalBridges()
    return removed
end

function E:UnsubscribeInternalOwner(owner)
    if owner == nil then return 0 end
    local removed = 0
    for topic, list in pairs(self.internalListeners) do
        if type(list) == "table" then
            local kept = {}
            for _, listener in ipairs(list) do
                -- 撤销旧快照的执行权，保留当前回调仍在使用的字段。
                if listener.owner == owner then
                    listener.cancelled = true
                    removed = removed + 1
                else kept[#kept + 1] = listener end
            end
            if #kept > 0 then self.internalListeners[topic] = kept else self.internalListeners[topic] = nil end
        end
    end
    self:ReleaseUnusedGlobalBridges()
    return removed
end

function E:ReleaseUnusedGlobalBridges(force)
    for name,row in pairs(self.globalBridges)do
        if (force or self.internalListeners[row.topic]==nil)and not row.releaseFailed then
            -- 先撤销在途 Native 闭包的执行权，再释放精确 handler；不移除游戏/其它插件的订阅。
            row.active=false
            local ok=S.Api and S.Api:ActionCapability("UIParent:ReleaseEventHandler",row.host,"ReleaseEventHandler",name,row.handler)
            if ok~=true then
                -- 释放被拒后保留一个永不执行的记录，禁止重新注册累积闭包或每次内部取消都重复尝试。
                self.globalReleaseFailures=self.globalReleaseFailures+1;row.releaseFailed=true
            else self.globalBridges[name]=nil end
        end
    end
end
function E:SubscribeGlobalOptional(name,owner,callback)
    if type(name)~="string"or name==""or type(callback)~="function"or owner==nil then return false end
    local row=self.globalBridges[name]
    if row and not row.active then return false end
    local topic="native.global."..name
    if row==nil then
        local host,api=rawget(_G,"UIParent"),S.Api
        -- 不注册无法释放的全局回调，避免禁用/重载累积；缺此入口不影响现有私有事件和手动功能。
        if not api or not host or type(host.SetEventHandler)~="function"or type(host.ReleaseEventHandler)~="function"
            or api:IsCapabilityAllowed("UIParent:SetEventHandler")~=true or api:IsCapabilityAllowed("UIParent:ReleaseEventHandler")~=true then
            self.globalRegisterFailures=self.globalRegisterFailures+1;return false
        end
        row={host=host,topic=topic,active=true};local generation=S.Generation
        row.handler=function(...)
            if ReplicatedSuite~=S or S.Generation~=generation or not E.running or not row.active then return end
            return E:Publish(topic,...)
        end
        local ok=api:ActionCapability("UIParent:SetEventHandler",host,"SetEventHandler",name,row.handler)
        if ok~=true then row.active=false;self.globalRegisterFailures=self.globalRegisterFailures+1;return false end
        self.globalBridges[name]=row
    end
    return self:SubscribeInternal(topic,owner,callback)
end
function E:UnsubscribeGlobalOwner(owner)
    local topics={};for _,row in pairs(self.globalBridges)do topics[#topics+1]=row.topic end
    local removed=0;for _,topic in ipairs(topics)do removed=removed+self:UnsubscribeInternal(topic,owner)end
    return removed
end

local singleArgumentFrames, singleArgumentDepth = {}, 0
local RETAINED_CALLBACK_DEPTH = 8

local function InvokeSingleArgument(listener, argument)
    singleArgumentDepth = singleArgumentDepth + 1
    local frame = singleArgumentFrames[singleArgumentDepth]
    if frame == nil then
        frame = {}
        frame.invoke = function() frame.callback(frame.owner, frame.argument) end
        if singleArgumentDepth <= RETAINED_CALLBACK_DEPTH then singleArgumentFrames[singleArgumentDepth] = frame end
    end
    frame.callback, frame.owner, frame.argument = listener.callback, listener.owner, argument
    local ok, err = xpcall(frame.invoke, S.SafeTraceback)
    frame.callback, frame.owner, frame.argument = nil, nil, nil
    singleArgumentDepth = singleArgumentDepth - 1
    return ok, err
end

function E:Publish(topic, ...)
    topic = tostring(topic or "")
    local list = self.internalListeners[topic]
    if type(list) ~= "table" then return 0 end
    -- 位置等单参数主题复用有界工作帧，Lua 5.1 的 xpcall 仍隔离失败，嵌套各占一帧。
    local argCount = select("#", ...)
    local argument, args
    if argCount == 1 then argument = (...) else args = { ... } end
    -- 新增订阅延至下一次 Publish；Stop/Generation 变化中断快照，即使同代立即重启。
    local epoch, generation = self.dispatchEpoch, S.Generation
    local count = #list
    local delivered = 0
    for index = 1, count do
        if self.dispatchEpoch ~= epoch or S.Generation ~= generation then break end
        local listener = list[index]
        if listener ~= nil and listener.cancelled ~= true and type(listener.callback) == "function" then
            local ok, err
            if argCount == 1 then
                ok, err = InvokeSingleArgument(listener, argument)
            else
                ok, err = xpcall(function()
                    listener.callback(listener.owner, unpack(args, 1, argCount))
                end, S.SafeTraceback)
            end
            if ok then
                delivered = delivered + 1
            else
                S.LastInternalEventError = { topic = topic, error = tostring(err or "unknown") }
            end
        end
    end
    return delivered
end

function E:Unregister(eventName)
    eventName = tostring(eventName or "")
    if eventName == "" or self.registered[eventName] ~= true then return true end

    -- 部分 RU 版本有 RegisterEvent 却无 UnregisterEvent；撤销监听权后将事件留在隐藏宿主并忽略，直到宿主关闭。
    if self.host == nil or type(self.host.UnregisterEvent) ~= "function" then
        self.unregisterCapability = false
        if self.parkedRegistrations[eventName] ~= true then
            self.unregisterSkipped = (tonumber(self.unregisterSkipped) or 0) + 1
        end
        self.parkedRegistrations[eventName] = true
        return true, "parked"
    end
    self.unregisterCapability = true
    local ok, result = pcall(function() return self.host:UnregisterEvent(eventName) end)
    if ok and result ~= false then
        self.registered[eventName] = nil
        self.parkedRegistrations[eventName] = nil
        return true
    end
    self.unregisterFailures = self.unregisterFailures + 1
    Emit("warning", "EVENT_UNREGISTER_FAILED", "原生事件注销失败", { event = eventName })
    return false
end

function E:Register(eventName)
    eventName = tostring(eventName or "")
    if eventName == "" then return false end
    if self.registered[eventName] == true then return true end
    if self.host == nil or type(self.host.RegisterEvent) ~= "function" then
        self.registerFailures = self.registerFailures + 1
        Emit("error", "EVENT_REGISTER_UNAVAILABLE", "原生事件注册接口不可用", { event = eventName })
        return false
    end
    local ok, result = pcall(function() return self.host:RegisterEvent(eventName) end)
    if ok and result ~= false then self.registered[eventName] = true; return true end
    self.registerFailures = self.registerFailures + 1
    Emit("error", "EVENT_REGISTER_FAILED", "原生事件注册失败", { event = eventName })
    return false
end

local nativeFrames, nativeDepth = {}, 0
local INLINE_NATIVE_ARGUMENTS = 4

local function InvokeShortNative(listener, count, first, second, third, fourth)
    nativeDepth = nativeDepth + 1
    local frame = nativeFrames[nativeDepth]
    if frame == nil then
        frame = { args = {} }
        frame.invoke = function() frame.callback(frame.owner, unpack(frame.args, 1, frame.count)) end
        if nativeDepth <= RETAINED_CALLBACK_DEPTH then nativeFrames[nativeDepth] = frame end
    end
    local args = frame.args
    args[1], args[2], args[3], args[4] = first, second, third, fourth
    frame.callback, frame.owner, frame.count = listener.callback, listener.owner, count
    local ok, err = xpcall(frame.invoke, S.SafeTraceback)
    frame.callback, frame.owner = nil, nil
    args[1], args[2], args[3], args[4] = nil, nil, nil, nil
    nativeDepth = nativeDepth - 1
    return ok, err
end

function E:Dispatch(eventName, ...)
    local list = self.listeners[eventName]
    if type(list) ~= "table" then return end
    local argCount = select("#", ...)
    local first, second, third, fourth = ...
    local args
    if argCount > INLINE_NATIVE_ARGUMENTS then args = { ... } end
    -- 短原生事件复用工作帧，长事件保留原参数路径。显式参数数量保留中间和末尾的 nil。
    -- 只冻结本次订阅数量，不冻结生命周期权限；取消立即生效，新增下次分发。
    -- 复用原 list + 撤销标记，无每事件 listener 副本；重载/Stop/Start 均不能复活旧快照。
    local epoch, generation = self.dispatchEpoch, S.Generation
    local listenerCount = #list
    for index = 1, listenerCount do
        if self.dispatchEpoch ~= epoch or S.Generation ~= generation then break end
        local listener = list[index]
        if listener ~= nil and listener.cancelled ~= true and type(listener.callback) == "function" then
            local moduleId = tostring(listener.moduleId or listener.label or "suite")
            local label = "event:" .. tostring(eventName) .. ":" .. moduleId
            local token = S.PerformanceMonitor and S.PerformanceMonitor:Begin(label, moduleId) or nil
            local ok, err
            if args ~= nil then
                ok, err = xpcall(function()
                    listener.callback(listener.owner, unpack(args, 1, argCount))
                end, S.SafeTraceback)
            elseif argCount == 1 then
                ok, err = InvokeSingleArgument(listener, first)
            else
                ok, err = InvokeShortNative(listener, argCount, first, second, third, fourth)
            end
            if S.PerformanceMonitor ~= nil then S.PerformanceMonitor:End(token) end
            if not ok then S.LastEventError = { event = tostring(eventName), error = tostring(err or "unknown") } end
        end
    end
end

function E:Start()
    if self.running == true then return true end
    local factory = S.NativeObjectFactory
    if type(factory) ~= "table" or type(factory.CreateWindow) ~= "function" then self.startFailures = self.startFailures + 1; return false end
    local host = factory:CreateWindow(S.PhysicalId("event_host"), "UIParent", "")
    if host == nil then self.startFailures = self.startFailures + 1; return false end
    if type(host.Show)=="function" then host:Show(false) end
    if type(host.SetHandler)~="function" then self.startFailures = self.startFailures + 1; return false end
    -- Generation 只能区分重载；Host + Epoch 还须隔离同代重启及无法解绑的旧 Native Handler。
    self.dispatchEpoch = self.dispatchEpoch + 1
    local epoch = self.dispatchEpoch
    local generation = S.Generation
    local handlerOk, handlerResult = pcall(function()
        return host:SetHandler("OnEvent", function(_, eventName, ...)
            if S.Generation ~= generation or E.running ~= true or E.host ~= host or E.dispatchEpoch ~= epoch then return end
            E:Dispatch(eventName, ...)
        end)
    end)
    if handlerOk ~= true or handlerResult == false then
        if type(host.Show)=="function" then pcall(function() host:Show(false) end) end
        self.startFailures = self.startFailures + 1
        return false
    end
    self.host = host
    self.running = true
    local names = {}
    for eventName in pairs(self.listeners) do names[#names + 1] = eventName end
    table.sort(names)
    for _, eventName in ipairs(names) do
        local optional = self.optionalTopics[eventName] == true
        local registeredOk
        if optional == true then registeredOk = self:RegisterOptional(eventName)
        else registeredOk = self:Register(eventName) end
        if registeredOk ~= true and optional ~= true then
            local registeredNames = {}
            for registeredName in pairs(self.registered) do registeredNames[#registeredNames + 1] = registeredName end
            for _, registeredName in ipairs(registeredNames) do self:Unregister(registeredName) end
            self.registered = {}
            self.running = false
            if type(host.ReleaseHandler) == "function" then pcall(function() host:ReleaseHandler("OnEvent") end) end
            if type(host.Show)=="function" then pcall(function() host:Show(false) end) end
            self.host = nil
            self.startFailures = self.startFailures + 1
            Emit("error", "EVENT_BUS_START_ROLLBACK", "事件总线启动事务回滚：存在无法注册的必需原生事件", { event = eventName })
            return false
        end
    end
    return true
end

function E:GetHealth()
    local nativeTopics, nativeListeners, internalTopics, internalListeners, registered = 0, 0, 0, 0, 0
    for _, list in pairs(self.listeners or {}) do nativeTopics = nativeTopics + 1; nativeListeners = nativeListeners + (type(list) == "table" and #list or 0) end
    for _, list in pairs(self.internalListeners or {}) do internalTopics = internalTopics + 1; internalListeners = internalListeners + (type(list) == "table" and #list or 0) end
    local parked = 0
    for eventName in pairs(self.registered or {}) do
        registered = registered + 1
        if self.parkedRegistrations[eventName] == true then parked = parked + 1 end
    end
    return {
        version = self.version, running = self.running == true, nativeTopics = nativeTopics, nativeListeners = nativeListeners,
        globalRegisterFailures=self.globalRegisterFailures,globalReleaseFailures=self.globalReleaseFailures,
        internalTopics = internalTopics, internalListeners = internalListeners, registered = registered,
        registerFailures = self.registerFailures, unregisterFailures = self.unregisterFailures,
        startFailures = self.startFailures, subscribeFailures = self.subscribeFailures,
        optionalRegisterFailures = self.optionalRegisterFailures, optionalUnavailable = self.optionalUnavailable,
        parkedRegistrations = parked, unregisterCapability = self.unregisterCapability,
        unregisterSkipped = tonumber(self.unregisterSkipped) or 0,
        nativeUnregisterSupported = self.unregisterCapability,
        ownerReleaseContractVersion = tonumber(self.ownerReleaseContractVersion) or 0,
        lifecycleContractVersion = self.lifecycleContractVersion,
    }
end

function E:Stop()
    -- 先撤销在途分发和旧 Native 闭包，再释放订阅；禁止先清表却留下快照可调用。
    self.dispatchEpoch = self.dispatchEpoch + 1
    self:ReleaseUnusedGlobalBridges(true)
    self.running = false
    local registeredNames = {}
    for eventName in pairs(self.registered or {}) do registeredNames[#registeredNames + 1] = eventName end
    for _, eventName in ipairs(registeredNames) do self:Unregister(eventName) end
    self.listeners = {}
    self.internalListeners = {}
    self.registered = {}
    self.ownerModules = {}
    self.optionalTopics = {}
    self.optionalUnavailable = {}
    self.parkedRegistrations = {}
    self.unregisterCapability = nil
    self.unregisterSkipped = 0
    local host = self.host
    if host ~= nil then
        if type(host.ReleaseHandler) == "function" then
            pcall(function() host:ReleaseHandler("OnEvent") end)
        end
        pcall(function() host:Show(false) end)
    end
    self.host = nil
end
