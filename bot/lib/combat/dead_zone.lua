-- combat 死区样本：同一地图 + 技能下，记录“角色一侧区间 → 目标一侧区间”的命中失败关系。
--
-- 死区只按“攻击后目标是否掉血/死亡”判定；HP 不可观测的攻击记 hit_unknown，不产生样本。
-- 样本按 caster/target 区间保存；新样本落在已有边界附近时扩大边界。换图清空。
local M = {}

local NEAR = 16

local function interval(left, right)
    if type(left) ~= "number" or type(right) ~= "number" then return nil end
    return {math.min(left, right), math.max(left, right)}
end

local function near(left, right)
    return right[1] <= left[2] + NEAR and left[1] <= right[2] + NEAR
end

local function contains(outer, inner)
    return outer[1] <= inner[1] and outer[2] >= inner[2]
end

local function merge(outer, inner)
    return {math.min(outer[1], inner[1]), math.max(outer[2], inner[2])}
end

function M.new()
    return {map_id = nil, samples = {}}
end

-- 换图即清空；同一地图内保留，不做 TTL。
function M.observe(state, map_id)
    if state.map_id ~= map_id then
        state.map_id = map_id
        state.samples = {}
        state.misses = 0
    end
    return state
end

function M.samples(state, skill_id)
    state.samples[skill_id] = state.samples[skill_id] or {}
    return state.samples[skill_id]
end

-- 记录一次攻击未掉血；连续 3 次后把最近一次 relation 写入/扩大样本并清零计数。
function M.record_miss(state, skill_id, caster, target)
    local caster_interval = interval(caster.left, caster.right)
    local target_interval = interval(target.left, target.right)
    if not caster_interval or not target_interval then return false end
    state.pending_misses = (state.pending_misses or 0) + 1
    state.last_relation = {caster = caster_interval, target = target_interval}
    if state.pending_misses < 3 then return false end
    state.pending_misses = 0
    for _, sample in ipairs(M.samples(state, skill_id)) do
        if near(sample.caster, caster_interval) and near(sample.target, target_interval) then
            sample.caster = merge(sample.caster, caster_interval)
            sample.target = merge(sample.target, target_interval)
            return true
        end
    end
    local samples = M.samples(state, skill_id)
    samples[#samples + 1] = {caster = caster_interval, target = target_interval}
    return true
end

function M.record_hit(state)
    state.pending_misses = 0
    state.last_relation = nil
end

-- 当前关系是否落在已有死区内：命中失败关系不再重复尝试，交给 Handler 调整站位。
function M.covers(state, skill_id, caster, target)
    local caster_interval = interval(caster.left, caster.right)
    local target_interval = interval(target.left, target.right)
    if not caster_interval or not target_interval then return false end
    for _, sample in ipairs(M.samples(state, skill_id)) do
        if contains(sample.caster, caster_interval) and contains(sample.target, target_interval) then
            return true
        end
    end
    return false
end

return M
