-- 战斗只计算本次想去的站位；是否到位、跨平台路径和所有方向输入都由 movement 处理。
local terrain = require("lib.terrain")
local range = require("lib.hunt_range")
local space = require("lib.combat.space")
local audit = require("lib.combat.audit")
local band = require("lib.hunt.band")
local M = {}

function M.may_hit(shot, character, mob)
    return range.may_overlap(shot, character, mob, "left") or range.may_overlap(shot, character, mob, "right")
end

function M.plan(state, env, world, mob, shot)
    local c = world.character
    if state.params.hunt and mob.can_fly == true then
        -- 只能使用本拍在授权接战平台内核实的短移点，不能按怪物脚点换层。
        return state.directive.flight_point
    end
    local previous = state.stance
    -- 保留一小段已规划的路，避免对移动目标逐帧重置导航边；每拍仍先核对当前位置能否出手。
    if previous and previous.target == mob.object_id and previous.skill == shot.skill_id
        and (not env.stance_top or previous.y >= env.stance_top)
        and band.inside(state.assignment, previous.x, previous.y)
        and previous.until_time > env.now then return previous end
    local point
    if state.params.proximity_range then
        local offset = state.params.proximity_range / 2
        point = {x = mob.x + (c.x < mob.x and -offset or offset), y = mob.y}
    else
        -- 只需原版平台和坡段，不在战斗会话重复构造导航边。
        local graph = env.navigation()
        if not graph then return end
        local here = terrain.platform_at(graph, c.x, c.y, graph.model.stand_height)
        local there = terrain.platform_at(graph, mob.x, mob.y, graph.model.stand_height)
        -- 预选只查几何和近身挥击；到站后由 aim 查询真实弹道，不把预计通畅当成命中。
        local function candidate(index)
            local platform = graph.platforms[index]
            if not platform or state.assignment and state.assignment.zones and not state.assignment.zones[index] then return end
            local room = state.params.hunt and space.room(world, platform, shot, mob, index == here and c.x)
            local p = range.approach(shot, c, mob, platform, world, nil, nil, audit.room(state.assignment, state.audit, room))
            if p and env.stance_top and p.y < env.stance_top then return end
            if p then p.cross = there and index ~= there end
            return p
        end
        point = candidate(here)
        if not point and here ~= there then point = candidate(there) end
        if not point then
            local best_distance
            for index in ipairs(graph.platforms) do
                if index ~= here and index ~= there then
                    local other = candidate(index)
                    if other then
                        local distance = (c.x - other.x)^2 + (c.y - other.y)^2
                        if not best_distance or distance < best_distance then point, best_distance = other, distance end
                    end
                end
            end
        end
    end
    if point then
        point.target, point.skill, point.until_time = mob.object_id, shot.skill_id, env.now + 0.35
        return point
    end
end

return M
