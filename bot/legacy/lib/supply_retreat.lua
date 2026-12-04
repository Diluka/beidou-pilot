-- 撤退执行状态机的纯决策分类（R4 机械切片 B）。
--
-- 本模块只读调用方传入的已观察值并返回动作码/原因码，不做副作用：不调用
-- player、不读写 memory、不发事件、不 require main、不引用 io。quiesce 等待、
-- release_movement、arrive() 交接、return_scroll.match/step、travel 路线与
-- travel.step、report_retreat_failure、idle.step(refuge_only)，以及
-- retreat.status/protection_reason/observation_since 的实际赋值与检查顺序
-- 仍由主控 main.lua 持有。
local M = {}

-- manual 撤退的现场变化判定：手动补给只对发起时的角色、地图与场景代次有效；
-- 观察不完整或任一身份字段变化都视为现场已变。调用方负责 not failed 前置与
-- report_retreat_failure 的副作用。
function M.manual_scene_changed(retreat, retreat_observed, world, character)
    if retreat.reason ~= "manual" then return false end
    return not retreat_observed or world.map_id ~= retreat.goal
        or world.scene_generation ~= retreat.generation or character.id ~= retreat.character_id
end

-- 撤退现场是否足以继续观察/行动，以及不能观察时等待观察的原因：
--   world_unavailable   世界/角色观察不完整；
--   terrain_unavailable 世界可确认，但当前不在目标图、没有回城卷且地形不可用。
-- 返回 (can_observe, waiting_reason, at_goal)；可观察时 waiting_reason 为 nil，
-- at_goal 供主控判断无需 travel/回城卷时是否直接进入 arrive() 交接。
function M.can_observe(retreat_observed, world, goal, scroll, terrain_status)
    local at_goal = world.map_id == goal
    if not retreat_observed then return false, "world_unavailable", at_goal end
    if at_goal or scroll or terrain_status == "available" then return true, nil, at_goal end
    return false, "terrain_unavailable", at_goal
end

-- 回城卷 step 结果分类。generation 是本 tick 行动前的场景代次（pre-travel 捕获，
-- 不能改用 step 之后的 world.scene_generation 观察）；source_generation 是卷轴
-- 受理时记录的代次。到达确认要求在目标图且代次已经变化。返回
-- (outcome, failure_reason, running, requested)：
--   outcome "fallback"                回退到路线撤退；主控发事件并清 retreat.scroll
--           "arrive"                  代次已变且到达目标图；主控执行 arrive() 交接
--           "destination_unconfirmed" done 但目标图/代次不成立
--           "failed"                  failed；failure_reason 为 return_scroll_<reason>
--   running    step 后仍需 publish 并结束本 tick
--   requested  reason 是 requested；主控按原顺序先处理“首次请求”事件
function M.scroll_outcome(status, reason, world_map_id, goal, generation, source_generation)
    local running, requested = status == "running", reason == "requested"
    if status == "fallback" then return "fallback", nil, running, requested end
    if status == "done" then
        if world_map_id == goal and generation ~= source_generation then return "arrive", nil, running, requested end
        return "destination_unconfirmed", "destination_unconfirmed", running, requested
    end
    if status == "failed" then
        return "failed", "return_scroll_" .. (reason or "failed"), running, requested
    end
    return nil, nil, running, requested
end

-- 撤退 travel.step 结果分类：到达目标图才确认 "arrive"；done 但不在目标图是
-- destination_unconfirmed；failed 用 travel 给出的原因。返回 (outcome, failure)，
-- 未结束的 status 返回 nil。
function M.travel_outcome(status, reason, world_map_id, goal)
    if status == "done" then
        if world_map_id == goal then return "arrive" end
        return "failed", "destination_unconfirmed"
    end
    if status == "failed" then return "failed", reason or "travel_failed" end
end

-- 撤退失败后的分支：已取消/回城卷等待放键、现场不足以避险、同图避险。
-- 返回分支名；等待观察分支同时返回原因。defer_idle_refuge 为真表示本帧让出
-- 避险，返回 nil 表示不做动作。
function M.failure_branch(retreat, retreat_observed, terrain_ready, defer_idle_refuge)
    if retreat.cancelled or (retreat.scroll and retreat.scroll.phase == "wait") then return "release" end
    if not (retreat_observed and terrain_ready) then
        return "waiting_observation", retreat_observed and "terrain_unavailable" or "world_unavailable"
    end
    if not defer_idle_refuge then return "shelter" end
end

-- idle.step(refuge_only) 结果到撤退保护状态的映射：仍在寻找避险点为
-- seeking_refuge；已到安全平台/绳为同图 sheltered；其余 holding。
function M.shelter_status(status, reason)
    if status == "running" then return "seeking_refuge" end
    if reason == "safe_platform" or reason == "safe_rope" then return "sheltered" end
    return "holding"
end

return M
