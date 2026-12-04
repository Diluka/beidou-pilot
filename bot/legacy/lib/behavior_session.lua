-- 自主激活门禁（T4.3 R1c/R1f）：调用方按共享事实自行决定 want；本模块只维护
-- 租约状态与放键确认，不读 goal 委派。撤销时调用方负责丢弃自己的阶段。
local behavior_arbiter = require("legacy.lib.behavior_arbiter")
local M = {}
local kinds = {hunt = true, follow = true, navigate = true, idle = true}

-- 自主激活门禁（T4.3 R1c）：插件按共享事实自行决定是否 want，不再等待主控
-- goal 委派。enabled=false 时撤回租约、放键并 exit() 丢弃阶段，enabled=true 时
-- 用每次重新激活递增的 epoch 生成 request_id，收到 decision.grant 的下一 tick 才
-- 运行 run()。scene_generation 变化按撤销处理；重新激活时使用新 generation。
-- 无事件总线或 behavior_arbiter=0 时回退为直接运行。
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
            state.arbiter_epoch = arbiter.epoch
        elseif arbiter.epoch ~= state.arbiter_epoch then
            -- 授权等待超时的恢复由 behavior_arbiter 递增 epoch 并交回旧 id；门禁
            -- 这里同步换新 request_id，避免拿刚撤回的同名租约继续续期。
            state.arbiter_epoch = arbiter.epoch
            state.epoch = (state.epoch or 0) + 1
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

-- 自主门禁的默认激活条件（R1f-2）：bot.command_state 的当前行为命令与 kind
-- 一致，且 controller_state 不忙、没有被 bot.behavior_retire 点名交接。事实
-- 缺失（旧镜像或主控未发布）时返回 false，保持保守禁用。
function M.autonomous_enabled(context, kind)
    if type(context) ~= "table" or not kinds[kind] then return false end
    local shared = context.shared
    if type(shared) ~= "table" or type(shared.read) ~= "function" then return false end
    local command_fact = shared.read("bot.command_state")
    local command = command_fact and command_fact.value
    if type(command) ~= "table" or command.kind ~= kind then return false end
    local controller_fact = shared.read("bot.controller_state")
    local controller = controller_fact and controller_fact.value
    if type(controller) ~= "table" or controller.busy == true then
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
