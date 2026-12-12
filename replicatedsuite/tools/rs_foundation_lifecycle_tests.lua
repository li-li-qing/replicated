-- Replicated Suite · 基础层生命周期测试
-- 作者：Replicated
-- QQ群：1104129461
-- 用真实事件、调度和合并刷新检查回调重入与释放；只替换原生宿主、时钟和遥测。
-- 取消归发起者管理，替身不实现被测的调度逻辑。
local passed, failed = 0, 0
local function Test(name, callback)
    local ok, err = xpcall(callback, function(e) return tostring(e) .. "\n" .. debug.traceback() end)
    if ok then passed = passed + 1; print("PASS foundation-lifecycle " .. name)
    else failed = failed + 1; print("FAIL foundation-lifecycle " .. name .. ": " .. tostring(err)) end
end
local function Equal(actual, expected, message)
    assert(actual == expected, (message or "unexpected value") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual))
end
local function Boot()
    local clock, hosts, diagnostics = 0, {}, {}
    local S = { Generation = 1, SafeTraceback = function(e) return tostring(e) end }
    ReplicatedSuite = S
    S.NowMs = function() return clock end
    S.AdvanceClock = function(dt) clock = clock + dt end
    S.PhysicalId = function(id) return id end
    S.SafeChat = function() end
    S.WarnOnce = function() end
    local function CreateHost()
        local host = { handlers = {}, registered = {} }
        function host:SetHandler(name, callback) self.handlers[name] = callback; return true end
        function host:RegisterEvent(name) self.registered[name] = true; return true end
        -- 故意不提供 ReleaseHandler/UnregisterEvent，覆盖 RU 能力缺失与迟到回调。
        function host:Show() return true end
        function host:SetExtent() return true end
        function host:AddAnchor() return true end
        hosts[#hosts + 1] = host
        return host
    end
    S.NativeObjectFactory = { CreateWindow = CreateHost, CreateEmptyWidget = CreateHost }
    S.DiagnosticsManager = {
        RateLimited = function(_, level, source, code, _, message, context)
            diagnostics[#diagnostics + 1] = { level = level, source = source, code = code, message = message, context = context }
        end,
    }
    dofile("core/rs_events.lua")
    dofile("core/rs_scheduler.lua")
    dofile("core/rs_refresh_coordinator.lua")
    local function Tick(dt)
        local driver = assert(S.Scheduler.driver, "scheduler driver required")
        driver.handlers.OnUpdate(driver, dt or 50)
    end
    return S, Tick, hosts, diagnostics
end

-- 取消与快照：新增订阅从下一次事件开始；已取消订阅不能消费在途事件。
for _, native in ipairs({ false, true }) do
    local mode = native and "native" or "internal"
    local subscribe = native and "Subscribe" or "SubscribeInternal"
    local unsubscribe = native and "Unsubscribe" or "UnsubscribeInternal"
    local release = native and "UnsubscribeOwner" or "UnsubscribeInternalOwner"
    local publish = native and "Dispatch" or "Publish"
    Test(mode .. " unsubscribe before turn fences callback", function()
        local S = Boot(); local E, owner, called = S.Events, {}, 0
        E[subscribe](E, "test", {}, function() E[unsubscribe](E, "test", owner) end)
        E[subscribe](E, "test", owner, function() called = called + 1 end)
        E[publish](E, "test")
        Equal(called, 0, "released listener executed from old list")
    end)
    Test(mode .. " owner release before turn fences callback", function()
        local S = Boot(); local E, owner, called = S.Events, {}, 0
        E[subscribe](E, "test", {}, function() E[release](E, owner) end)
        E[subscribe](E, "test", owner, function() called = called + 1 end)
        E[publish](E, "test")
        Equal(called, 0, "released owner received event")
    end)
    Test(mode .. " new subscriber waits for next event", function()
        local S = Boot(); local E, added, called = S.Events, false, 0
        E[subscribe](E, "test", {}, function()
            if not added then added = true; E[subscribe](E, "test", {}, function() called = called + 1 end) end
        end)
        E[publish](E, "test"); Equal(called, 0)
        E[publish](E, "test"); Equal(called, 1)
    end)
    Test(mode .. " release and resubscribe cannot revive old listener", function()
        local S = Boot(); local E, owner, changed, oldCalls, newCalls = S.Events, {}, false, 0, 0
        E[subscribe](E, "test", {}, function()
            if not changed then
                changed = true; E[release](E, owner)
                E[subscribe](E, "test", owner, function() newCalls = newCalls + 1 end)
            end
        end)
        E[subscribe](E, "test", owner, function() oldCalls = oldCalls + 1 end)
        E[publish](E, "test"); Equal(oldCalls, 0); Equal(newCalls, 0)
        E[publish](E, "test"); Equal(newCalls, 1)
    end)
    Test(mode .. " Stop fences in-flight snapshot", function()
        local S = Boot(); local E, called = S.Events, 0
        E[subscribe](E, "test", {}, function() E:Stop() end)
        E[subscribe](E, "test", {}, function() called = called + 1 end)
        E[publish](E, "test"); Equal(called, 0, "stopped event bus kept delivering")
    end)
    Test(mode .. " owner-first nil-preserving delivery", function()
        local S = Boot(); local E, owner, called = S.Events, {}, 0
        E[subscribe](E, "test", owner, function(actualOwner, ...)
            Equal(actualOwner, owner); Equal(select("#", ...), 4)
            local a, b, c, d = ...; Equal(a, 7); Equal(b, nil); Equal(c, false); Equal(d, nil)
            called = called + 1
        end)
        E[publish](E, "test", 7, nil, false, nil); Equal(called, 1)
    end)
    Test(mode .. " failing callback does not skip healthy subscribers", function()
        local S = Boot(); local E, called = S.Events, 0
        E[subscribe](E, "test", {}, function() error("injected listener failure") end)
        E[subscribe](E, "test", {}, function() called = called + 1 end)
        E[publish](E, "test"); Equal(called, 1)
    end)
end
Test("native old host remains fenced across same-generation restart", function()
    local S = Boot(); local E, called = S.Events, 0
    E:Subscribe("test", {}, function() end); assert(E:Start())
    local oldHost = E.host
    E:Stop(); E:Subscribe("test", {}, function() called = called + 1 end); assert(E:Start())
    oldHost.handlers.OnEvent(oldHost, "test"); Equal(called, 0, "old host became live after restart")
    E.host.handlers.OnEvent(E.host, "test"); Equal(called, 1)
end)
Test("internal nested publish respects cancellation", function()
    local S = Boot(); local E, owner, nested, called = S.Events, {}, false, 0
    E:SubscribeInternal("test", {}, function()
        if not nested then nested = true; E:UnsubscribeInternalOwner(owner); E:Publish("test") end
    end)
    E:SubscribeInternal("test", owner, function() called = called + 1 end)
    E:Publish("test"); Equal(called, 0)
end)

Test("manual pause overrides fault auto-recovery", function()
    local S = Boot(); local Q = S.Scheduler
    assert(Q:AddTask("fault", 50, function() error("injected fault") end))
    for _ = 1, 3 do assert(not Q:RunTask("fault")) end
    assert(Q:GetTaskState("fault").faultedAtMs ~= nil)
    Q:SetEnabled("fault", false); Q:RecoverFaultedTasks(100000)
    Equal(Q:GetTaskState("fault").enabled, false, "explicit pause was overridden")
end)
Test("fault still auto-recovers when owner did not pause", function()
    local S = Boot(); local Q = S.Scheduler
    Q:AddTask("fault", 50, function() error("injected fault") end)
    for _ = 1, 3 do Q:RunTask("fault") end
    Equal(Q:RecoverFaultedTasks(1999), 0); Equal(Q:RecoverFaultedTasks(2000), 1)
    Equal(Q:GetTaskState("fault").enabled, true)
end)
Test("explicit resume clears breaker window but retains cumulative failures", function()
    local S = Boot(); local Q, broken = S.Scheduler, true
    Q:AddTask("fault", 50, function() if broken then error("injected fault") end end)
    for _ = 1, 3 do Q:RunTask("fault") end
    Q:SetEnabled("fault", false); broken = false; Q:SetEnabled("fault", true)
    Equal(Q:GetTaskState("fault").faultedAtMs, nil, "manual resume kept stale breaker")
    Equal(Q:GetTaskState("fault").failureTotal, 3); assert(Q:RunTask("fault"))
end)
Test("healthy frames visit the task list only once while visual cadence stays exact", function()
    local S, Tick = Boot()
    local Q, visual, background = S.Scheduler, 0, 0
    dofile("core/rs_frame_budget.lua")
    for i = 1, 24 do
        assert(Q:AddTask("background" .. i, 200 + i * 31, function() background = background + 1 end))
    end
    for i = 1, 6 do
        assert(Q:AddHighFrequencyTask("visual" .. i, 1, function() visual = visual + 1 end))
    end
    assert(Q:Start())
    local originalPairs, visits = pairs, 0
    pairs = function(rows)
        if rows ~= Q.tasks then return originalPairs(rows) end
        return function(source, key)
            local nextKey, value = next(source, key)
            if nextKey ~= nil then visits = visits + 1 end
            return nextKey, value
        end, rows, nil
    end
    local ok, err = pcall(function() for _ = 1, 600 do Tick(16) end end)
    pairs = originalPairs
    assert(ok, err)
    Equal(visual, 3600, "visual callback lost a frame")
    Equal(background, 450, "background callback count changed")
    Equal(visits, 18000, "healthy tasks were revisited for fault recovery")
end)
Test("retired fault rows cannot recover through replacement removal or restart", function()
    local S = Boot()
    local Q, ran = S.Scheduler, 0
    local function Break(name)
        assert(Q:AddTask(name, 50, function() error("injected fault") end))
        for _ = 1, 3 do assert(not Q:RunTask(name)) end
    end
    Break("replaced")
    Break("removed")
    Break("stopped")
    assert(Q:AddTask("replaced", 50, function() ran = ran + 1 end))
    assert(Q:RemoveTask("removed"))
    Equal(Q:RecoverFaultedTasks(2000), 1, "retired faults affected current registrations")
    assert(Q:RunTask("replaced")); Equal(ran, 1)
    Break("stopped")
    Q:Stop()
    assert(Q:AddTask("stopped", 50, function() ran = ran + 1 end))
    Equal(Q:RecoverFaultedTasks(99999), 0, "retired epoch still held failed task")
    assert(Q:RunTask("stopped")); Equal(ran, 2)
end)
Test("same-name replacement waits for next frame", function()
    local S, Tick = Boot(); local Q, called = S.Scheduler, 0
    Q:AddOneShot("a", 50, function()
        Q:AddTask("b", 50, function() called = called + 1 end, true)
    end, nil, "P0")
    Q:AddTask("b", 50, function() error("old task must be replaced") end, true)
    assert(Q:Start()); Tick(50); Equal(called, 0, "new task consumed old task's due slot")
    Tick(50); Equal(called, 1)
end)
Test("old scheduler driver stays fenced after same-generation restart", function()
    local S = Boot(); local Q, called = S.Scheduler, 0
    assert(Q:Start()); local oldDriver = Q.driver
    Q:Stop(); Q:AddTask("new", 50, function() called = called + 1 end, true); assert(Q:Start())
    oldDriver.handlers.OnUpdate(oldDriver, 50); Equal(called, 0, "old driver executed new tasks")
    Q.driver.handlers.OnUpdate(Q.driver, 50); Equal(called, 1)
end)
Test("restart inside callback cannot reuse remaining due slots", function()
    local S, Tick = Boot(); local Q, called = S.Scheduler, 0
    Q:AddOneShot("a", 50, function()
        Q:Stop(); Q:AddTask("b", 50, function() called = called + 1 end, true); assert(Q:Start())
    end, nil, "P0")
    Q:AddTask("b", 50, function() error("old b must not execute") end, true)
    assert(Q:Start()); Tick(50); Equal(called, 0)
    Equal(Q:DescribeBacklog().executedLastFrame, 0, "old frame overwrote restarted telemetry")
    Tick(50); Equal(called, 1)
end)
Test("highfrequency execution does not erase deferred background backlog", function()
    local S, Tick = Boot(); local Q, finalPending = S.Scheduler, nil
    S.FrameBudget = {
        BeginFrame = function() end,
        Request = function(_, _, priority) return priority == 1 end,
        EndFrame = function(_, pending) finalPending = pending end,
    }
    Q:AddHighFrequencyTask("visual", 1, function() end, true)
    Q:AddTask("background", 50, function() error("budget must defer background") end, true)
    assert(Q:Start()); Tick(50)
    Equal(Q:DescribeBacklog().pending, 1, "visual execution subtracted background backlog")
    Equal(finalPending, 1); Equal(Q:DescribeBacklog().deferredByBudget, 1)
end)
Test("task numeric inputs are finite before sorting and scheduling", function()
    local S = Boot(); local Q = S.Scheduler
    Q:AddTask("nan", 0/0, function() end, false, nil, 0/0, 0/0)
    local task = Q.tasks.nan
    Equal(task.priority, 3, "NaN priority escaped normalization")
    Equal(task.intervalMs, 1000); Equal(task.costUnits, 1)
    Q:SetPriority("nan", math.huge); Q:SetCost("nan", math.huge)
    Equal(task.priority, 3); Equal(task.costUnits, 1)
end)
Test("one-shot removes before callback and preserves self-reschedule", function()
    local S = Boot(); local Q, called = S.Scheduler, 0
    Q:AddOneShot("one", 50, function()
        assert(not Q:GetTaskState("one").registered)
        Q:AddOneShot("one", 50, function() called = called + 1 end)
    end)
    assert(Q:RunTask("one")); assert(Q:GetTaskState("one").registered)
    assert(Q:RunTask("one")); Equal(called, 1); assert(not Q:GetTaskState("one").registered)
end)
Test("owner release clears transient task mapping", function()
    local S = Boot(); local Q, owner = S.Scheduler, {}
    Q:AddTask("one", 50, function() end, true, owner)
    Q:SetTaskModule("one", "test", true)
    Equal(Q:RemoveOwner(owner), 1); Equal(Q:GetHealth().transientOrphans, 0)
    Equal(Q:GetHealth().transientMappings, 0)
end)

Test("continuous refresh requests cannot starve default deadline", function()
    local S, Tick = Boot(); local R, owner, called = S.RefreshCoordinator, {}, 0
    assert(S.Scheduler:Start())
    for _ = 1, 80 do
        assert(R:Request({ owner = owner, key = "quest", delayMs = 200, callback = function() called = called + 1 end }))
        Tick(50)
    end
    assert(called >= 3, "continuous stream postponed every refresh: " .. tostring(called))
end)
Test("explicit maximum wait caps trailing debounce", function()
    local S, Tick = Boot(); local R, owner, called = S.RefreshCoordinator, {}, 0
    assert(S.Scheduler:Start())
    for _ = 1, 7 do
        R:Request({ owner = owner, key = "test", delayMs = 200, maxWaitMs = 300, callback = function() called = called + 1 end })
        Tick(50)
    end
    assert(called >= 1, "requested maxWaitMs ignored")
end)
Test("short burst remains trailing-edge and carries latest callback and reasons", function()
    local S, Tick = Boot(); local R, owner, called = S.RefreshCoordinator, {}, 0
    assert(S.Scheduler:Start())
    R:Request({ owner = owner, key = "test", reason = "first", delayMs = 200, callback = function() error("old callback") end })
    Tick(50)
    R:Request({ owner = owner, key = "test", reason = "last", delayMs = 200, callback = function(reasons, latest)
        assert(reasons.first and reasons.last); Equal(latest, "last"); called = called + 1
    end })
    for _ = 1, 3 do Tick(50) end
    Equal(called, 0); Tick(50); Equal(called, 1)
    Equal(R:Describe().pending, 0); Equal(S.Scheduler:GetHealth().transientMappings, 0)
end)
Test("cancelled refresh callback is inert even when retained", function()
    local S = Boot(); local R, owner, called = S.RefreshCoordinator, {}, 0
    R:Request({ owner = owner, key = "test", callback = function() called = called + 1 end })
    local name; for key in pairs(S.Scheduler.tasks) do name = key end
    local callback = S.Scheduler.tasks[name].callback
    assert(R:Cancel(owner, "test")); callback()
    Equal(called, 0, "cancelled state retained execution authority")
end)
Test("callback can request next refresh without losing new state", function()
    local S = Boot(); local R, owner, called = S.RefreshCoordinator, {}, 0
    R:Request({ owner = owner, key = "test", callback = function()
        R:Request({ owner = owner, key = "test", callback = function() called = called + 1 end })
    end })
    local first; for key in pairs(S.Scheduler.tasks) do first = key end
    assert(S.Scheduler:RunTask(first)); Equal(R:Describe().pending, 1)
    local second; for key in pairs(S.Scheduler.tasks) do second = key end
    assert(second ~= first); assert(S.Scheduler:RunTask(second)); Equal(called, 1); Equal(R:Describe().pending, 0)
end)
Test("cancel owner preserves other owner's refresh", function()
    local S = Boot(); local R, a, b, called = S.RefreshCoordinator, {}, {}, 0
    R:Request({ owner = a, key = "test", callback = function() error("cancelled owner") end })
    R:Request({ owner = b, key = "test", callback = function() called = called + 1 end })
    Equal(R:CancelOwner(a), 1); Equal(R:Describe().pending, 1)
    local name; for key in pairs(S.Scheduler.tasks) do name = key end
    assert(S.Scheduler:RunTask(name)); Equal(called, 1)
end)
Test("missing scheduler retains synchronous fallback", function()
    local S = Boot(); local called = 0; S.Scheduler = nil
    assert(S.RefreshCoordinator:Request({ key = "test", callback = function() called = called + 1 end }))
    Equal(called, 1); Equal(S.RefreshCoordinator:Describe().pending, 0)
end)
-- 保留旧闭包是故障注入：旧 one-shot 不得删除后来同名任务，Native 延迟回调无生命周期信任权。
for _, method in ipairs({ "AddOneShot", "AddHighFrequencyOneShot" }) do
    Test(method .. " retained old callback cannot remove replacement", function()
        local S = Boot(); local Q, oldCalls, newCalls = S.Scheduler, 0, 0
        Q[method](Q, "one", 50, function() oldCalls = oldCalls + 1 end)
        local old = Q.tasks.one.callback
        Q[method](Q, "one", 50, function() newCalls = newCalls + 1 end)
        old(); Equal(oldCalls, 0); assert(Q:GetTaskState("one").registered, "old callback deleted replacement")
        assert(Q:RunTask("one")); Equal(newCalls, 1)
    end)
end
Test("refresh stream faster than delay floor still drains", function()
    local S, Tick = Boot(); local R, owner, called = S.RefreshCoordinator, {}, 0
    assert(S.Scheduler:Start())
    for _ = 1, 250 do
        R:Request({ owner = owner, key = "test", delayMs = 200, callback = function() called = called + 1 end })
        Tick(16)
    end
    assert(called >= 3, "delay floor repeatedly reset the expired deadline: " .. tostring(called))
end)
Test("cancelled same-frame owner cannot create zombie scheduler work", function()
    local S, Tick = Boot(); local E, Q, owner, ran = S.Events, S.Scheduler, {}, 0
    E:SubscribeInternal("close", {}, function() E:UnsubscribeInternalOwner(owner); Q:RemoveOwner(owner) end)
    E:SubscribeInternal("close", owner, function()
        Q:AddTask("zombie", 50, function() ran = ran + 1 end, true, owner)
    end)
    assert(Q:Start()); E:Publish("close"); Tick(50)
    Equal(ran, 0); assert(not Q:GetTaskState("zombie").registered)
end)
Test("refresh cancellation does not trust a non-cancellable timer transport", function()
    local S = Boot(); local retained, called, owner = nil, 0, {}
    -- 故障注入：运输层无法真正取消回调；Coordinator 必须独立撤销 owner+key 状态。
    S.Scheduler = { RemoveTask = function() end, AddOneShot = function(_, _, _, callback) retained = callback; return true end }
    S.RefreshCoordinator:Request({ owner = owner, key = "test", callback = function() called = called + 1 end })
    assert(S.RefreshCoordinator:Cancel(owner, "test")); retained()
    Equal(called, 0, "timer transport retained authority after coordinator cancel")
end)
-- 重载故障注入：即便上层未走完整 Stop，Generation 改变也必须中止在途工作。
for _, native in ipairs({ false, true }) do
    Test((native and "native" or "internal") .. " generation change fences remaining listeners", function()
        local S = Boot(); local E, called = S.Events, 0
        local subscribe = native and "Subscribe" or "SubscribeInternal"
        local publish = native and "Dispatch" or "Publish"
        E[subscribe](E, "reload", {}, function() S.Generation = S.Generation + 1 end)
        E[subscribe](E, "reload", {}, function() called = called + 1 end)
        E[publish](E, "reload"); Equal(called, 0)
    end)
end
Test("generation change inside a task aborts old frame", function()
    local S, Tick = Boot(); local Q, called = S.Scheduler, 0
    Q:AddOneShot("a", 50, function() S.Generation = S.Generation + 1 end, nil, "P0")
    Q:AddTask("b", 50, function() called = called + 1 end, true)
    assert(Q:Start()); Tick(50); Equal(called, 0)
end)
Test('global UI bridge shares one registration and revokes exact owners during dispatch',function()
    local S=Boot();local E=S.Events;local registrations,releases,callbacks=0,0,{}
    UIParent={SetEventHandler=function(_,name,fn)registrations=registrations+1;callbacks[name]=fn;return true end,
        ReleaseEventHandler=function(_,name,fn)assert(callbacks[name]==fn);releases=releases+1;callbacks[name]=nil;return true end}
    dofile('core/rs_utils.lua');dofile('core/rs_reuse.lua');dofile('core/rs_api.lua');dofile('core/rs_api_capabilities.lua')
    local a,b,called={}, {},0
    assert(E:SubscribeGlobalOptional('TOGGLE_RAID_FRAME2',a,function(_,...)assert(select('#',...)==4 and select(2,...)==false);E:UnsubscribeGlobalOwner(b);called=called+1 end))
    assert(E:SubscribeGlobalOptional('TOGGLE_RAID_FRAME2',b,function()called=called+100 end));assert(registrations==1)
    local native=callbacks.TOGGLE_RAID_FRAME2;native(nil,false,33,nil);assert(called==0,'inactive bus delivered global callback')
    assert(E:Start());native(nil,false,33,nil);assert(called==1,'cancelled global subscriber consumed in-flight callback')
    E:UnsubscribeGlobalOwner(a);assert(releases==1);native(nil,false,33,nil);assert(called==1)
    E:Stop();assert(releases==1)
end)
Test('global bridge refuses unreleaseable registration and parks a rejected release once',function()
    local S=Boot();local E=S.Events;local registrations,releases=0,0
    UIParent={SetEventHandler=function()registrations=registrations+1;return true end}
    dofile('core/rs_utils.lua');dofile('core/rs_reuse.lua');dofile('core/rs_api.lua');dofile('core/rs_api_capabilities.lua');local owner={}
    assert(E:SubscribeGlobalOptional('TOGGLE_COMMUNITY',owner,function()end)==false and registrations==0)
    UIParent.ReleaseEventHandler=function()releases=releases+1;return false end
    assert(E:SubscribeGlobalOptional('TOGGLE_COMMUNITY',owner,function()error('parked callback executed')end));assert(E:Start())
    local callback=E.globalBridges.TOGGLE_COMMUNITY.handler;E:UnsubscribeGlobalOwner(owner)
    callback();E:ReleaseUnusedGlobalBridges();assert(releases==1)
    assert(E:SubscribeGlobalOptional('TOGGLE_COMMUNITY',owner,function()end)==false and registrations==1)
    E:Stop();assert(releases==1)
end)
Test("single-argument internal publishes keep warm scratch bounded and nested nil exact", function()
    local S = Boot()
    local E, called, nested = S.Events, 0, 0
    local owner = {}
    assert(E:SubscribeInternal("pvp_motion",owner,function(actual, ...)
        assert(actual == owner and select("#",...) == 1)
        local value = ...
        if value == "outer" then
            Equal(E:Publish("pvp_motion",nil),1)
            nested=nested+1
        else assert(value==nil or value=="position") end
        called=called+1
    end))
    Equal(E:Publish("pvp_motion","outer"),1)
    for _ = 1, 20 do Equal(E:Publish("pvp_motion","position"),1) end
    collectgarbage("collect"); collectgarbage("stop")
    local before = collectgarbage("count")
    local ok, err = pcall(function()
        for _ = 1, 4000 do Equal(E:Publish("pvp_motion","position"),1) end
    end)
    local delta = collectgarbage("count") - before
    collectgarbage("restart")
    assert(ok,err)
    Equal(called,4022); Equal(nested,1)
    print(string.format("INTERNAL EVENT ALLOCATION calls=4000 transient_kib=%.3f",delta))
    assert(delta < 32, "warm single-argument publishes still allocate per callback: " .. delta .. " KiB")
end)
Test("single-argument cancellation and errors release borrowed callback arguments", function()
    local S = Boot()
    local E, owner, payload = S.Events, {}, {}
    local weak = setmetatable({payload,owner},{__mode="v"})
    local oldTail, newTail=0,0
    assert(E:SubscribeInternal("pvp_motion",owner,function(actual,arg)
        Equal(actual,owner); Equal(arg,payload)
        E:Stop()
        assert(E:SubscribeInternal("pvp_motion",{},function(_,fresh) Equal(fresh,"new");newTail=newTail+1 end))
        Equal(E:Publish("pvp_motion","new"),1)
        error("expected retired callback error")
    end))
    assert(E:SubscribeInternal("pvp_motion",{},function()oldTail=oldTail+1 end))
    Equal(E:Publish("pvp_motion",payload),0)
    Equal(oldTail,0); Equal(newTail,1)
    assert(S.LastInternalEventError.error:find("expected retired callback error",1,true))
    payload,owner=nil,nil
    collectgarbage("collect"); collectgarbage("collect")
    assert(weak[1]==nil and weak[2]==nil,"scratch retained old owner or payload")
end)
Test("frame budget alternates two records without changing prior-frame accounting", function()
    local S = Boot()
    dofile("core/rs_frame_budget.lua")
    local B, records = S.FrameBudget, {}
    local prevGranted,prevDt
    local function Frame(index)
        local dt=index%2==0 and 19 or 79
        local expected=index%2==0 and "Normal" or "Critical"
        Equal(B:BeginFrame(dt,"Normal",index%6),expected)
        records[B.current],records[B.previous]=true,true
        if index>1 then
            Equal(B.previous.serial,index-1); Equal(B.previous.granted,prevGranted)
            Equal(B.previous.frameDtMs,prevDt); Equal(B.previous.pendingAfter,(index-1)%8)
        end
        Equal(B:Describe().granted,0); Equal(B:Describe().pendingAfter,0)
        local granted,reason=B:Request("visual",1,1,0,0,"highfrequency")
        Equal(granted,true); Equal(reason,"critical")
        local second, why=B:Request("background",4,6,0,0,"background")
        Equal(second,index%2==0); Equal(why,index%2==0 and "budget" or "credits")
        B:EndFrame(index%8)
        local current=B:Describe()
        Equal(current.visualGranted,1); Equal(current.granted,second and 2 or 1)
        Equal(current.pendingAfter,index%8); Equal(current.serial,index)
        prevGranted,prevDt=current.granted,dt
    end
    for index=1,600 do Frame(index) end
    local count=0;for _ in pairs(records) do count=count+1 end
    Equal(count,2,"frame budget allocated new records")
end)
Test("continuous Lua heap samples are read-only and bounded by the minute history", function()
    local S = Boot()
    local at, reads, original = 0, 0, collectgarbage
    S.NowMs = function() return at end
    dofile("core/rs_performance.lua")
    local monitor = S.PerformanceMonitor
    local ok, err = pcall(function()
        _G.collectgarbage = function(mode)
            assert(mode == "count")
            reads = reads + 1
            return 2000 + reads
        end
        assert(monitor:StartContinuous())
        for minute = 1, 33 do
            for frame = 1, 10 do
                at = at + 6000
                monitor:BeginFrame(16,0)
                monitor:EndFrame(16,0)
            end
        end
        assert(monitor:StopCapture())
        local snapshot = monitor:GetMonitoringSnapshot()
        Equal(reads,34); Equal(snapshot.startLuaHeapKiB,2001); Equal(#snapshot.history,30)
        Equal(snapshot.windowsEvicted,3); Equal(snapshot.history[30].luaHeapKiB,2034)
        _G.collectgarbage = function() error("unavailable") end
        assert(monitor:StartContinuous())
        at = at + 60000
        monitor:BeginFrame(16,0); monitor:EndFrame(16,0)
        snapshot = monitor:GetMonitoringSnapshot()
        assert(snapshot.startLuaHeapKiB==nil and snapshot.history[1].luaHeapKiB==nil)
    end)
    _G.collectgarbage = original
    assert(ok,err)
end)
Test("warm native Buff events reuse scratch while delivering every listener and metric", function()
    local S = Boot()
    local E, seen = S.Events, 0
    dofile("core/rs_performance.lua")
    for index = 1, 3 do
        local id = { Id = "buff_fixture_" .. index }
        assert(E:Subscribe("BUFF_UPDATE", id, function(owner, ...)
            Equal(owner,id)
            local count=select("#",...)
            if count==4 then
                local unit,unused,applying,tail=...
                assert(unit==51 and unused==nil and applying==false and tail==nil)
            else Equal(count,0) end
            seen=seen+1
        end))
    end
    assert(E:Start())
    local native=assert(E.host.handlers.OnEvent)
    for _=1,20 do native(E.host,"BUFF_UPDATE",51,nil,false,nil);native(E.host,"BUFF_UPDATE") end
    collectgarbage("collect"); collectgarbage("stop")
    local before=collectgarbage("count")
    local ok,err=pcall(function()
        for _=1,2000 do native(E.host,"BUFF_UPDATE",51,nil,false,nil);native(E.host,"BUFF_UPDATE") end
    end)
    local delta=collectgarbage("count")-before
    collectgarbage("restart")
    assert(ok,err)
    Equal(seen,12120)
    Equal(S.PerformanceMonitor.outside.executed,12120)
    for index=1,3 do Equal(S.PerformanceMonitor.labels["event:BUFF_UPDATE:buff_fixture_"..index].calls,4040) end
    print(string.format("NATIVE EVENT ALLOCATION calls=4000 transient_kib=%.3f",delta))
    assert(delta<32,"warm short native events still allocate their argument or closure: "..delta.." KiB")
end)
Test("native nested short and long events preserve all slots and release a retired payload", function()
    local S=Boot()
    local E,payload=S.Events,{}
    local weak=setmetatable({payload},{__mode="v"})
    local first,second,tail={},{},{}
    local short,long,oldTail,newTail=0,0,0,0
    assert(E:Subscribe("long",tail,function(_, ...)
        Equal(select("#",...),6)
        local a,b,c,d,e,f=...
        assert(a==nil and b==false and c==41 and d==nil and e=="long" and f==nil)
        long=long+1
    end))
    assert(E:Subscribe("short",second,function(_, ...)
        Equal(select("#",...),4)
        local depth,b,flag,z=...
        assert(b==nil and flag==false and z==nil)
        if depth>0 then E:Dispatch("short",depth-1,nil,false,nil) end
        E:Dispatch("long",nil,false,41,nil,"long",nil)
        short=short+1
    end))
    E:Dispatch("short",11,nil,false,nil)
    Equal(short,12);Equal(long,12)
    assert(E:Subscribe("reset",first,function(_, ...)
        Equal(select("#",...),3)
        local arg,middle,last=...
        assert(arg==payload and middle==nil and last==false)
        E:Stop()
        assert(E:Subscribe("reset",{},function(_,fresh)
            Equal(fresh,"new");newTail=newTail+1
        end))
        E:Dispatch("reset","new")
        error("old native callback")
    end))
    assert(E:Subscribe("reset",tail,function()oldTail=oldTail+1 end))
    E:Dispatch("reset",payload,nil,false)
    Equal(oldTail,0);Equal(newTail,1)
    assert(S.LastEventError.error:find("old native callback",1,true))
    payload=nil
    collectgarbage("collect");collectgarbage("collect")
    assert(weak[1]==nil,"working frame retained a released native payload")
end)
Test("callback counting stays bounded through two hours of changing sources", function()
    local S=Boot()
    dofile("core/rs_performance.lua")
    local P=S.PerformanceMonitor
    local scans,maxSeen=0,0
    local original=pairs
    local function Size(t)
        local count=0
        for _ in original(t) do count=count+1 end
        return count
    end
    local function Burst(record,minute)
        for i=1,64 do
            local suffix=minute.."/"..i
            P:End(P:Begin("test/"..suffix,"module/"..suffix))
        end
        maxSeen=math.max(maxSeen,Size(record.seen),Size(record.moduleSeen))
        assert(#record.labels<=12 and #record.modules==12 and record.executed==64)
    end
    assert(P:StartContinuous())
    local ok,err=pcall(function()
        _G.pairs=function(t)
            if t==P.labels or t==P.capture.labels or t==P.capture.modules then scans=scans+1 end
            return original(t)
        end
        for minute=1,120 do
            Burst(P.outside,minute*2)
            S.AdvanceClock(60000);P:BeginFrame(16,0);Burst(P.current,minute*2+1);P:EndFrame(16,0)
        end
    end)
    _G.pairs=original
    assert(ok,err)
    local function Total(rows)
        local sum=0
        for _,r in pairs(rows) do sum=sum+r.calls end
        return sum
    end
    print(("MONITOR_SOAK callbacks=15360 table_scans=%d max_frame_sources=%d"):format(scans,maxSeen))
    assert(scans==0 and maxSeen==12)
    assert(Size(P.labels)==128 and Size(P.capture.modules)==128 and Size(P.capture.labels)==128)
    assert(Total(P.labels)==15360 and Total(P.capture.modules)==15360 and Total(P.capture.labels)==15360)
    assert(P.capture.labels.other.calls==15360-127 and #P.capture.history==30)
    assert(P:StopCapture());assert(P:StartCapture(5))
    P:End(P:Begin("test/2/1","fresh"));assert(P.capture.labels["test/2/1"].calls==1 and Size(P.capture.modules)==1)
end)
print("FOUNDATION LIFECYCLE RESULT " .. passed .. " passed / " .. failed .. " failed (" .. _VERSION .. ")")
if failed > 0 then error("foundation lifecycle failures: " .. failed) end
