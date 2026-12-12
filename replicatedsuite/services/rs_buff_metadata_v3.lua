-- Replicated Suite · Buff 元数据
-- 作者：Replicated
-- QQ群：1104129461
-- 共用惰性 Buff 名称/图标缓存，成功和未命中都缓存，战斗回调不反复读取。
-- 来源为已放行且 Plates 验证过的 X2Ability:GetBuffTooltip(buffType,itemLevel)；返回字符串时可取第一行为名称。
if ReplicatedSuite == nil or ReplicatedSuite.BootError ~= nil then return end
local S = ReplicatedSuite
S.Services = S.Services or {}

local M = {
    Id = "v3.buff_metadata",
    version = 1,
    cache = {},
    order = {},
    orderHead = 1,
    serial = 0,
    cacheCount = 0,
    cacheMax = 512,
    hits = 0,
    misses = 0,
    nativeLookups = 0,
    nativeFailures = 0,
    evictions = 0,
    iconResolved = 0,
    iconMissing = 0,
    samples = {},
}
M.presentationBoundary = "service_only"
S.Services.BuffMetadataV3 = M

local function NormalizeId(value)
    local id = tonumber(value)
    if id == nil or id <= 0 then return nil end
    return math.floor(id + 0.5)
end
-- 只观察既有能力门，检查可用性不调用tooltip。
-- 模块加载初期API缺失不同于“该ID确实无图标”；后者可负缓存，前者必须在能力恢复后可重试。
-- 不在行绑定中查Native，也不增加定时重试；再次绑定/显式GetInfo才进入原有受限队列。
local function CanQuery()
    local api=S.Api
    if type(api)~="table" or type(api.CallCapability)~="function" or X2Ability==nil then
        return false,"capability_host_unavailable"
    end
    if type(api.IsCapabilityAllowed)=="function" then return api:IsCapabilityAllowed("X2Ability:GetBuffTooltip") end
    return true
end

-- 图标仍只接受服务已支持的Native资源字段，禁止用技能图标冒充Buff图标。
-- 额外返回/未知字段只记录类型以便实机核对，不在没有依据时猜嵌套结构或构造dds路径。
-- 最近8个ID、每条至多12个顶层字段，诊断只保留基本值，不持有原tooltip表或正文。
local function ReturnShape(value)
    if type(value)~="table" then return type(value) end
    local keys={};local count=0
    for k,v in pairs(value) do
        count=count+1
        if count>12 then keys[#keys+1]="...";break end
        local key=tostring(k);if #key>32 then key="<long-key>" end
        keys[#keys+1]=key..":"..type(v)
    end
    table.sort(keys);return "table{"..table.concat(keys,",").."}"
end
function M:_RecordProbe(sample,hasIcon)
    sample=sample or {}
    sample.iconAvailable=hasIcon==true
    if hasIcon then self.iconResolved=self.iconResolved+1
    elseif sample.reason~="capability_unavailable" then self.iconMissing=self.iconMissing+1 end
    if #self.samples>=8 then table.remove(self.samples,1) end
    self.samples[#self.samples+1]=sample
end

local function FirstIconPath(info)
    if type(info) ~= "table" then return nil end
    for _,key in ipairs({"path","iconPath","icon_path","icon","skillIcon","skill_icon","texture"}) do
        local path=info[key];if type(path)=="string" and path~="" then return path end
    end
    return nil
end
local function NameFromInfo(info)
    if type(info) ~= "table" then return nil end
    for _, key in ipairs({ "name", "buffName" }) do
        local value = info[key]
        if type(value) == "string" and value ~= "" then return value end
    end
    return nil
end

-- 正负缓存共用 512 槽 FIFO，显式首尾指针；稀疏表不能依赖 #，负缓存也必须淘汰。
-- 每次查询/新增/淘汰 O(1)，不在 Aura 路径搬移全表。
M.orderTail=1
function M:_EvictIfNeeded()
    if self.cacheCount>=self.cacheMax then
        local key=self.order[self.orderHead];self.order[self.orderHead]=nil
        self.orderHead=(self.orderHead%self.cacheMax)+1
        if key and self.cache[key]~=nil then self.cache[key]=nil;self.cacheCount=self.cacheCount-1;self.evictions=self.evictions+1 end
    end
end
function M:_Store(id,row)
    local key=tostring(id)
    if self.cache[key]==nil then
        self:_EvictIfNeeded();self.order[self.orderTail]=key
        self.orderTail=(self.orderTail%self.cacheMax)+1;self.cacheCount=self.cacheCount+1
    end
    self.serial=self.serial+1
    if type(row)=="table" then row.__cacheSerial=self.serial end
    self.cache[key]=row;return row
end
function M:GetRevision() return self.serial end
function M:HasCached(id,requireIcon)
    local row=self.cache[tostring(id)]
    if type(row)=="table" and row.__unavailable==true and (not row.iconPath or row.iconPath=="") then
        return CanQuery()~=true
    end
    return row~=nil and (requireIcon~=true or row==false or row.__iconProbeComplete==true or (type(row.iconPath)=="string" and row.iconPath~=""))
end

-- Peek 只读缓存，不读取 Native，也不缓存未命中；扫描路径据此决定是否值得读取较昂贵 tooltip 行。
local function ReadPositiveCache(self, id)
    local cached = self.cache[tostring(id)]
    if cached == nil then return nil end
    if cached == false then return nil end
    self.hits = self.hits + 1
    return cached
end

local function GetCached(self, id)
    local cached = ReadPositiveCache(self, id)
    return cached and { name = cached.name, iconPath = cached.iconPath } or nil
end
M.GetCached = GetCached

function M:HasPositiveCached(id)
    if self.GetCached ~= GetCached then return self:GetCached(id) ~= nil end
    return ReadPositiveCache(self, id) ~= nil
end

-- Remember 接收服务外得到的有效解析（如 UnitBuffTooltip 行名）；可升级此前 false 未命中，不能覆盖不同有效项。
function M:Remember(id, name, iconPath)
    local numeric = NormalizeId(id)
    if numeric == nil then return false end
    local key = tostring(numeric)
    local existing = self.cache[key]
    local cleanName=type(name)=="string" and name or ""
    local cleanIcon=type(iconPath)=="string" and iconPath or ""
    if type(existing)=="table" then
        -- Aura真实图标可补全先前只有名称的tooltip结果；不覆盖已知的另一张正向图标。
        local changed=false
        if (not existing.iconPath or existing.iconPath=="") and cleanIcon~="" then existing.iconPath=cleanIcon;changed=true end
        if (not existing.name or existing.name=="" or existing.name==key) and cleanName~="" and cleanName~=key then existing.name=cleanName;changed=true end
        if changed then
            if existing.iconPath and existing.iconPath~="" then existing.__unavailable=nil end
            self.serial=self.serial+1
        end
        return changed
    end
    if (cleanName=="" or cleanName==key) and cleanIcon=="" then return false end
    self:_Store(key,{name=cleanName,iconPath=cleanIcon});return true
end

local function ReadInfo(self, id, requireIcon)
    local numeric = NormalizeId(id)
    if numeric == nil then return false end
    local key = tostring(numeric)
    local cached = self.cache[key]
    if cached ~= nil and self:HasCached(numeric,requireIcon) then
        self.hits = self.hits + 1
        if cached == false then return false end
        return true, cached.name, cached.iconPath
    end
    self.misses = self.misses + 1
    -- 用户浏览图标时允许对“已知名称/无图标”做一次最多三个level的补全；
    -- 失败也加probe标记，后续行重绑不重复读Native。保留已有名称，不把name-only当不存在。
    local best=type(cached)=="table" and {name=cached.name or "",iconPath=cached.iconPath or ""} or nil

    local api = S.Api
    local gateOpen,gateReason=CanQuery()
    if gateOpen ~= true then
        local pending=best or {name="",iconPath=""};pending.__unavailable=true;pending.__iconProbeComplete=false
        self:_Store(key,pending)
        self.nativeFailures = self.nativeFailures + 1
        self:_RecordProbe({id=numeric,reason="capability_unavailable",detail=tostring(gateReason or "blocked")},false)
        return best ~= nil, best and best.name, best and best.iconPath
    end
    local sample

    -- 沿用项目允许的0/1/55 tooltip链。查名称可首个成功返回，显式查图标则继续到图标或预算结束。
    for _,itemLevel in ipairs({0,1,55}) do
        self.nativeLookups=self.nativeLookups+1
        local ok,info,callErr,extra,third=api:CallCapability("X2Ability:GetBuffTooltip",X2Ability,"GetBuffTooltip",numeric,itemLevel)
        -- Capability第3返回是错误，不是Native第二返回。仅记录形态，绝不将错误文本当图标路径。
        local detail=tostring(callErr or "");if #detail>192 then detail="<long-native-error>" end
        sample={id=numeric,level=itemLevel,ok=ok==true,first=ReturnShape(info),second=ReturnShape(extra),third=ReturnShape(third),error=detail}
        if ok~=true then self.nativeFailures=self.nativeFailures+1 end
        local name,iconPath
        if ok and type(info)=="string" and info~="" then
            local first=string.match(info,"^([^\r\n]+)") or "";first=string.match(first,"^%s*(.-)%s*$") or ""
            if first~="" and not string.match(first,"^%d+$") then name=first end
        elseif ok and type(info)=="table" then name=NameFromInfo(info);iconPath=FirstIconPath(info) end
        -- nil ~= "" 为true，必须显式判string，不能把空表缓存成成功后阻止图标探测。
        if iconPath~=nil or (type(name)=="string" and name~="") then
            best=best or {name="",iconPath=""}
            if best.name=="" and name then best.name=name end
            if iconPath then best.iconPath=iconPath end
            if requireIcon~=true or best.iconPath~="" then
                best.__iconProbeComplete=best.iconPath~="";self:_Store(key,best)
                sample.reason=best.iconPath~="" and "resolved" or "name_only";self:_RecordProbe(sample,best.iconPath~="")
                return true, best.name, best.iconPath
            end
        end
    end
    sample=sample or {id=numeric};sample.reason="icon_not_returned";self:_RecordProbe(sample,false)
    if best then best.__iconProbeComplete=true;self:_Store(key,best);return true,best.name,best.iconPath end
    self:_Store(key,false);return false
end

local function GetInfo(self, id, requireIcon)
    local found, name, iconPath = ReadInfo(self, id, requireIcon)
    if not found then return nil end
    return { name = name, iconPath = iconPath }
end
M.GetInfo = GetInfo

-- Aura 只消费标量。nil 表示需遵循替换的方法，false 表示本服务未找到元数据。
function M:GetInfoValues(id, requireIcon)
    if self.GetInfo ~= GetInfo then return nil end
    return ReadInfo(self, id, requireIcon)
end

function M:GetHealth()
    local samples={}
    for i,row in ipairs(self.samples) do samples[i]={};for k,v in pairs(row) do samples[i][k]=v end end
    return {
        ok = true,
        cached = self.cacheCount,
        cacheMax = self.cacheMax,
        hits = self.hits,
        misses = self.misses,
        nativeLookups = self.nativeLookups,
        nativeFailures = self.nativeFailures,
        evictions = self.evictions,
        iconResolved = self.iconResolved,
        iconMissing = self.iconMissing,
        samples = samples,
        patch = "status-library-eventbus-2",
    }
end

return
