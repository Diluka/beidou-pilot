-- 战斗每个行动号只请求一次起跳。调用者持有移动权、校验任务归属，并在交接前撤掉旧移动。
-- 每拍传同一状态和最新请求；撤销时传 nil，只有本次确实按下的跳键才需要释放。
local tactics = require("lib.combat.tactics")
local M = {}

local function launch(state, env, world, graph, request, target, facing)
    if env.prepare_jump and not env.prepare_jump() then return end
    local c = world.character
    local technique = tactics(state, c.job)
    if
        not technique
        or not technique.grounded
        or request.skill_id ~= technique.skill_id
        or not request.jump_far_x
        or request.jump_y ~= c.y
        or request.jump_hp ~= c.hp
        or request.jump_direction ~= facing
    then
        return
    end
    local platform, _, run = technique.grounded(graph, c, target, world, facing)
    if not platform or (run == true) ~= (request.jump_run == true) then return end
    if run then
        -- 两端的观察可能差一拍；只接受原安全走廊预留的同向 16px，且本拍仍符合助跑条件。
        if type(request.jump_x) ~= "number" then return end
        local advance = (c.x - request.jump_x) * (facing == "right" and 1 or -1)
        if not (advance >= 0 and advance <= 16) or not env.player.move(facing) then return end
    elseif request.jump_x ~= c.x then
        return
    end
    if not env.player.jump() then
        if run then env.player.move(nil, "x") end
        return
    end
    return { target_id = request.target_id, at = env.now, x = c.x, hp = c.hp, direction = facing, run = run }
end

function M.step(state, env, world, graph, request)
    local c, jump = world.character, state.jump
    local id = request and request.phase == "jump_throw" and request.jump_id
    local reason
    if jump and (id ~= state.jump_id or request.target_id ~= jump.target_id) then
        reason = "jump_interrupted"
    elseif not jump and not (type(id) == "number" and id > 0 and id % 1 == 0) then
        return false
    elseif not jump and state.jump_id and id <= state.jump_id then
        -- 拒绝也消耗行动号，旧请求不能再次按跳或打断新路线。
        return true, "holding", state.jump_reason
    else
        local target
        for _, mob in ipairs(world.mobs or {}) do
            if mob.object_id == request.target_id then
                target = mob
                break
            end
        end
        if env.accept_target and not env.accept_target(target) then target = nil end
        local facing = env.facing()
        if jump then
            if c.on_ground and jump.airborne then
                reason = "jump_landed"
            elseif
                c.on_ground == nil
                or c.on_rope ~= false
                or not c.hp
                or c.hp < jump.hp
                or world.monsters_complete ~= true
                or not target
                or target.active == false
                or facing ~= jump.direction
                or (not jump.run and math.abs(c.x - jump.x) > 1)
            then
                reason = "jump_interrupted"
            elseif env.now - jump.at >= 0.35 then
                -- 攻击端失联也不能跨过初升期保持跳键。
                reason = "jump_timeout"
            elseif not c.on_ground then
                jump.airborne = true
            end
        else
            state.jump_id, state.jump_reason = id, nil
            state.jump = launch(state, env, world, graph, request, target, facing)
            if not state.jump then
                reason = "jump_rejected"
            elseif env.event then
                env.event("movement.jump_throw", {
                    task_id = state.task_id,
                    jump_id = id,
                    target_id = request.target_id,
                    platform = c.platform,
                    x = c.x,
                    y = c.y,
                })
            end
        end
    end
    if reason then
        if jump then
            env.player.jump(false)
            if jump.run then env.player.move(nil, "x") end
        end
        state.jump, state.jump_reason = nil, reason
    end
    return true, reason and "holding" or "jump_throw", reason
end

return M
