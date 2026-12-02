package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T4.3 R1f：行为会话门禁只保留自主激活语义。goal 委派路径（旧 step 门禁）已随
-- R1d/R1e 迁移删除；本测试覆盖租约申请/撤销/重新激活、放键确认、无仲裁回退与
-- controller_state/retire 激活条件。
local gate = require("lib.behavior_session")

-- 自主激活门禁（R1c）：插件按 enabled 自行 want；撤销时放键并丢弃阶段，重新激活
-- 换新 epoch/request_id；grant 前不运行；无仲裁时直接运行。
local function autonomous_fixture()
    local events = {}
    local status = {control_released = true}
    local context = {tick = {script_id = "worker", session_status = function() return status end},
        game = {player = {stop = function(scope) assert(scope == "owned"); events[#events + 1] = "stop"; return true end}},
        state = {behavior_arbiter = {enabled = true, granted = false, want = false, epoch = 0}}}
    local state = {}
    local enabled, scene = true, 10
    local function step()
        return gate.autonomous(context, state, "idle", scene, enabled, function()
            events[#events + 1] = "run"
            return "ran"
        end, function() events[#events + 1] = "exit" end)
    end
    return context, state, events, step, function(v) enabled = v end,
        function(v) scene = v end, function(v) status = v end
end

do
    local ctx, state, events, step, set_enabled, set_scene, set_status = autonomous_fixture()
    local arbiter = ctx.state.behavior_arbiter
    -- 未授权：want 已置、等待、不运行。
    local active, reason = step()
    assert(active == true and reason == "waiting" and #events == 0)
    assert(arbiter.want == true and state.active == true and arbiter.request_id ~= nil)
    local first_request = arbiter.request_id
    assert(first_request:find("behavior:idle:10:worker:1", 1, true) ~= nil,
        "autonomous lease id must use kind/generation/session/epoch")
    -- grant 后运行。
    arbiter.granted = true
    assert(step() == true and events[#events] == "run")
    -- 撤销：放键 + exit；放键确认前保持 waiting_release，disabled 期间不再运行。
    set_enabled(false)
    active, reason = step()
    assert(active == false and reason == "revoked")
    assert(events[#events - 1] == "stop" and events[#events] == "exit")
    local count = #events
    set_status({control_released = false})
    active, reason = step()
    assert(active == false and reason == "waiting_release")
    set_status({control_released = true})
    assert(step() == false and #events == count)
    -- 重新激活：换新 epoch/request_id，再次等待授权。
    set_enabled(true)
    active, reason = step()
    assert(active == true and reason == "waiting")
    assert(state.epoch == 2 and arbiter.request_id ~= first_request,
        "re-activation must use a fresh lease id")
    -- 场景代次变化：撤销并在新代次重新申请。
    arbiter.granted = true
    assert(step() == true)
    local before_scene_change = arbiter.request_id
    set_scene(11)
    active, reason = step()
    assert(active == false and reason == "revoked")
    active, reason = step()
    assert(active == true and reason == "waiting" and arbiter.request_id ~= before_scene_change)
    -- scene_generation 未知：保持禁用。
    set_scene(nil)
    assert(step() == false)
end

-- 无仲裁回退：enabled 时直接运行，撤销仍放键并丢弃阶段。
do
    local ctx, _, events, step, set_enabled = autonomous_fixture()
    ctx.state.behavior_arbiter = nil
    assert(step() == true and events[#events] == "run")
    set_enabled(false)
    local active, reason = step()
    assert(active == false and reason == "revoked"
        and events[#events - 1] == "stop" and events[#events] == "exit")
end


-- 自主激活条件（R1f-2）：bot.command_state 的当前命令与 kind 一致，且
-- controller_state 不忙、retire 事实未点名。
do
    local facts = {}
    local ctx = {tick = {script_id = "worker"}, shared = {read = function(topic)
        local value = facts[topic]
        if value == nil then return nil end
        return {value = value}
    end}}
    assert(gate.autonomous_enabled(ctx, "hunt") == false,
        "missing command_state must disable autonomy")
    facts["bot.command_state"] = {kind = "hunt"}
    assert(gate.autonomous_enabled(ctx, "hunt") == false,
        "missing controller_state must keep autonomy disabled")
    facts["bot.controller_state"] = {busy = false, mode = "idle"}
    assert(gate.autonomous_enabled(ctx, "hunt") == true, "command kind drives activation, not mode")
    assert(gate.autonomous_enabled(ctx, "idle") == false, "command kind must match the behavior kind")
    facts["bot.controller_state"] = {busy = true, mode = "idle"}
    assert(gate.autonomous_enabled(ctx, "hunt") == false, "busy controller must disable autonomy")
    facts["bot.controller_state"] = {busy = false, mode = "idle"}
    facts["bot.behavior_retire"] = {hunt = "worker"}
    assert(gate.autonomous_enabled(ctx, "hunt") == false, "retire fact must disable autonomy")
    facts["bot.behavior_retire"] = {hunt = "other"}
    assert(gate.autonomous_enabled(ctx, "hunt") == true)
end

-- 主控接线：持久命令事实与变化审计由 main 发布。
do
    local file = assert(io.open("bot/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find('"bot.command_state"', 1, true) ~= nil,
        "main must publish the persistent command state fact")
    assert(source:find('"command/state"', 1, true) ~= nil,
        "main must audit command state changes")
end

print("behavior_session: authorization and release ok")
