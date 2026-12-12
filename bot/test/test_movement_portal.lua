package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- 用原版地形上的同图门验证真实寻路、落点确认和任务内失败隔离。
local executor = require("lib.movement.executor")
local protocol = require("lib.agent.protocol")
local directive = require("lib.agent.hunt_order").TOPIC
local movement_graph = require("lib.movement.graph")
local terrain = require("lib.terrain")

local fixture = dofile("bot/test/fixtures/map_100000000.lua")
local portals = {
    {index = 26, name = "hp01", x = -377, y = 273, type = 10,
        target_map_id = 100000000, target_name = "hp01_1"},
    {index = 27, name = "hp01_1", x = 5801, y = 454, type = 10,
        target_map_id = 100000000, target_name = "hp01"},
}
local scene = {terrain = {status = "available", navigation = fixture.navigation, portals = portals}}
local graph = assert(movement_graph.build(scene.terrain, fixture.map_id))
assert(#graph.shortcuts == 2, "both records describe same-map travel")

local function forced_portal()
    local blocked = {["27:29"] = true, ["29:28"] = true, ["28:26"] = true}
    local list, reason = terrain.plan(graph, 27, 26, {blocked = blocked})
    assert(list, "portal plan unavailable: " .. tostring(reason))
    return list[1]
end

local edge = forced_portal()
assert(edge.kind == "portal" and edge.from == 27 and edge.to == 26,
    "blocked ordinary route should force the portal edge")
assert(edge.map_id == 100000000 and edge.activation == "up")

-- 用实际射手村地形与执行器，不封普通边：应按起终点成本选门，失败后仍能绕行。
local function route(hunt, x, goal_x)
    local c = {x = x or edge.x, y = edge.y, on_ground = true, hp = 100, max_hp = 100}
    local world = {ready = true, map_id = edge.map_id, scene_generation = 7, character = c}
    local task = {task_id = "move", executor = "movement", goal_kind = "point", hunt = hunt,
        x = goal_x or portals[1].x, y = portals[1].y, map_id = edge.map_id, scene_generation = 7,
        goal_id = "goal", request_id = "request", directive_topic = directive}
    local order = {version = 1, phase = "scout", movement_id = task.task_id, goal_id = task.goal_id,
        request_id = task.request_id, map_id = task.map_id, scene_generation = 7, x = task.x, y = task.y}
    local state, env = {}, {world = world, player = {}, ups = 0}
    function env.observe() return world end
    function env.scene() return scene end
    function env.movement() return {max_speed = 125, max_jump_height = 77} end
    function env.read(topic)
        if topic == protocol.task_topic("movement") then return {value = task} end
        if topic == protocol.control_topic("movement") then return {value = env.control} end
        if topic == directive then return {value = order} end
    end
    function env.publish(topic, value)
        if topic == protocol.state_topic("movement") then env.report = value end
    end
    function env.event(topic, value)
        if topic == "movement.interrupt" then env.interrupted = true end
        if topic == protocol.result_topic("movement") then env.result = value end
    end
    function env.player.move(direction, mode)
        env.direction = direction
        if direction == "up" then
            assert(mode == "protected")
            env.ups = env.ups + 1
        end
        return true
    end
    function env.player.stop(scope) assert(scope == "owned"); env.direction = nil end
    function env.step(now)
        env.now, env.report = now, nil
        assert(executor.step(state, env))
        return env.report
    end
    return env, c, order
end

-- 独立移动：长距离接近不缩短预算。上一拍刚按上，即使已站在最终目标也须先验门落点。
do
    local r, c = route(false, 3672, -277)
    assert(r.step(0).edge == "portal" and r.direction == "right")
    c.x = 5750
    assert(r.step(16.7).edge_phase == "align" and r.direction == "right")
    c.x = 5801
    assert(r.step(17.1).edge_phase == "settle")
    assert(r.step(17.3).edge_phase == "press" and r.direction == "up")
    c.x, c.y, c.hp = -277, 274, 90
    assert(r.step(17.4).edge_phase == "wait" and not r.direction)
    assert(r.step(17.5).edge_phase == "wait" and not r.result and not r.interrupted)
    c.x, c.on_ground = -377, false
    assert(r.step(17.6).edge_phase == "wait")
    c.on_ground = true
    assert(r.step(17.7).edge == "walk" and not r.result)
    c.x = -277
    r.step(17.8)
    assert(r.result.status == "arrived" and r.result.hp_loss == 10 and r.ups == 1)
end

-- 未触发时受伤仍能恢复。触发后暂停只放键等待；超时从按上起算，跨指令和普通 TTL 保持禁门。
do
    local r, c, order = route(true)
    r.step(0)
    c.hp = 95
    assert(r.step(0.2).edge_phase == "settle" and r.interrupted and r.ups == 0)
    assert(r.step(0.4).edge_phase == "press")
    c.hp, order.version, order.phase = 90, 2, "paused"
    assert(r.step(0.5).edge_phase == "wait" and not r.direction)
    assert(not r.step(1).can_redirect)
    local failed = r.step(3.41)
    assert(failed.blocked_edges == "portal:27:26" and r.ups == 1)
    assert(r.step(3.5).phase == "paused")
    order.version, order.phase = 3, "scout"
    local rerouted = r.step(70)
    assert(rerouted.edge == "jumpup" and rerouted.blocked_edges == "portal:27:26" and r.ups == 1)
end

-- 出口即另一扇门。首段实按后改道到下一扇门，重对齐不重置冷却。
do
    local r, c, order = route(true)
    r.step(0)
    assert(r.step(0.2).edge_phase == "press" and r.ups == 1)
    order.version, order.x, order.y = 2, 5801, 454
    assert(r.step(0.25).edge_phase == "wait" and not r.direction)
    c.x, c.y = -377, 274
    assert(r.step(0.35).can_redirect)
    assert(r.step(0.4).edge_phase == "settle")
    c.x = -350
    assert(r.step(0.8).edge_phase == "align" and r.ups == 1)
    c.x = -377
    r.step(0.9)
    assert(r.step(1.39).edge_phase == "settle" and r.ups == 1)
    assert(r.step(1.41).edge_phase == "press" and r.ups == 2)
    r.control = {action = "cancel", task_id = "move"}
    r.step(1.5)
    assert(r.result.status == "cancelled" and not r.direction)
end

do
    local r = route(false)
    r.step(0)
    r.step(0.2)
    r.world.scene_generation = 8
    r.step(0.3)
    assert(r.result.reason == "scene_changed" and not r.direction and r.ups == 1)
end

-- 静态入口不重叠，等待垂直槽时角色却滑进了旁边跨图门的触发范围。
do
    portals[3] = {index = 28, name = "out", x = 5831, y = 454, type = 2, target_map_id = 100000001}
    local r, c = route(false)
    function r.await_vertical() return r.now >= 0.3 end
    r.step(0)
    assert(r.step(0.2).edge_phase == "settle")
    c.x = 5811
    assert(r.step(0.3).reason == "portal_failed:portal_entrance_ambiguous" and r.ups == 0)
    portals[3] = nil
end

-- 同一平台的远端可经门到达。门失败后，即使平台对相同，也能改为普通行走。
do
    portals[1].x, portals[1].y = 3970, 454
    local near = route(false, 5801, 5740)
    assert(near.step(0).edge == "walk" and near.direction == "left")
    local r = route(false)
    assert(r.step(0).edge == "portal")
    r.step(0.2)
    r.step(0.3)
    assert(r.step(3.21).reason == "portal_failed:portal_timeout")
    assert(r.step(3.3).edge == "walk" and r.direction == "left" and r.ups == 1)
end

-- 入口位置从图中解析；只检查该方向，不能从另一端推断可以反向通过。
local function source()
    local changed = assert(movement_graph.build(scene.terrain, fixture.map_id))
    for _, candidate in ipairs(changed.shortcuts) do
        if candidate.name == "hp01" then return candidate end
    end
end
portals[1].x, portals[1].y = -376, 273
local moved = assert(source())
assert(moved.x == -376 and moved.from == 26)
portals[1].target_map_id = 100000001
assert(not source())
portals[1].target_map_id, portals[1].script = edge.map_id, "custom"
assert(not source())
portals[1].script, portals[1].y = nil, -10000
assert(not source())

print("movement M4 portal tests passed")
