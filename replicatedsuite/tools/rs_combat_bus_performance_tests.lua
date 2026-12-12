-- Replicated Suite · 战斗总线热路分配与重入回归
-- 真实 Demand / Events / CombatBus，仅以受控 Native 宿主代替游戏；不读写玩家存档。
-- 小突发只核对瞬时垃圾和借用事实契约，不运行长 CPU 基准，也不推断 RU 实机帧率。
local passed, failed = 0, 0
local sourcePath = arg and arg[1] or 'services/rs_combat_event_bus_v3.lua'
local function Test(name, fn)
    local ok, err = xpcall(fn, debug.traceback)
    collectgarbage('restart') -- 分配断言失败也必须恢复 GC，避免影响后续契约回归。
    if ok then passed = passed + 1; print('PASS combat-bus-performance ' .. name)
    else failed = failed + 1; print('FAIL combat-bus-performance ' .. name .. ': ' .. tostring(err)) end
end
local function Copy(value)
    if type(value) ~= 'table' then return value end
    local out = {}; for key, item in pairs(value) do out[key] = Copy(item) end; return out
end
local function Boot(callbacks, prepareIdentity)
    local h = { at = 1000, ready = true, owners = {} }
    local S = { Generation = 1, Services = {}, Utils = { DeepCopy = Copy }, SafeTraceback = debug.traceback,
        NowMs = function() return h.at end, PhysicalId = function(id) return id end }
    ReplicatedSuite = S
    S.NativeObjectFactory = { CreateWindow = function()
        local host = { handlers = {} }
        function host:SetHandler(key, callback) self.handlers[key] = callback; return true end
        function host:ReleaseHandler(key) self.handlers[key] = nil; return true end
        function host:RegisterEvent() return true end
        function host:UnregisterEvent() return true end
        function host:Show() return true end
        return host
    end }
    S.Services.UnitIdentityV3 = { IsPlayerName = function(_, name) return name == 'Self' end,
        IsPlayerIdentityReady = function() return h.ready end, RefreshPlayerIdentity = function() return nil end }
    if prepareIdentity then prepareIdentity(h, S) end
    dofile('core/rs_demand.lua'); dofile('core/rs_events.lua'); assert(S.Events:Start())
    dofile(sourcePath)
    h.S, h.bus = S, S.Services.CombatEventBusV3
    for index, callback in ipairs(callbacks or {}) do
        local owner = { Id = 'consumer_' .. index }; h.owners[index] = owner
        assert(h.bus:Subscribe(owner, callback, { scope = 'self' }))
    end
    return h
end
local function Fact(amount)
    return { schemaVersion = 1, sequence = 1, receivedAt = 1000, transport = 'private', category = 'damage',
        kind = 'spell_damage', amount = amount or 10, sourceName = 'Self', targetName = 'Victim',
        rawAbilityId = 11, rawEventType = 'SPELL_DAMAGE', sourceKind = 'PLAYER', targetKind = 'PLAYER' }
end
local function Measure(run)
    collectgarbage('collect'); collectgarbage('stop')
    local before = collectgarbage('count'); run()
    local delta = collectgarbage('count') - before; collectgarbage('restart')
    return delta
end

Test('warm dispatch does not allocate a protected closure for each consumer', function()
    local called = 0; local callback = function() called = called + 1 end
    local h = Boot({ callback, callback, callback }); local Q, fact = h.bus, Fact()
    for _ = 1, 20 do Q:_DispatchFact(fact) end
    local delta = Measure(function() for _ = 1, 2000 do Q:_DispatchFact(fact) end end)
    print(string.format('BUS_DISPATCH_ALLOC rows=2000 consumers=3 transient_kib=%.3f', delta))
    assert(delta < 32, 'per-consumer closure garbage still scales with rows: ' .. delta .. ' KiB')
    assert(called == 6060 and Q.delivered == 6060 and Q.received == 2020)
end)
Test('ready global ingress keeps an empty journal without per-row replacement', function()
    local h = Boot({ function() end }); local Q = h.bus
    local delta = Measure(function()
        for _ = 1, 2000 do Q:_OnGlobalCombat('UI', nil, 'SPELL_DAMAGE', 'Self', 'Victim', 11, 'Hit', 0, 10, true) end
    end)
    print(string.format('BUS_EMPTY_JOURNAL_ALLOC rows=2000 transient_kib=%.3f', delta))
    assert(delta < 16, 'empty journal garbage still scales with rows: ' .. delta .. ' KiB')
    assert(Q.globalSelfFiltered == 2000 and Q.journalHead == 1 and #Q.journal == 0 and Q.journalReplayed == 0)
end)
Test('all public fact fields are restored after a mutating callback error', function()
    local fields = { 'schemaVersion', 'sequence', 'receivedAt', 'transport', 'kind', 'category', 'environmental', 'amount',
        'sourceName', 'targetName', 'sourceId', 'targetId', 'sourceKind', 'targetKind', 'abilityName', 'boundRole', 'boundConfidence',
        'rawUnitId', 'rawEventType', 'rawAbilityId', 'rawDamageType', 'rawEffectType', 'rawIsActive',
        'rawMore1', 'rawMore2', 'rawMore3', 'rawMore4', 'rawMore5', 'subjectName', 'rawNotice2', 'rawNotice3', 'rawNotice4', 'rawNotice5',
        'auraType', 'auraId', 'auraName', 'auraEvidence' }
    local fact, seen = Fact(), 0; local expected = Copy(fact)
    local h = Boot({ function(_, row) for _, field in ipairs(fields) do row[field] = 'bad' end; error('expected callback failure') end,
        function(_, row) for _, field in ipairs(fields) do assert(row[field] == expected[field], 'corrupted ' .. field) end; seen = seen + 1 end })
    h.bus:_DispatchFact(fact); h.bus:_DispatchFact(fact)
    assert(seen == 2 and h.bus.callbackErrors == 2 and h.bus.factMutationErrors == 2 and h.bus.dispatchDepth == 0)
end)
Test('nested dispatch beyond the retained depth keeps every outer callback and fact', function()
    local Q, depth, seen = nil, 0, 0
    local h = Boot({ function(_, fact)
        local amount = fact.amount
        if depth < 12 then depth = depth + 1; Q:_DispatchFact(Fact(amount + 1)); depth = depth - 1 end
        assert(fact.amount == amount, 'nested callback overwrote the outer borrowed fact')
        fact.amount = -1
    end, function(_, fact) assert(fact.amount == 10 + depth); seen = seen + 1 end })
    Q = h.bus; local fact = Fact(); Q:_DispatchFact(fact)
    assert(seen == 13 and fact.amount == 10 and Q.factMutationErrors == 13 and Q.callbackErrors == 0 and Q.dispatchDepth == 0)
end)
Test('replacement callback is selected independently by a nested dispatch', function()
    local h = Boot(); local Q, owner, trace, depth = h.bus, {}, {}, 0
    assert(Q:Subscribe(owner, function(_, fact)
        trace[#trace + 1] = 'outer:' .. fact.amount
        assert(Q:Subscribe(owner, function(_, nested) trace[#trace + 1] = 'new:' .. nested.amount end))
        depth = depth + 1; Q:_DispatchFact(Fact(20)); depth = depth - 1
        assert(depth == 0 and fact.amount == 10)
    end))
    Q:_DispatchFact(Fact()); Q:_DispatchFact(Fact(30))
    assert(table.concat(trace, ',') == 'outer:10,new:20,new:30' and Q.callbackErrors == 0)
end)
Test('quiesce and restart inside a callback cancel old tails while nested work uses new owners', function()
    local h = Boot(); local Q, first, tail, fresh, oldCalls, newCalls = h.bus, {}, {}, {}, 0, 0
    assert(Q:Subscribe(first, function(_, fact)
        assert(Q.demand:ForceQuiesce('in_callback'))
        assert(Q:Subscribe(fresh, function(_, row) assert(row.amount == 20 or row.amount == 30); newCalls = newCalls + 1 end))
        Q:_DispatchFact(Fact(20)); fact.rawMore1 = 'bad'
    end))
    assert(Q:Subscribe(tail, function() oldCalls = oldCalls + 1 end))
    local fact = Fact(); Q:_DispatchFact(fact); Q:_DispatchFact(Fact(30))
    assert(oldCalls == 0 and newCalls == 2 and fact.rawMore1 == nil and Q.callbackErrors == 0 and Q.dispatchDepth == 0)
end)
Test('unsubscribe during a callback prevents the cancelled tail immediately', function()
    local h = Boot(); local Q, first, tail, cancelled, seen = h.bus, {}, {}, 0, 0
    assert(Q:Subscribe(first, function() assert(Q:Unsubscribe(tail)); seen = seen + 1 end))
    assert(Q:Subscribe(tail, function() cancelled = cancelled + 1 end))
    Q:_DispatchFact(Fact()); Q:_DispatchFact(Fact())
    assert(cancelled == 0 and seen == 2 and Q.subscriberCount == 1 and Q.callbackErrors == 0)
end)
Test('private and global facts still respect each subscriber scope', function()
    local called = 0; local h = Boot({ function() called = called + 1 end }); local Q, fact = h.bus, Fact()
    Q:_DispatchFact(fact); fact.transport = 'global:UI'; Q:_DispatchFact(fact)
    assert(called == 1 and Q.delivered == 1 and Q.scopeFiltered == 1 and Q.dispatchDepth == 0)
end)
Test('completed success and error dispatches retain no borrowed payload or revoked owner', function()
    local h = Boot(); local Q = h.bus; local weak = setmetatable({}, { __mode = 'v' })
    local owner, fact = {}, Fact(); fact.rawMore1 = {}; weak[1], weak[2], weak[3] = fact, fact.rawMore1, owner
    assert(Q:Subscribe(owner, function() error('expected failure') end)); Q:_DispatchFact(fact)
    assert(Q:Unsubscribe(owner)); fact, owner = nil, nil
    collectgarbage('collect'); collectgarbage('collect')
    assert(weak[1] == nil and weak[2] == nil and weak[3] == nil, 'reusable invocation retained a completed object')
    local clean = 0; assert(Q:Subscribe({}, function(_, row) assert(row.rawMore1 == nil); clean = clean + 1 end))
    fact = Fact(); weak[4] = fact; Q:_DispatchFact(fact); fact = nil
    collectgarbage('collect'); collectgarbage('collect')
    assert(clean == 1 and Q.dispatchDepth == 0 and weak[4] == nil, 'successful invocation retained a completed fact')
end)
Test('cold journal still replays queued rows and clears exhausted storage once', function()
    local h = Boot({ function() end }); local Q = h.bus; h.ready = false
    Q:_OnGlobalCombat('UI', nil, 'SPELL_DAMAGE', 'Self', 'First', 11, 'Hit', 0, 10, true)
    Q:_OnGlobalCombat('UIParent', nil, 'SPELL_DAMAGE', 'Self', 'Second', 11, 'Hit', 0, 20, true)
    assert(Q.journalQueued == 2 and #Q.journal == 2 and Q.globalSelfFiltered == 0)
    h.ready = true; local ok, replayed = Q:_FlushPreIdentityJournal(h.at)
    assert(ok and replayed == 2 and Q.journalReplayed == 2 and Q.globalSelfFiltered == 2 and #Q.journal == 0)
    local empty = Q.journal; ok, replayed = Q:_FlushPreIdentityJournal(h.at)
    assert(ok and replayed == 0 and Q.journal == empty, 'already empty journal was replaced again')
end)
Test('cold journal expiry preserves dropped counters without replay', function()
    local h = Boot({ function() end }); local Q = h.bus; h.ready = false
    Q:_OnGlobalCombat('UI', nil, 'SPELL_DAMAGE', 'Self', 'Victim', 11, 'Hit', 0, 10, true)
    h.at = 3000; h.ready = true; local ok, replayed = Q:_FlushPreIdentityJournal(h.at)
    assert(ok and replayed == 0 and Q.journalDropped == 1 and Q.journalDroppedCurrent == 1 and #Q.journal == 0 and Q.journalHead == 1)
end)
local function RetainedTables(root)
    local seen,open,total={}, {root},0
    while #open>0 do
        local value=open[#open];open[#open]=nil
        if type(value)=='table' and not seen[value] then
            seen[value]=true;total=total+1
            for _,child in pairs(value) do
                if type(child)=='table' and not seen[child] then open[#open+1]=child end
            end
        end
    end
    return total
end
Test('pairing storage stays bounded under continuous identical traffic and a pinned global head', function()
    local Q=Boot().bus
    for at=1,6000 do assert(not Q:_IsCrossHostDuplicate('UI','same',at)) end
    assert(Q.pairPendingCount==51, 'the inclusive 50ms window changed')
    local retained=RetainedTables(Q.pairDedup)
    print('BUS_PAIR_RETAINED rows=6000 pending=51 tables='..retained)
    assert(retained<=55,'host queue retained expired tokens')

    Q=Boot().bus
    assert(not Q:_IsCrossHostDuplicate('UI','unpaired',10))
    for _=1,1000 do
        assert(not Q:_IsCrossHostDuplicate('UI','mirrored',10))
        assert(Q:_IsCrossHostDuplicate('UIParent','mirrored',10))
    end
    assert(Q.pairPendingCount==1)
    assert(RetainedTables(Q.pairOldest or Q.pairOrder)<=3,'matched tokens stayed in global order behind its live head')
end)
Test('capacity replacement still reaches downstream exactly once for its new pair', function()
    local h=Boot()
    local Q,count,damage=h.bus,0,0
    Q._StartGlobalBridge=function(self)self.globalActive=true;return true end
    assert(Q:Subscribe({},function(_,fact)
        if fact.rawAbilityId==1 then count=count+1;damage=damage+fact.amount end
    end,{scope='all'}))
    local function Fire(host,ability)
        return Q:_ProcessGlobalCombat(host,h.at,'other-id','SPELL_DAMAGE','Other','Victim',ability,'Hit',2,123,true)
    end
    assert(Fire('UI',1))
    for id=2,Q.pairMax do assert(Fire('UI',id)) end
    assert(Q.pairPendingCount==Q.pairMax)
    assert(Fire('UI',1),'same-host hit was lost')
    local accepted,reason=Fire('UIParent',1)
    assert(accepted==false and reason=='cross_host_duplicate','replacement token was orphaned at capacity')
    assert(count==2 and damage==246 and Q.globalCrossHostDuplicates==1 and Q.globalCrossHostEvicted==1)
end)
Test('opposite FIFO keeps both same-host hits, exact TTL, and clock rollback semantics', function()
    local Q=Boot().bus
    assert(not Q:_IsCrossHostDuplicate('UI','same',100))
    assert(not Q:_IsCrossHostDuplicate('UI','same',101))
    assert(Q:_IsCrossHostDuplicate('UIParent','same',150))
    assert(Q:_IsCrossHostDuplicate('UIParent','same',151))
    assert(Q.pairPendingCount==0 and Q.globalCrossHostDuplicates==2 and Q.globalCrossHostEvicted==0)
    assert(not Q:_IsCrossHostDuplicate('UI','same',200))
    assert(not Q:_IsCrossHostDuplicate('UIParent','same',251))
    assert(not Q:_IsCrossHostDuplicate('UI','same',250),'a pending token from the future consumed a hit')
    assert(Q.globalCrossHostEvicted==2 and Q.pairPendingCount==1)
    assert(Q:_IsCrossHostDuplicate('UIParent','same',250))
    assert(Q.pairPendingCount==0 and next(Q.pairDedup)==nil)
end)
Test('global release and forced quiesce clear both pairing indices before reuse', function()
    local Q=Boot().bus
    assert(not Q:_IsCrossHostDuplicate('UI','same',10))
    assert(Q:_ReleaseGlobalBridge())
    assert(not Q:_IsCrossHostDuplicate('UIParent','same',11))
    assert(Q:_MarkInert())
    assert(Q.pairPendingCount==0 and Q.pairOldest==nil and Q.pairNewest==nil and next(Q.pairDedup)==nil)
    assert(not Q:_IsCrossHostDuplicate('UI','same',12))
end)
Test('quiescing during the cold journal cannot leave an unmatched hit in the next lease', function()
    local h=Boot()
    local Q,oldCalls,newCalls=h.bus,0,0
    Q._StartGlobalBridge=function(self)self.globalActive=true;return true end
    local function Fire(host,ability)
        return Q:_OnGlobalCombat(host,'other-id','SPELL_DAMAGE','Other','Victim',ability,'Hit',2,123,true)
    end
    assert(Q:Subscribe({},function(_,fact)
        assert(fact.rawAbilityId==1)
        oldCalls=oldCalls+1
        assert(Q.demand:ForceQuiesce('cold_replay_release'))
    end,{scope='all'}))
    h.ready=false
    assert(Fire('UI',1) and Q.journalQueued==1)
    h.ready=true
    local accepted,reason=Fire('UI',2)
    assert(oldCalls==1 and Q.running==false)
    assert(accepted==false and reason=='global_bridge_changed' and Q.pairPendingCount==0,
        'retired global callback left a token after clearing the old lease')
    assert(Q:Subscribe({},function(_,fact)
        assert(fact.rawAbilityId==2);newCalls=newCalls+1
    end,{scope='all'}))
    assert(Fire('UIParent',2) and newCalls==1,'new lease dropped the first accepted hit')
end)
local function CategoryIngressHost()
    local h=Boot()
    local Q,S=h.bus,h.S
    Q._StartGlobalBridge=function(self) self.globalActive=true; return true end
    h.identityReads,h.kindReads=0,0
    local identity=S.Services.UnitIdentityV3
    identity.ResolveCombatEndpoint=function(_,id)
        h.identityReads=h.identityReads+1
        return {id=id,role='source',confidence='verified_id_name'}
    end
    identity.GetById=function()
        h.kindReads=h.kindReads+1
        return {kind='PLAYER',kindReliable=true}
    end
    dofile('services/rs_combat_analytics_v3.lua')
    local A=S.Services.CombatAnalyticsV3
    assert(A:ApplyCollectionScope('all'))
    function h:Fire(host,event,id,amount)
        return Q:_OnGlobalCombat(host,id or 'other-id',event,'Other','Victim',91,'Spell',0,amount or 7,true)
    end
    h.analytics=A
    return h
end
Test('unconsumed combat categories skip endpoint reads after exact mirror pairing', function()
    local h=CategoryIngressHost()
    local A,Q,trace=h.analytics,h.bus,{}
    assert(A:RegisterMetric({id='damage_only',factCategories={'damage'},OnFact=function(_,fact)
        trace[#trace+1]={sequence=fact.sequence,at=fact.receivedAt,amount=fact.amount}
    end}))
    assert(A:AcquireConsumer('test',{metrics={'damage_only'}}))
    local privateCalls=0
    assert(Q:Subscribe({},function() privateCalls=privateCalls+1 end,{scope='self'}))
    for index=1,2000 do
        local event=index%2==0 and 'SPELL_MISSED' or 'BUFF_APPLIED'
        local id=tostring(index)
        assert(h:Fire('UI',event,id))
        local accepted,reason=h:Fire('UIParent',event,id)
        assert(accepted==false and reason=='cross_host_duplicate')
    end
    assert(h.identityReads==0 and h.kindReads==0,'empty categories still read endpoint name and kind')
    assert(Q.sequence==2000 and Q.received==2000 and Q.scopeFiltered==2000 and Q.globalCrossHostDuplicates==2000)
    assert(Q:GetHealth().factCategoryFiltered==2000 and privateCalls==0 and Q.delivered==0 and #trace==0)
    h.at=h.at+1
    assert(h:Fire('UI','SPELL_DAMAGE'))
    assert(h:Fire('UI','SPELL_DAMAGE'))
    assert(h:Fire('UIParent','SPELL_DAMAGE')==false)
    assert(h:Fire('UIParent','SPELL_DAMAGE')==false)
    assert(#trace==2 and trace[1].sequence==2001 and trace[2].sequence==2002 and trace[2].at==h.at)
    assert(trace[1].amount+trace[2].amount==14 and h.identityReads==2 and h.kindReads==2)
    assert(Q.scopeFiltered==2002 and Q.globalCrossHostDuplicates==2002)
end)
Test('live category demand and unrestricted subscribers preserve event coverage', function()
    local h=CategoryIngressHost()
    local A,Q=h.analytics,h.bus
    local auraCalls,globalCalls,privateCalls=0,0,0
    assert(A:RegisterMetric({id='damage_only',factCategories={'damage'},OnFact=function() end}))
    assert(A:RegisterMetric({id='aura',factCategories={'aura'},OnFact=function() auraCalls=auraCalls+1 end}))
    assert(A:AcquireConsumer('test',{metrics={'damage_only'}}))
    local wildcard={}
    assert(Q:Subscribe(wildcard,function(_,fact)
        if fact.transport=='private' then privateCalls=privateCalls+1 else globalCalls=globalCalls+1 end
    end,{scope='self'}))
    assert(h:Fire('UI','BUFF_APPLIED','drop'))
    assert(Q:_OnCombatRaw('private','private-id','BUFF_APPLIED','Self','Victim',91,'Buff')>0)
    assert(privateCalls==1 and globalCalls==0 and h.identityReads==1)
    assert(A:UpdateConsumer('test',{metrics={'damage_only','aura'}}))
    assert(h:Fire('UIParent','BUFF_APPLIED','drop')==false,'demand update failed to keep outstanding mirror')
    assert(h:Fire('UI','BUFF_APPLIED','now_admitted') and auraCalls==1 and h.identityReads==2)
    assert(A:UpdateConsumer('test',{metrics={'damage_only'}}))
    assert(h:Fire('UI','BUFF_APPLIED','no_longer_admitted') and auraCalls==1 and h.identityReads==2)
    assert(Q:Subscribe(wildcard,function() globalCalls=globalCalls+1 end,{scope='all'}))
    assert(h:Fire('UI','BUFF_APPLIED','wildcard') and globalCalls==1 and h.identityReads==3)
    assert(Q:Unsubscribe(wildcard))
    assert(h:Fire('UI','SPELL_MISSED','stopped_wildcard') and h.identityReads==3)
    assert(h:Fire('UI','UNRECOGNIZED_TEST_TYPE','unknown_evidence') and Q.unknownKinds==1 and h.identityReads==4)
    assert(h:Fire('UI','UNIT_DEAD','death_diagnostic') and h.identityReads==5)
    local deaths=A:GetDeathIngressDiagnostics()
    assert(deaths.counters.no_active_metrics==1,'death diagnostics lost without active death metric')
    assert(A:ApplyCollectionScope('self'))
    assert(Q:_OnCombatRaw('private','self_filter','BUFF_APPLIED','Self','Victim',91,'Buff')==0 and h.identityReads==5)
end)
local function NativeIdentityHost()
    local h = Boot(nil, function(host, S)
        X2Unit = X2Unit or {}
        host.names, host.kinds, host.nativeNames, host.nativeKinds = {}, {}, 0, 0
        S.Api = { IsCapabilityAllowed = function() return true end }
        function S.Api:Call(_, method, id)
            if method == 'GetUnitNameById' then
                host.nativeNames = host.nativeNames + 1
                return true, host.names[id]
            end
            assert(method == 'GetUnitInfoById', method)
            host.nativeKinds = host.nativeKinds + 1
            return true, host.kinds[id]
        end
        dofile('services/rs_unit_identity_v3.lua')
        host.identity = S.Services.UnitIdentityV3
        host.identity.player = { id = 'self-id', name = 'Self', normalizedName = 'self', reliable = true }
    end)
    h.bus._StartGlobalBridge = function(self) self.globalActive = true; return true end
    return h
end
Test('unit identity FIFO stays within 1024 slots across a long sequence of different units', function()
    local h = NativeIdentityHost()
    local identity = h.identity
    local order, peak = identity.cacheOrder, 0
    for i = 1, 12000 do
        local id = 'unit-' .. i
        h.names[id] = id
        assert(identity:_ReadNameById(id,h.at)==id)
        peak=math.max(peak,#identity.cacheOrder)
    end
    assert(peak==1024 and identity.cacheOrder==order,'identity FIFO peak slots: '..peak)
    assert(identity.cacheCount==1024 and not identity.cache['unit-10976'] and identity.cache['unit-10977'])
    local reads=h.nativeNames
    assert(identity:_ReadNameById('unit-10977',h.at)=='unit-10977' and h.nativeNames==reads)
    assert(identity:_ReadNameById('unit-1',h.at)=='unit-1' and h.nativeNames==reads+1)
    assert(not identity.cache['unit-10977'],'cache hits changed FIFO order')
    identity:ClearCache()
    assert(identity.cacheCount==0 and next(identity.cacheOrder)==nil)
end)
Test('warm mirrored ingress binds the verified kind with one name and kind read per accepted fact', function()
    local h = NativeIdentityHost(); local Q, I = h.bus, h.identity
    h.names['victim-id'], h.kinds['victim-id'] = 'Victim@World', { unitType = 'PLAYER' }
    local delivered, damage = 0, 0
    assert(Q:Subscribe({}, function(_, fact)
        delivered, damage = delivered + 1, damage + fact.amount
        assert(fact.sequence == delivered and fact.receivedAt == h.at and fact.transport == 'global:UI')
        assert(fact.targetId == 'victim-id' and fact.targetKind == 'PLAYER' and fact.boundRole == 'target')
        assert(fact.sourceId == nil and fact.sourceKind == nil and fact.boundConfidence == 'verified_id_name')
    end, { scope = 'all' }))
    local function Fire(host)
        return Q:_OnGlobalCombat(host, 'victim-id', 'SPELL_DAMAGE', 'Other', 'Victim', 11, 'Hit', 2, 123, true)
    end
    assert(Fire('UI') and Fire('UIParent') == false)
    local readName, readKind, describe = I._ReadNameById, I._ReadKindById, Q.DescribeEventType
    local isPlayerName = I.IsPlayerName
    local playerChecks, playerTrims, checkingPlayer = 0, 0, false
    function h.S.Utils.Trim(value)
        if checkingPlayer then playerTrims = playerTrims + 1 end
        return tostring(value or ''):match('^%s*(.-)%s*$') or ''
    end
    function I:IsPlayerName(value)
        playerChecks = playerChecks + 1
        checkingPlayer = true
        local matches = isPlayerName(self, value)
        checkingPlayer = false
        return matches
    end
    local names, kinds, descriptors = 0, 0, 0
    function I:_ReadNameById(...) names = names + 1; return readName(self, ...) end
    function I:_ReadKindById(...) kinds = kinds + 1; return readKind(self, ...) end
    function Q:DescribeEventType(...) descriptors = descriptors + 1; return describe(self, ...) end
    for _ = 1, 1000 do assert(Fire('UI') and Fire('UIParent') == false) end
    print(string.format('BUS_IDENTITY accepted=1000 mirrored=1000 name=%d kind=%d descriptors=%d', names, kinds, descriptors))
    assert(names == 1000 and kinds == 1000 and descriptors == 1000)
    assert(delivered == 1001 and damage == 123123 and Q.globalCrossHostDuplicates == 1001 and Q.callbackErrors == 0)
    assert(h.nativeNames == 1 and h.nativeKinds == 1 and I.endpointBinds == 1001 and I.cacheMisses == 2)
    print(string.format('BUS_PLAYER_NAME checks=%d trims=%d', playerChecks, playerTrims))
    assert(playerChecks == 4000 and playerTrims == playerChecks)
end)
Test('self names retain exact, short-name and legacy player alias behavior', function()
    local h = NativeIdentityHost(); local I = h.identity
    I.player.nameWithWorld, I.player.normalizedWorldName = 'Self@A', 'self@a'
    assert(I:IsPlayerName(' SELF ') and I:IsPlayerName(' self@a ') and I:IsPlayerName('Self@B'))
    assert(not I:IsPlayerEndpoint('Self@B') and not I:IsPlayerEndpoint('Self@A', 'other-id'))
    assert(not I:IsPlayerName('Self@') and not I:IsPlayerName('@Self') and not I:IsPlayerName(nil))
    I.player = { nameWithWorld = 'Self@A' }
    assert(I:IsPlayerName('Self') and I:IsPlayerName('self@a') and not I:IsPlayerName('Self@B'))
    I.player = { name = 'Self@A', nameWithWorld = 'Self@B', normalizedName = 'legacy' }
    assert(I:IsPlayerName('Self@A') and I:IsPlayerName('Self@B') and I:IsPlayerName('Legacy'))
    assert(not I:IsPlayerName('Self@C') and not I:IsPlayerName(false))
end)
Test('repeated attacks reuse only the verified names and direction of the latest binding',function()
    local h=NativeIdentityHost();local identity=h.identity
    h.names.unit='Enemy@A';h.kinds.unit={unitType='PLAYER'}
    local function Bind(source,target)return identity:ResolveCombatEndpoint('unit',source,target,true) end
    assert(Bind('Self','Enemy').role=='target')
    local match,parses=string.match,0
    string.match=function(value,pattern,...)
        if pattern=='^(.-)@(.+)$' then parses=parses+1 end
        return match(value,pattern,...)
    end
    local ok,err=pcall(function()
        for i=1,200 do local b=Bind('Self','Enemy');assert(b.role=='target' and b.kind=='PLAYER') end
    end)
    string.match=match;assert(ok,err)
    assert(parses==0 and h.nativeNames==1 and h.nativeKinds==1)
    assert(Bind('Enemy','Self').role=='source')
    assert(Bind('Self','Enemy@B')==nil)
    assert(Bind('Enemy','Enemy@A')==nil and Bind('Enemy','Enemy@A')==nil and identity.endpointAmbiguous==2)
    h.names.unit='Enemy@B';h.kinds.unit={unitType='NPC'};h.at=h.at+61000
    local refreshed=Bind('Self','Enemy@B')
    assert(refreshed.role=='target' and refreshed.kind=='NPC' and h.nativeNames==2 and h.nativeKinds==2)
end)

Test('scalar damage observer keeps subscriber ordering, errors and replacement callbacks isolated',function()
    local h=Boot({});local bus=h.bus;local first,second={},{}
    local seen=0
    assert(bus:Subscribe(first,function(_,f) f.amount=999 end,{scope='self'}))
    assert(bus:Subscribe(second,function()error('unexpected full callback')end,{scope='self'}))
    assert(bus:SetFactInterest(second,{damage=true},{observe=function(owner,source,sourceId,target,targetId,kind,amount,at)
        assert(owner==second and source=='Self' and target=='Victim' and kind=='PLAYER' and amount==10 and at==1000)
        seen=seen+1;if seen==1 then error('sample failure') end
    end}))
    local f=Fact()
    assert(bus:_DispatchFact(f)==1 and f.amount==10 and bus.callbackErrors==1)
    assert(bus:_DispatchFact(f)==2 and seen==2 and bus.factMutationErrors==2)
    local replacement=0
    assert(bus:Subscribe(second,function(_,fact) assert(fact.amount==10);replacement=replacement+1 end,{scope='self'}))
    assert(bus:_DispatchFact(f)==2 and replacement==1 and seen==2)
end)

Test('self damage observers skip attacker detail but retain victim kinds and full consumer coverage',function()
    local h=NativeIdentityHost();local bus=h.bus
    local observer,review,full={},{},{}
    assert(bus:Subscribe(observer,function()end,{scope='self'}))
    local samples,lastKind=0,nil
    assert(bus:SetFactInterest(observer,{damage=true},{observe=function(_,_,_,_,_,targetKind)
        samples=samples+1;lastKind=targetKind
    end}))
    assert(bus:Subscribe(review,function()end,{scope='self'}))
    assert(bus:SetFactInterest(review,{damage=true},{targetKindOnly=true}))
    for i=1,100 do
        local id='unit'..i;local name='Attacker'..i
        h.names[id],h.kinds[id]=name,{unitType='PLAYER'}
        bus:_OnCombatRaw('private',id,'SPELL_DAMAGE',name,'Self',11,'Hit',2,30,true)
    end
    assert(samples==100 and lastKind==nil and h.nativeNames==100 and h.nativeKinds==0)
    bus:_OnCombatRaw('private','unit1','SPELL_DAMAGE','Self','Attacker1',11,'Hit',2,30,true)
    assert(samples==101 and lastKind=='PLAYER' and h.nativeKinds==1)
    assert(bus:Subscribe(full,function(_,f)assert(f.sourceKind=='PLAYER')end,{scope='self'}))
    bus:_OnCombatRaw('private','unit2','SPELL_DAMAGE','Attacker2','Self',11,'Hit',2,30,true)
    assert(h.nativeKinds==2 and bus.callbackErrors==0)
    assert(bus:Unsubscribe(full))
    local death=bus:_NormalizeCombatFact('private','unit3','UNIT_DEAD','Attacker3','Self',11,'Hit',0,0,true)
    assert(death.sourceKind=='PLAYER' and h.nativeKinds==3)
end)

Test('verified endpoint kind honors positive and negative TTLs and never reads for ambiguous names', function()
    local h = NativeIdentityHost(); local Q, I = h.bus, h.identity
    h.names['duel-id'] = 'Duelist@A'
    local function Normalize(source, target, id)
        return Q:_NormalizeCombatFact('private', id or 'duel-id', 'SPELL_DAMAGE', source, target, 11, 'Hit', 2, 123, true)
    end
    assert(Normalize('Duelist@B', 'Other').sourceId == nil)
    assert(Normalize('Duelist', 'Duelist@A').sourceId == nil and I.endpointAmbiguous == 1)
    local binding = I:ResolveCombatEndpoint('duel-id', 'Duelist@A', 'Other')
    assert(binding.id == 'duel-id' and binding.role == 'source' and binding.officialName == 'Duelist@A')
    assert(binding.kind == nil and binding.kindChecked == nil and h.nativeNames == 1 and h.nativeKinds == 0)
    local unknown = Normalize('Duelist', 'Other')
    assert(unknown.sourceId == 'duel-id' and unknown.sourceKind == nil and h.nativeKinds == 1)
    h.kinds['duel-id'] = { unitType = 'NPC' }
    h.at = 2500
    assert(Normalize('Other', 'Duelist@A').targetKind == nil and h.nativeKinds == 1)
    h.at = 2501
    assert(Normalize('Other', 'Duelist@A').targetKind == 'NPC' and h.nativeNames == 1 and h.nativeKinds == 2)
    h.names['duel-id'] = 'Different'
    h.at = 61000
    assert(Normalize('Other', 'Duelist@A').targetKind == 'NPC' and h.nativeNames == 1 and h.nativeKinds == 2)
    h.at = 61001
    assert(Normalize('Other', 'Duelist@A').targetId == nil and h.nativeNames == 2 and h.nativeKinds == 2)
    assert(Normalize('Other', 'Missing', 'missing-id').targetId == nil and h.nativeNames == 3)
    h.names['missing-id'], h.kinds['missing-id'] = 'Missing', { unitType = 'PLAYER' }
    h.at = 62501
    assert(Normalize('Other', 'Missing', 'missing-id').targetId == nil and h.nativeNames == 3 and h.nativeKinds == 2)
    h.at = 62502
    assert(Normalize('Other', 'Missing', 'missing-id').targetKind == 'PLAYER' and h.nativeNames == 4 and h.nativeKinds == 3)
end)
Test('kind TTL starts after a native name read that advances the clock', function()
    local h = NativeIdentityHost()
    h.names['victim-id'] = 'Victim'
    local call = h.S.Api.Call
    function h.S.Api:Call(object, method, id)
        if method == 'GetUnitNameById' then h.at = h.at + 10 end
        return call(self, object, method, id)
    end
    local function Normalize()
        return h.bus:_NormalizeCombatFact('private', 'victim-id', 'SPELL_DAMAGE', 'Other', 'Victim', 11, 'Hit', 2, 123, true)
    end
    assert(Normalize().targetKind == nil and h.nativeNames == 1 and h.nativeKinds == 1 and h.at == 1010)
    h.kinds['victim-id'] = { unitType = 'PLAYER' }
    h.at = 2510
    assert(Normalize().targetKind == nil and h.nativeKinds == 1)
    h.at = 2511
    assert(Normalize().targetKind == 'PLAYER' and h.nativeNames == 1 and h.nativeKinds == 2)
end)
Test('legacy and partial identity providers keep binding and reliable kind fallback', function()
    local h = Boot(); local Q, I = h.bus, h.S.Services.UnitIdentityV3
    I.ResolveCombatEndpoint = function(_, id) return { id = id, role = 'source', confidence = 'legacy' } end
    local function Normalize()
        return Q:_NormalizeCombatFact('private', 'old-id', 'SPELL_DAMAGE', 'Self', 'Other', 11, 'Hit', 2, 123, true)
    end
    local partial = Normalize()
    assert(partial.sourceId == 'old-id' and partial.sourceKind == nil and partial.boundConfidence == 'legacy')
    local attempts, reliable = 0, false
    function I:GetById(id, options)
        assert(id == 'old-id' and options.includeKind == true)
        attempts = attempts + 1
        return { kind = 'PLAYER', kindReliable = reliable }
    end
    assert(Normalize().sourceKind == nil and attempts == 1)
    reliable = true
    assert(Normalize().sourceKind == 'PLAYER' and attempts == 2)
end)
print('COMBAT BUS PERFORMANCE RESULT ' .. passed .. ' passed / ' .. failed .. ' failed (' .. _VERSION .. ')')
if failed > 0 then error('combat bus performance failures: ' .. failed) end
