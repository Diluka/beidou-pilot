package.path = "bot/?.lua;" .. package.path
local fixture = dofile("bot/test/fixtures/synthetic.lua")
local field = require("legacy.lib.field_resident")
-- T4.3 R1f：field resident 已删除 goal 委派路径，只保留自主激活/入口交接；
-- 目标由调用方通过 request 注入，不再读取 bot.primary_goal。
do
    local file = assert(io.open("bot/legacy/lib/field_resident.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find('read("bot.primary_goal")', 1, true) == nil,
        "field resident must not read the goal delegation fact")
    assert(source:find("gate.step", 1, true) == nil,
        "field resident must not use the goal gate")
end


-- 自主激活：controller_state 决定是否运行，retire 时以 done 交接；主控不再委派 hunt。
do
    local controller = {busy = false}
    local command = {kind = "hunt"}
    local retire
    local runs, projections = 0, 0
    local ctx2 = {state = {}, tick = {time = 1, script_id = "autohunter", session_status = function()
        return {control_released = true}
    end}, shared = {read = function(topic)
        if topic == "bot.controller_state" then return {value = controller} end
        if topic == "bot.command_state" then return {value = command} end
        if topic == "bot.behavior_retire" then return retire and {value = retire} end
    end, publish = function(topic, value)
        assert(topic == "bot.field.hunt" and value.generation == nil)
        projections = projections + 1
    end}, game = {world = {ready = true, map_id = fixture.map_id, scene_generation = 3},
        character = {id = 7, hp = 30, x = 20, y = 100}, player = {stop = function() return true end}},
        scene = {terrain = {status = "available", navigation = fixture.navigation}}}
    local auto_step = function(frame) assert(frame.state ~= ctx2.state); runs = runs + 1 end
    assert(field.autonomous_entry(ctx2, "hunt", auto_step) == true and runs == 1 and projections == 1)
    controller.busy = true
    assert(not field.autonomous_entry(ctx2, "hunt", auto_step) and projections == 1)
    controller.busy = false
    retire = {hunt = "autohunter"}
    local active, status = field.autonomous_entry(ctx2, "hunt", auto_step)
    assert(active == "done" and status == "supply_handoff" and not ctx2.state.field_phase)
end

-- 自主请求参数（R1e）：follow 的 target 由插件从 controller_state 取得后注入
-- 行为阶段，跟随逻辑才能在 frame.state.bot.target 上解析 owner。
do
    local follow_projections = 0
    local ctx3 = {state = {}, tick = {time = 1, script_id = "autofollow", session_status = function()
        return {control_released = true}
    end}, shared = {read = function() return nil end, publish = function(topic, value)
        assert(topic == "bot.field.follow" and value.generation == nil)
        follow_projections = follow_projections + 1
    end}, game = {world = {ready = true, map_id = fixture.map_id, scene_generation = 3},
        character = {id = 7, hp = 30, x = 20, y = 100}, player = {stop = function() return true end}},
        scene = {terrain = {status = "available", navigation = fixture.navigation}}}
    local observed
    local follow_step = function(frame) observed = frame.state.bot.target end
    assert(field.autonomous_main(ctx3, "follow", follow_step, nil, true, {target = "Alice"})
        and observed == "Alice" and follow_projections == 1,
        "autonomous request target must reach the behavior phase")
end

do
    local file = assert(io.open("bot/legacy/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find("bot.field.hunt", 1, true) ~= nil,
        "main must read the autonomous hunt projection")
    assert(source:find("delegate_hunt", 1, true) == nil, "main must not delegate hunt goals")
    assert(source:find('"bot.controller_state"', 1, true) ~= nil,
        "main must publish the controller state fact")
    assert(source:find("follow_quiesced", 1, true) ~= nil,
        "main must wait for autonomous follow to release")
    assert(source:find("field_authorized", 1, true) == nil,
        "follow must no longer keep goal delegation")
    assert(source:find("delegate_follow", 1, true) == nil,
        "main must not delegate follow goals")
    assert(source:find('"bot.field.follow"', 1, true) ~= nil,
        "main must read the autonomous follow projection")
end

print("field resident contract ok")
