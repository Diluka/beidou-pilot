-- Gate only: callers own the behavior and must discard its stage on revoke.
-- Contract: one state per resident session, fresh stage per generation. The
-- coordinator must publish scene_generation and bind the executor before ready. The
-- caller supplies the currently observed scene_generation, never a remembered scene.
-- step(context, state, kind, scene_generation, run, exit) invokes run(goal) only while
-- authorized; exit() disposes the stage and must not send actions. A revoked
-- generation cannot be resumed, including after a transient missing fact.
-- T4.2b: after the shared-fact authorization, a session with lib.behavior_arbiter
-- enabled must also hold the controller's normal lease (decision.grant) for its
-- current request_id; until then it reports true, "waiting" and submits no actions.
local behavior_arbiter = require("lib.behavior_arbiter")
local M = {}
local kinds = {hunt = true, follow = true, navigate = true, idle = true}

function M.step(context, state, kind, scene_generation, run, exit)
    assert(kinds[kind], "invalid behavior kind")
    local fact = context.shared.read("bot.primary_goal")
    local goal = fact and fact.session_id == "resident-primary-goal" and fact.value
    local generation = type(goal) == "table" and goal.generation
    local valid = goal and type(generation) == "number" and generation >= 0
        and generation % 1 == 0 and goal.status == "ready" and goal.kind == kind
        and context.tick.script_id ~= nil and goal.executor_session_id == context.tick.script_id
        and context.game.character and context.game.character.id ~= nil
        and goal.character_id == context.game.character.id
        and scene_generation ~= nil and goal.scene_generation == scene_generation

    if state.active and (not valid or generation ~= state.active) then
        local old = state.active
        state.active = nil
        state.retired = old
        local stopped = context.game.player.stop("owned")
        if stopped == false then state.release_failed = true end
        state.release_pending = true
        exit()
        return false, "revoked"
    end
    if state.release_failed then return false, "release_failed" end
    if state.release_pending then
        local status = context.tick.session_status(context.tick.script_id)
        if not status or status.control_released ~= true then return false, "waiting_release" end
        state.release_pending = nil
    end
    if not valid then return false, "unauthorized" end
    if state.retired and generation <= state.retired then return false, "retired" end
    local arbiter = context.state and context.state.behavior_arbiter
    if type(arbiter) == "table" and arbiter.enabled then
        local request_id = behavior_arbiter.request_id(kind, generation, context.tick.script_id, arbiter.epoch or 0)
        if arbiter.request_id ~= request_id then
            arbiter.request_id = request_id
            arbiter.granted = false
        end
        arbiter.want = true
        arbiter.want_generation = generation
        state.active = generation
        if not arbiter.granted then return true, "waiting" end
        return true, run(goal)
    end
    state.active = generation
    return true, run(goal)
end

-- 自主激活门禁（T4.3 R1c）：插件按共享事实自行决定是否 want，不再等待主控
-- goal 委派。enabled=false 时撤回租约、放键并 exit() 丢弃阶段，enabled=true 时
-- 用每次重新激活递增的 epoch 生成 request_id，收到 decision.grant 的下一 tick 才
-- 运行 run()。scene_generation 变化按撤销处理；重新激活时使用新 generation。
-- 无事件总线或 behavior_arbiter=0 时回退为直接运行（与 step 的回退语义一致）。
function M.autonomous(context, state, kind, scene_generation, enabled, run, exit)
    assert(kinds[kind], "invalid behavior kind")
    if state.active and (not enabled or scene_generation ~= state.generation) then
        state.active, state.generation = nil, nil
        local stopped = context.game.player.stop("owned")
        if stopped == false then state.release_failed = true end
        state.release_pending = true
        exit()
        return false, "revoked"
    end
    if state.release_failed then return false, "release_failed" end
    if state.release_pending then
        local status = context.tick.session_status(context.tick.script_id)
        if not status or status.control_released ~= true then return false, "waiting_release" end
        state.release_pending = nil
    end
    if not enabled or scene_generation == nil then return false, "disabled" end
    local arbiter = context.state and context.state.behavior_arbiter
    if type(arbiter) == "table" and arbiter.enabled then
        if not state.active then
            state.epoch = (state.epoch or 0) + 1
            state.active, state.generation = true, scene_generation
        end
        local request_id = behavior_arbiter.request_id(kind, scene_generation, context.tick.script_id, state.epoch)
        if arbiter.request_id ~= request_id then
            arbiter.request_id = request_id
            arbiter.granted = false
        end
        arbiter.want = true
        arbiter.want_generation = scene_generation
        if not arbiter.granted then return true, "waiting" end
    else
        state.active, state.generation = true, scene_generation
    end
    return true, run()
end

-- 自主门禁的默认激活条件（R1c/R1d）：controller_state 的 mode 与 kind 一致且不忙，
-- 且没有被 bot.behavior_retire 点名交接。事实缺失（旧镜像或主控未发布）时返回
-- false，保持保守禁用。
function M.autonomous_enabled(context, kind)
    if type(context) ~= "table" or not kinds[kind] then return false end
    local shared = context.shared
    if type(shared) ~= "table" or type(shared.read) ~= "function" then return false end
    local fact = shared.read("bot.controller_state")
    local controller = fact and fact.value
    if type(controller) ~= "table" or controller.busy == true or controller.mode ~= kind then
        return false
    end
    local retire = shared.read("bot.behavior_retire")
    if type(retire) == "table" and type(retire.value) == "table"
        and retire.value[kind] == context.tick.script_id then
        return false
    end
    return true
end

return M
