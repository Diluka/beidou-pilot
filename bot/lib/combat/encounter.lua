-- 调用者已经持有动作槽时，内联传递本拍的目标与移动反馈。选技、站位、起跳与攻击
-- 仍由同一个执行器处理；不向调度器伪造其他会话的任务、回执或战斗事实。
local executor = require("lib.combat.executor")
local environment = require("lib.combat.environment")
local directive = require("lib.combat.directive")
local jump = require("lib.movement.combat_jump")
local skills = require("lib.combat.skills")
local M = {}

function M.step(ctx, s, spec)
    local g, now = ctx.game, ctx.tick.time
    local e = s.encounter
    if not e or e.scene ~= g.world.scene_generation or e.target ~= spec.object_ids or e.last + 1 ~= ctx.tick.index then
        if e then
            g.player.skill(nil)
            g.player.jump(false)
        end
        e = {
            scene = g.world.scene_generation,
            target = spec.object_ids,
            combat = { effect_catalog = spec.catalog },
            motion = {},
        }
        s.encounter = e
    end
    e.last = ctx.tick.index
    local env = environment(ctx, now, {
        read = ctx.shared.read,
        event = function(topic, value)
            if topic == "combat.attack" or topic == "movement.jump_throw" then
                g.log(
                    ("%s %s id=%s skill=%s (%g,%g)"):format(
                        topic,
                        value.tactic or "",
                        value.target_id,
                        value.skill_id or 0,
                        g.character.x,
                        g.character.y
                    )
                )
            end
        end,
    })
    local task = {
        task_id = ctx.tick.script_id,
        executor = "combat",
        hunt = true,
        map_id = g.world.map_id,
        scene_generation = e.scene,
        mode = "objects",
        object_ids = spec.object_ids,
        focus_object_id = spec.focus_object_id,
        avoid_damage = false,
    }
    local world = env.observe()
    local order, why = directive.resolve(e.combat, task, world, env)
    if not order then return nil, why end
    order.phase, order.direct_only = "fight", spec.direct_only
    env.task, env.order, env.move = task, order, e.move or { can_redirect = true }
    env.observe = function() return world end
    local ok, err = executor.step(e.combat, env)
    if not ok then return nil, err end
    if env.receipt then return nil, env.receipt.reason end
    local result = executor.feedback(e.combat)
    local handled, phase, reason = jump.step(e.motion, env, world, env.navigation(), result)
    e.move = handled and { phase = phase, reason = reason, jump_id = e.motion.jump_id, target_id = result.target_id }
        or nil
    if result.phase == "paused" then
        local stop = skills.stop_reason(env.bot_root, result.reason)
        if stop and stop ~= "inventory_unknown" and stop ~= "restricted" then return nil, stop end
    end
    return result
end

-- 指定对象的短委派。只执行战斗端回传的转向或战斗跳，行程仍归调用者。
function M.target(ctx, s, mob, fixed)
    local p = ctx.game.player
    if s.hold then return true end
    local result, why = M.step(ctx, s, { object_ids = mob.object_id, direct_only = fixed, catalog = s.catalog })
    if not result then return nil, why end
    if result.phase == "need_facing" then
        local ok, reason = p.move(result.reason)
        if not ok then return nil, reason end
    elseif result.phase == "positioning" or result.phase == "blocked" then
        if result.phase == "blocked" then s.encounter = nil end
        return false, nil, false, result
    elseif result.phase ~= "jump_throw" then
        p.move(nil)
    end
    return true, nil, result.phase == "engaged" and result.reason == "attacking"
end

function M.resume(ctx, s)
    local e = s.encounter
    if not e or not e.combat.jump then return end
    if not s.hold and not s.clear and e.scene == ctx.game.world.scene_generation and e.last + 1 == ctx.tick.index then
        for _, mob in ipairs(ctx.game.scene.monsters or {}) do
            if mob.object_id == e.target and mob.active ~= false and mob.hp_percent ~= 0 then
                return M.target(ctx, s, mob)
            end
        end
    end
    s.encounter = nil
    ctx.game.player.stop("owned")
    return true
end

return M
