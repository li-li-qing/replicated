-- Replicated Suite · 光环只读观察
-- 作者：Replicated
-- QQ群：1104129461
-- 按请求读取 Buff/Debuff/Hidden Buff，短期缓存合并重复读取；效果用途由 Healer/Plates/Boss 等自行解释。
if ReplicatedSuite == nil or ReplicatedSuite.BootError ~= nil then return end
local S = ReplicatedSuite
S.Services = S.Services or {}

local A = {
    Id = "v3.aura_observation",
    version = 2,
    cache = {},
    cacheCount = 0,
    cacheMax = 96,
    defaultTtlMs = 120,
    revision = 0,
    nativeReads = 0,
    tooltipFallbacks = 0,
    scanFailures = 0,
}
A.presentationBoundary = "service_only"
S.Services.AuraObservationV3 = A

local LANES = {
    buff = { count = "UnitBuffCount", data = "UnitBuff", tip = "UnitBuffTooltip", sourceMask = 1 },
    debuff = { count = "UnitDeBuffCount", data = "UnitDeBuff", tip = "UnitDeBuffTooltip", sourceMask = 2 },
    hidden = { count = "UnitHiddenBuffCount", data = "UnitHiddenBuff", tip = "UnitHiddenBuffTooltip", sourceMask = 4 },
}

local STATUS_KEYS = {
    stack = { "stack", "stackCount", "count" },
    timeLeft = { "timeLeft", "time_left", "remainTime", "remainingTime", "remain_time" },
    name = { "name", "buffName" },
    icon = { "path", "iconPath", "icon_path", "icon", "skillIcon", "skill_icon", "texture" },
}

local function NowMs() return math.max(0, tonumber(S.NowMs and S.NowMs()) or 0) end
local function Clamp(value, minimum, maximum)
    value = math.floor(tonumber(value) or minimum)
    if value < minimum then return minimum end
    if value > maximum then return maximum end
    return value
end

local function CopyShallow(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for key, item in pairs(value) do
        if type(item) ~= "table" then out[key] = item end
    end
    return out
end

local function PickEffectId(row)
    -- 优先实机字段 buff_id；参考 wbdebuff/buffblackdragon.lua:46 用它匹配 23474/25846。
    -- effectId 可能不同，不能替换状态 map 的 ID。
    if type(row) ~= "table" then return nil end
    return tonumber(row.buff_id or row.buffId or row.buffID or row.effectId or row.effect_id or row.id or row.buffType or row.buff_type or row.type)
end

local function ExtractEffectId(data, tooltip)
    return PickEffectId(data) or PickEffectId(tooltip)
end

-- 每行会多次提取字段；直接检查两份原始来源，避免反复创建捕获keys的临时闭包。
-- 仍先完整扫描primary的别名，再扫描secondary；0有效，false/非法数字不阻止后续别名。
local function PickNumber(primary, secondary, keys)
    if type(primary) == "table" then
        for _, key in ipairs(keys) do
            local value = tonumber(primary[key])
            if value ~= nil then return value end
        end
    end
    if type(secondary) == "table" then
        for _, key in ipairs(keys) do
            local value = tonumber(secondary[key])
            if value ~= nil then return value end
        end
    end
    return nil
end

local function PickString(primary, secondary, keys)
    if type(primary) == "table" then
        for _, key in ipairs(keys) do
            local value = primary[key]
            if type(value) == "string" and value ~= "" then return value end
        end
    end
    if type(secondary) == "table" then
        for _, key in ipairs(keys) do
            local value = secondary[key]
            if type(value) == "string" and value ~= "" then return value end
        end
    end
    return nil
end

-- 名称/图标统一经 BuffMetadataV3 缓存解析，这里只保留访问器。
local function BuffMeta()
    return S.Services ~= nil and S.Services.BuffMetadataV3 or nil
end
local function HasCachedBuffInfo(id)
    local meta = BuffMeta()
    if meta == nil or type(meta.GetCached) ~= "function" then return false end
    if type(meta.HasPositiveCached) == "function" then return meta:HasPositiveCached(id) end
    return meta:GetCached(id) ~= nil
end
local function FillBuffInfo(id, name, iconPath, needsName)
    local meta = BuffMeta()
    if meta == nil then return name, iconPath end
    local found, cachedName, cachedIcon
    if type(meta.GetInfoValues) == "function" then found, cachedName, cachedIcon = meta:GetInfoValues(id) end
    if found == nil then
        -- 旧服务和替换方法仍只读取调用者缺少的字段，保持元数据回调次序。
        local info = meta:GetInfo(id)
        if info then
            if needsName then name = info.name end
            if iconPath == "" then iconPath = info.iconPath end
        end
    elseif found then
        if needsName then name = cachedName end
        if iconPath == "" then iconPath = cachedIcon end
    end
    return name, iconPath
end

-- 保守提取原生尾部返回中的名称（A:Call 最多额外三个值）。名称须为短非数字字符串，不含路径分隔或扩展名；ID、
-- 图标路径、整段 tooltip 文本均拒绝，不能猜。
local function NameFromExtra(extra)
    if type(extra) ~= "table" then return nil end
    for i = 1, #extra do
        local v = extra[i]
        if type(v) == "string" and v ~= "" and #v <= 64
            and string.match(v, "^%d+$") == nil
            and string.find(v, "/", 1, true) == nil
            and string.find(v, "\\", 1, true) == nil
            and string.find(v, ".dds", 1, true) == nil
            and string.find(v, "\n", 1, true) == nil then
            return v
        end
    end
    return nil
end


local function AddSourceMask(mask, sourceMask)
    mask = math.max(0, math.floor(tonumber(mask) or 0))
    sourceMask = math.max(1, math.floor(tonumber(sourceMask) or 1))
    if math.floor(mask / sourceMask) % 2 == 0 then mask = mask + sourceMask end
    return mask
end

local function CopyLane(row)
    if type(row) ~= "table" then return { available = false, reliable = false, count = 0, scanned = 0, limit = 0, rows = {} } end
    local out = {
        available = row.available == true,
        reliable = row.reliable == true,
        complete = row.complete == true,
        count = tonumber(row.count) or 0,
        scanned = tonumber(row.scanned) or 0,
        limit = tonumber(row.limit) or 0,
        at = tonumber(row.at) or 0,
        rows = {},
    }
    for index, item in ipairs(type(row.rows) == "table" and row.rows or {}) do
        out.rows[index] = {
            index = tonumber(item.index) or index,
            effectId = item.effectId,
            data = CopyShallow(item.data),
            tooltip = CopyShallow(item.tooltip),
            extra = CopyShallow(item.extra),
            tooltipExtra = CopyShallow(item.tooltipExtra),
        }
    end
    return out
end

function A:_CacheKey(unitId)
    return tostring(unitId or "")
end

-- 按最后采集时间排序，缓存命中不移动。正常同帧/递增时钟从尾部插入；
-- 时钟回退或同步重入后的旧采集按原时间插回，同时间按写入顺序淘汰。
local cacheAge = { cache = A.cache, nodes = {} }
local function ResetCacheAge(cache)
    cacheAge = { cache = cache, nodes = {} }
end
local function UnlinkAge(node)
    local older, newer = node.older, node.newer
    if older ~= nil then older.newer = newer else cacheAge.oldest = newer end
    if newer ~= nil then newer.older = older else cacheAge.newest = older end
    node.older, node.newer = nil, nil
end
local function InsertAge(node, at)
    local older = cacheAge.newest
    while older ~= nil and older.at > at do older = older.older end
    local newer
    if older ~= nil then newer = older.newer else newer = cacheAge.oldest end
    node.at, node.older, node.newer = at, older, newer
    if older ~= nil then older.newer = node else cacheAge.oldest = node end
    if newer ~= nil then newer.older = node else cacheAge.newest = node end
end

function A:_Store(key, entry)
    if cacheAge.cache ~= self.cache then
        ResetCacheAge(self.cache)
        self.cacheCount = 0
        for cachedKey, cachedEntry in pairs(self.cache) do
            local node = { key = cachedKey }
            cacheAge.nodes[cachedKey] = node
            InsertAge(node, math.max(tonumber(cachedEntry.at) or 0, cachedEntry.buffIds and cachedEntry.buffIds.at or 0))
            self.cacheCount = self.cacheCount + 1
        end
    end
    local node = cacheAge.nodes[key]
    if node ~= nil then
        UnlinkAge(node)
    else
        node = { key = key }
        cacheAge.nodes[key] = node
        self.cacheCount = self.cacheCount + 1
    end
    self.cache[key] = entry
    InsertAge(node, math.max(tonumber(entry.at) or 0, entry.buffIds and entry.buffIds.at or 0))
    while self.cacheCount > self.cacheMax do
        local oldest = cacheAge.oldest
        UnlinkAge(oldest)
        self.cache[oldest.key], cacheAge.nodes[oldest.key] = nil, nil
        self.cacheCount = self.cacheCount - 1
    end
end

function A:_LaneGate(lane)
    local spec = LANES[lane]
    if spec == nil or S.Api == nil or X2Unit == nil then return nil, false, false, false end
    local prefix = "X2Unit:"
    local canCount = S.Api:IsCapabilityAllowed(prefix .. spec.count) == true
    local canData = S.Api:IsCapabilityAllowed(prefix .. spec.data) == true
    local canTip = S.Api:IsCapabilityAllowed(prefix .. spec.tip) == true
    return spec, canCount, canData, canTip
end

function A:_ScanLane(unitId, lane, limit, wantedIds)
    local spec, canCount, canData, canTip = self:_LaneGate(lane)
    if spec == nil or canCount ~= true then return { available = false, reliable = false, count = 0, scanned = 0, limit = limit, rows = {} } end

    self.nativeReads = self.nativeReads + 1
    local okCount, rawCount = S.Api:Call(X2Unit, spec.count, unitId)
    if okCount ~= true then
        self.scanFailures = self.scanFailures + 1
        return { available = false, reliable = false, count = 0, scanned = 0, limit = limit, rows = {} }
    end

    local count = math.max(0, math.floor(tonumber(rawCount) or 0))
    local scanned = math.min(count, limit)
    local rows, reliable, matchedId = {}, canData == true, nil
    if canData ~= true and canTip ~= true then reliable = false end

    local dataWorking, tipWorking = canData == true, canTip == true
    for index = 1, scanned do
        local data, tooltip = nil, nil
        local dataExtra, tipExtra = nil, nil
        if dataWorking then
            self.nativeReads = self.nativeReads + 1
            -- A:Call 在第 4-6 位暴露原生额外返回；部分 RU 把显示名移出行表放到第二返回值，须捕获而非丢弃。
            local okData, value, _, b2, c2, d2 = S.Api:Call(X2Unit, spec.data, unitId, index)
            if okData == true then
                data = value
                if not wantedIds and (b2 ~= nil or c2 ~= nil or d2 ~= nil) then dataExtra = { b2, c2, d2 } end
            else
                dataWorking, reliable = false, false
            end
        end
        local effectId = ExtractEffectId(data, nil)
        -- ID 缺失，或无名称且共享 metadata 尚未解析时，才读已有 Plates 证据支持的 tooltip 行。
        -- 解析结果交回缓存，避免稳态重复查询。
        local needsTooltip = effectId == nil
        if not wantedIds and not needsTooltip then
            local rowName = PickString(data, nil, STATUS_KEYS.name) or NameFromExtra(dataExtra)
            needsTooltip = rowName == nil and not HasCachedBuffInfo(effectId)
        end
        if tipWorking and needsTooltip then
            self.nativeReads = self.nativeReads + 1
            self.tooltipFallbacks = self.tooltipFallbacks + 1
            local okTip, value, _, tb, tc, td = S.Api:Call(X2Unit, spec.tip, unitId, index)
            if okTip == true then
                tooltip = value
                if not wantedIds and (tb ~= nil or tc ~= nil or td ~= nil) then tipExtra = { tb, tc, td } end
            else
                tipWorking, reliable = false, false
            end
            if effectId == nil then effectId = ExtractEffectId(data, tooltip) end
        end
        if wantedIds then
            rows[index] = effectId
            if effectId == nil then reliable = false end
            if effectId and wantedIds[effectId] then
                scanned,matchedId = index,effectId
                break
            end
        else
            rows[#rows + 1] = {
                index = index, effectId = effectId, data = CopyShallow(data), tooltip = CopyShallow(tooltip),
                extra = dataExtra, tooltipExtra = tipExtra,
            }
        end
    end
    local complete = scanned >= count
    if complete ~= true then reliable = false end
    return { available = true, reliable = reliable, complete = complete, count = count, scanned = scanned, limit = limit, rows = rows }, matchedId
end

function A:AcquireConsumer(token, options)
    if self.Demand == nil then return false, "aura demand unavailable" end
    return self.Demand:Acquire(token, options, "aura_consumer")
end

function A:ReleaseConsumer(token)
    if self.Demand == nil then return false, "aura demand unavailable" end
    return self.Demand:Release(token, "aura_consumer")
end

function A:ClearCache()
    self.cache, self.cacheCount = {}, 0
    ResetCacheAge(self.cache)
    return true
end

-- 两种公开读取共用采集入口：TTL、覆盖范围、强刷和revision只在这里裁定。
-- 缓存引用只交给本文件的私有投影，不传入可覆盖的公开GetStatusMap/GetSnapshot。
local function CollectSnapshot(self, unitId, options)
    options = type(options) == "table" and options or {}
    if self.Demand == nil or self.Demand.count <= 0 then return nil, nil, nil, "aura service has no consumer" end
    local key = self:_CacheKey(unitId)
    if key == "" then return nil, nil, nil, "unit id required" end

    local ttlMs = Clamp(options.ttlMs or self.defaultTtlMs, 0, 2000)
    local requested = {
        buff = options.buff ~= false and Clamp(options.buffLimit or options.limit or 64, 0, 256) or 0,
        debuff = options.debuff ~= false and Clamp(options.debuffLimit or options.limit or 64, 0, 256) or 0,
        hidden = options.hidden == true and Clamp(options.hiddenLimit or options.limit or 64, 0, 256) or 0,
    }
    local now = NowMs()
    local cached = self.cache[key]
    local entry = type(cached) == "table" and cached or { unitId = key }
    local changed = false
    for lane, limit in pairs(requested) do
        if limit > 0 then
            local existing = entry[lane]
            -- 留存模式的Buff/DeBuff事件可能在同一时钟刻度内增删；ttl=0仍会命中旧缓存。
            -- 仅显式forceRefresh绕过缓存，其他消费者/常规轮询继续共享TTL，不改事实分类。
            local fresh = options.forceRefresh~=true and type(existing) == "table" and now - (tonumber(existing.at) or 0) <= ttlMs
            local covered = fresh and (existing.complete == true or (tonumber(existing.limit) or 0) >= limit)
            if covered ~= true then
                local scanned = self:_ScanLane(unitId, lane, limit)
                scanned.at = now
                entry[lane] = scanned
                if lane == "buff" then entry.buffIds=nil end
                if lane == "buff" then entry.buffIds = nil end
                changed = true
            end
        end
    end

    if changed == true or cached == nil then
        entry.at = now
        self.revision = self.revision + 1
        entry.revision = self.revision
        self:_Store(key, entry)
        cached = entry
    else
        cached = entry
    end

    return cached, requested, key
end

function A:GetSnapshot(unitId, options)
    local cached, requested, key, err = CollectSnapshot(self, unitId, options)
    if cached == nil then return nil, err end
    return {
        unitId = key,
        revision = tonumber(cached.revision) or 0,
        at = tonumber(cached.at) or 0,
        buff = requested.buff > 0 and CopyLane(cached.buff) or nil,
        debuff = requested.debuff > 0 and CopyLane(cached.debuff) or nil,
        hidden = requested.hidden > 0 and CopyLane(cached.hidden) or nil,
    }
end

-- 从已有快照生成 id/source/stack/time/name/icon，不再读 Native；业务判定由消费者处理。
local function NormalizeStatusMap(snapshot, options, copyExtras)
    snapshot = type(snapshot) == "table" and snapshot or {}
    options = type(options) == "table" and options or {}
    local requested = {
        buff = options.buff ~= false,
        debuff = options.debuff == true,
        hidden = options.hidden == true,
    }
    local map = {}
    local meta = { available = true, complete = true, reliable = true, rows = 0, lanes = 0 }

    for _, lane in ipairs({ "buff", "debuff", "hidden" }) do
        if requested[lane] == true then
            meta.lanes = meta.lanes + 1
            local laneRow = snapshot[lane]
            if type(laneRow) ~= "table" or laneRow.available ~= true then
                meta.available, meta.complete, meta.reliable = false, false, false
            else
                if laneRow.complete ~= true then meta.complete = false end
                if laneRow.reliable ~= true then meta.reliable = false end
                local laneSpec = LANES[lane]
                for _, item in ipairs(type(laneRow.rows) == "table" and laneRow.rows or {}) do
                    meta.rows = meta.rows + 1
                    local id = tonumber(item.effectId) or ExtractEffectId(item.data, item.tooltip)
                    if id ~= nil then
                        local data, tooltip = item.data, item.tooltip
                        local stack = PickNumber(tooltip, data, STATUS_KEYS.stack) or 1
                        local timeLeft = PickNumber(tooltip, data, STATUS_KEYS.timeLeft)
                        local name = PickString(tooltip, data, STATUS_KEYS.name) or ""
                        local iconPath = PickString(tooltip, data, STATUS_KEYS.icon) or ""
                        -- 当前 RU 单位行常无 name，偶尔无 icon。名称只是原始 ID 占位或 icon 缺失时触发缓存
                        -- ability-tooltip；先检查零额外读取成本的原生尾部返回。
                        if name == "" or name == tostring(id) then
                            -- 缓存的data/tooltip已在扫描时浅复制；额外返回仍可能含原生table。
                            -- 旧公开快照会先剔除table，改变稀疏数组的#，combined须保留这一名称判定。
                            local extra = copyExtras == true and CopyShallow(item.extra) or item.extra
                            local tooltipExtra = copyExtras == true and CopyShallow(item.tooltipExtra) or item.tooltipExtra
                            local extraName = NameFromExtra(extra) or NameFromExtra(tooltipExtra)
                            if extraName ~= nil then name = extraName end
                        end
                        local needsName = name == "" or name == tostring(id)
                        if needsName or iconPath == "" then
                            name, iconPath = FillBuffInfo(id, name, iconPath, needsName)
                        end
                        if name == "" then name = tostring(id) end
                        -- 把从单位行或 tooltip 得到的有效解析通过 Remember 交回共享元数据服务，使已知名称
                         -- ID 的共享正缓存门禁停止重新读取 tooltip。
                        if name ~= tostring(id) then
                            local meta = BuffMeta()
                            if meta ~= nil and meta.Remember ~= nil then
                                meta:Remember(id, name, iconPath)
                            end
                        end
                        local entry = map[id]
                        if entry == nil then
                            entry = {
                                id = id, stack = stack, timeLeft = timeLeft, timeKnown = timeLeft ~= nil,
                                sourceMask = 0, sources = {}, name = name, iconPath = iconPath,
                            }
                            map[id] = entry
                        else
                            entry.stack = math.max(tonumber(entry.stack) or 1, stack)
                            if (entry.name == nil or entry.name == "" or entry.name == tostring(entry.id)) and name ~= "" then entry.name = name end
                            if (entry.iconPath == nil or entry.iconPath == "") and iconPath ~= "" then entry.iconPath = iconPath end
                            if timeLeft ~= nil and (entry.timeKnown ~= true or timeLeft > (tonumber(entry.timeLeft) or 0)) then
                                entry.timeLeft, entry.timeKnown = timeLeft, true
                            end
                        end
                        entry.sourceMask = AddSourceMask(entry.sourceMask, laneSpec and laneSpec.sourceMask or 1)
                        entry.sources[lane] = true
                    end
                end
            end
        end
    end
    if meta.lanes == 0 then meta.available, meta.complete, meta.reliable = false, false, false end
    return map, meta
end

function A:GetStatusMap(snapshot, options)
    return NormalizeStatusMap(snapshot, options, false)
end

local function CopyLaneHeader(row)
    if type(row) ~= "table" then return { available = false, reliable = false, count = 0, scanned = 0, limit = 0 } end
    return {
        available = row.available == true,
        reliable = row.reliable == true,
        complete = row.complete == true,
        count = tonumber(row.count) or 0,
        scanned = tonumber(row.scanned) or 0,
        limit = tonumber(row.limit) or 0,
        at = tonumber(row.at) or 0,
    }
end

-- 团队高亮只需要效果 ID。只读缓存中的 ID 前缀，绝不把提前命中或缺失详情的行交给完整 HUD。
function A:FindUnitBuffId(unitId, wantedIds, limit, ttlMs, forceRefresh)
    if self.Demand == nil or self.Demand.count <= 0 or type(wantedIds) ~= "table" then return nil end
    local key = self:_CacheKey(unitId)
    if key == "" then return nil end
    local now = NowMs()
    limit,ttlMs = Clamp(limit or 64,1,256),Clamp(ttlMs or self.defaultTtlMs,0,2000)
    local entry = self.cache[key] or {unitId=key}
    local lane, idsOnly = entry.buff, false
    if entry.buffIds and (not lane or entry.buffIds.at >= lane.at) then lane,idsOnly=entry.buffIds,true end
    if not forceRefresh and lane and now >= lane.at and now-lane.at <= ttlMs then
        local unresolved=false
        for index=1,math.min(limit,lane.scanned) do
            local item=lane.rows[index]
            local id
            if idsOnly then id=item elseif item then id=item.effectId end
            if id and wantedIds[id] then return id,CopyLaneHeader(lane) end
            if not id then unresolved=true end
        end
        if lane.scanned >= math.min(limit,lane.count) then
            local coverage=CopyLaneHeader(lane)
            if unresolved then coverage.reliable=false end
            return nil,coverage
        end
    end
    local matchedId
    lane,matchedId=self:_ScanLane(unitId,"buff",limit,wantedIds)
    lane.at=now
    entry=self.cache[key] or entry
    entry.buffIds=lane
    self:_Store(key,entry)
    return matchedId,CopyLaneHeader(lane)
end

-- 直接返回完全分离的归一化map/meta和标量覆盖摘要，省去仅供中转的逐行CopyLane副本。
-- 先固定本次lane引用和头信息，Metadata回调同步重入/强刷也不能混入下一次采集事实。
function A:GetUnitStatusMap(unitId, options)
    local cached, requested, key, err = CollectSnapshot(self, unitId, options)
    if cached == nil then return nil, nil, nil, err end
    local snapshot = {
        buff = requested.buff > 0 and cached.buff or nil,
        debuff = requested.debuff > 0 and cached.debuff or nil,
        hidden = requested.hidden > 0 and cached.hidden or nil,
    }
    local summary = {
        unitId = key,
        revision = tonumber(cached.revision) or 0,
        at = tonumber(cached.at) or 0,
        buff = snapshot.buff ~= nil and CopyLaneHeader(snapshot.buff) or nil,
        debuff = snapshot.debuff ~= nil and CopyLaneHeader(snapshot.debuff) or nil,
        hidden = snapshot.hidden ~= nil and CopyLaneHeader(snapshot.hidden) or nil,
    }
    local map, meta = NormalizeStatusMap(snapshot, options, true)
    return map, meta, summary, nil
end

-- 存在性判断保守：所需 ID 未观察到且请求 lane 不完整或不可靠时，返回未知 ok=nil，不能伪造失败。供团队就绪及
-- Healer/Plates 消费。
function A:EvaluateRequiredEffects(snapshot, requiredIds, options)
    requiredIds = type(requiredIds) == "table" and requiredIds or {}
    local statusMap, meta = self:GetStatusMap(snapshot, options)
    local present, missing, seen = {}, {}, {}
    for _, rawId in ipairs(requiredIds) do
        local id = tonumber(rawId)
        if id ~= nil and id > 0 and seen[id] ~= true then
            seen[id] = true
            if statusMap[id] ~= nil then present[#present + 1] = id else missing[#missing + 1] = id end
        end
    end
    local configured = next(seen) ~= nil
    local ok = true
    if #missing > 0 then
        if meta.available == true and meta.complete == true and meta.reliable == true then ok = false else ok = nil end
    end
    return { configured = configured, ok = ok, present = present, missing = missing, meta = meta, statusMap = statusMap }
end

function A:GetHealth()
    return {
        ok = self.Demand ~= nil,
        consumers = self.Demand and self.Demand.count or 0,
        cache = self.cacheCount,
        revision = self.revision,
        nativeReads = self.nativeReads,
        tooltipFallbacks = self.tooltipFallbacks,
        scanFailures = self.scanFailures,
    }
end

if S.Demand ~= nil and type(S.Demand.Create) == "function" then
    local lease, err = S.Demand:Create({
        id = A.Id,
        owner = A,
        projectionOwner = A,
        projectionConsumersField = "consumers",
        projectionCountField = "consumerCount",
        normalize = function(options)
            options = type(options) == "table" and options or {}
            return { purpose = tostring(options.purpose or "generic") }
        end,
        reconcile = function(_, before, after)
            if (tonumber(after.count) or 0) == 0 and (tonumber(before.count) or 0) > 0 then A:ClearCache() end
            return true
        end,
        quiesce = function() A:ClearCache(); return true end,
    })
    if lease == nil then error(err) end
    A.Demand = lease
else
    error("Demand foundation unavailable for AuraObservationV3")
end
