-- 技能资料缓存长时间回归；仅替换 Native，不读取角色存档，不进入 TOC。
local passed,failed=0,0
local function Count(t)local n=0;for _ in pairs(t)do n=n+1 end;return n end
local function Test(name,fn)
    local ok,err=xpcall(fn,debug.traceback)
    if ok then passed=passed+1;print('PASS skill-cache '..name)
    else failed=failed+1;print('FAIL skill-cache '..name..': '..tostring(err))end
end
local function Boot(native)
    local h={reads=0,imports=0}
    local env=setmetatable({}, {__index=_G});env._G=env
    local S={Services={},ApiImports={AcquireApi=function()h.imports=h.imports+1;return true end}}
    env.ReplicatedSuite=S
    env.X2Skill=native and {Info=function(_,id)h.reads=h.reads+1;return {name='Skill '..id,iconPath='skill/'..id..'.dds'}end} or {}
    local chunk=assert(loadfile(arg[1] or 'services/rs_skill_metadata_v3.lua'));setfenv(chunk,env);chunk()
    h.M=S.Services.SkillMetadataV3;return h.M,h
end
Test('ten thousand unique unresolved skills retain exactly the newest 512',function()
    local M=Boot(false)
    for id=1,10000 do M:GetSkillInfo(id,'Fallback')end
    assert(M.cacheCount==512 and Count(M.cache)==512,'512-entry cache grew to '..Count(M.cache))
    assert(Count(M.order)==512 and M.evictions==9488,'eviction queue or counters diverged')
    for id=1,10000 do assert((M.cache[tostring(id)]~=nil)==(id>9488),'FIFO retained wrong ID '..id)end
end)
Test('resolved skill metadata is bounded across repeated full capacity wraps',function()
    local M,h=Boot(true)
    for id=1,2048 do local row=M:GetSkillInfo(id);assert(row.resolved and row.iconPath=='skill/'..id..'.dds')end
    assert(h.reads==2048 and h.imports==1 and M.cacheCount==512 and Count(M.cache)==512)
    local reads=h.reads
    for _=1,1000 do local row=M:GetSkillInfo(2048);row.name='changed';row.iconPath='changed'end
    assert(h.reads==reads and M:GetSkillInfo(2048).name=='Skill 2048','hit reread Native or exposed cached row')
    assert(Count(M.order)==512 and M.cacheCount==512)
end)
Test('refreshing an existing key neither grows the queue nor changes FIFO age',function()
    local M=Boot(false);M.cacheMax=3
    M:GetSkillInfo(1);M:GetSkillInfo(2);M:GetSkillInfo(3)
    M:_Store(1,{skillId=1,name='Updated'})
    assert(M.cacheCount==3 and Count(M.order)==3)
    M:GetSkillInfo(4)
    assert(M.cache['1']==nil and M.cache['2'] and M.cache['3'] and M.cache['4'],'replacement duplicated FIFO position')
    for id=5,300 do M:GetSkillInfo(id)end
    assert(M.cacheCount==3 and Count(M.cache)==3 and Count(M.order)==3)
    assert(M.cache['298'] and M.cache['299'] and M.cache['300'])
end)
Test('invalid IDs do not enter the cache or acquire a Native lease',function()
    local M,h=Boot(true)
    for _,id in ipairs({false,'bad',0,-1})do assert(M:GetSkillInfo(id).skillId==nil)end
    assert(M.cacheCount==0 and Count(M.order)==0 and h.reads==0 and h.imports==0)
end)
print(('SKILL CACHE RESULT %d passed / %d failed'):format(passed,failed))
assert(failed==0)
