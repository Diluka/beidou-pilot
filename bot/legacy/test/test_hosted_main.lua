package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- R5 托管化主控契约：主控只以插件主机托管形态运行。
--   1. 业务会话身份只从 bot.sessions 事实读取，CLI 旧注入字段不再回退；
--   2. idle/hunt/follow 会话缺席的窗口只做安全停手/放键，不接替行为执行；
--   3. 旧 Runtime 无插件会话 API 时只记录一次事件并保持停手；
--   4. 常驻投影保留 none/idle，world 观察投影继续上报平台访问。
local io_module = require("lib.io")
local hunt_module = require("legacy.lib.hunt")
local hosted = dofile("bot/legacy/test/fixtures/hosted.lua")
local fixture = dofile("bot/test/fixtures/synthetic.lua")
local old_poll, old_publish, old_event = io_module.poll, io_module.publish, io_module.event
local old_observe_visit = hunt_module.observe_visit
local events, moves, visits = {}, {}, {}
io_module.poll = function() return {} end
io_module.publish = function() return true end
io_module.event = function(_, kind, data) events[#events + 1] = {kind = kind, data = data}; return true end
hunt_module.observe_visit = function(_, _, platform, reason)
    visits[#visits + 1] = {platform = platform, reason = reason}
end

local function count(kind)
    local total = 0
    for _, event in ipairs(events) do if event.kind == kind then total = total + 1 end end
    return total
end

local function count_move(name)
    local total = 0
    for _, value in ipairs(moves) do if value == name then total = total + 1 end end
    return total
end

local function player()
    return {
        status = function() return {slots = {item = {}}, held = {}} end,
        move = function(direction) moves[#moves + 1] = direction or "stop"; return true end,
        skill = function() moves[#moves + 1] = "skill"; return true end,
        pickup = function() moves[#moves + 1] = "pickup"; return true end,
        use_item = function(item) moves[#moves + 1] = item and "item" or "item_stop"; return true end,
        jump = function(held) moves[#moves + 1] = held == false and "jump_stop" or "jump"; return true end,
        stop = function() moves[#moves + 1] = "player_stop"; return true end,
        revive = function() return true end,
    }
end

local function context(kind)
    local actor = player()
    return {
        tick = {time = 1, index = 1, script_id = "hosted-controller"},
        state = {bot_root = "/hosted", started_at = 0, last_poll = 1,
            bot = {behavior_kind = kind or "idle", player = actor,
                config = {metrics_enabled = 0, memory_enabled = 0,
                    resident_equipment_enabled = 0, resident_ap_enabled = 0, resident_sp_enabled = 0}}},
        scene = {terrain = {status = "available", navigation = fixture.navigation}},
        game = {
            player = actor,
            character = {id = 7, x = 20, y = 100, on_ground = true, action_idle = true,
                hp = 100, max_hp = 100, mp = 100, max_mp = 100},
            world = {ready = true, map_id = fixture.map_id, scene_generation = 1},
            scene = {players = {}, monsters = {}, drops = {}},
            inventory = {status = "ok", checksums_valid = true, items = {}},
        },
    }
end

local ALL_SESSIONS = {idle = "idle-session", navigate = "navigate-session", follow = "follow-session",
    hunt = "hunt-session", survival = "survival-session", equipment = "equipment-session",
    ap = "ap-session", sp = "sp-session"}

local main_file = assert(io.open("bot/legacy/main.lua", "r"))
local main = assert(load(main_file:read("*a") .. "\nreturn main", "@bot/legacy/main.lua"))()
main_file:close()

-- 1) 会话事实齐全：行为窗口交给会话，主控不替它放键，也不做常驻模块。
-- 同时挂载空事件总线骨架，确认托管形态下主控照常消费事件总线。
do
    local ctx = context("idle")
    local bus = hosted.bus()
    hosted.install(ctx, {sessions = ALL_SESSIONS, events = bus})
    moves, events = {}, {}
    main(ctx)
    assert(count_move("player_stop") == 0, "running idle session must own its key window")
    assert(ctx.state.bot.resident.module == "none" and ctx.state.bot.resident.status == "idle",
        "hosted runtime must not run the legacy resident scheduler")
    assert(bus.polls == 1, "arbiter must poll the shared event bus once per tick")
end

-- 2) 会话缺席：主控只做安全停手/放键，不接替行为执行。
for _, kind in ipairs({"idle", "hunt", "follow"}) do
    local ctx = context(kind)
    hosted.install(ctx, {sessions = {}})
    moves, events = {}, {}
    main(ctx)
    assert(count_move("player_stop") >= 1, kind .. " window without a session must release owned input")
end

-- 3) CLI 旧注入字段不再作为回退：注入字段但无 bot.sessions 事实仍然停手。
do
    local ctx = context("idle")
    hosted.install(ctx, {sessions = {}})
    ctx.behavior_sessions = {idle = "legacy-idle", hunt = "legacy-hunt", follow = "legacy-follow"}
    ctx.growth_sessions = {equipment = "legacy-equipment", ap = "legacy-ap", sp = "legacy-sp"}
    ctx.survival_session_id = "legacy-survival"
    moves, events = {}, {}
    main(ctx)
    assert(count_move("player_stop") >= 1,
        "legacy injected session ids must not restore the single-session fallback")
end

-- 4) bot.sessions 事实里的会话状态决定窗口：运行中不正停手，已结束再停手。
do
    local ctx = context("idle")
    hosted.install(ctx, {sessions = ALL_SESSIONS,
        status = {["idle-session"] = {status = "running", control_released = true}}})
    moves, events = {}, {}
    main(ctx)
    assert(count_move("player_stop") == 0, "running session window must not be stopped by main")
    ctx.tick.time, ctx.tick.index = 2, 2
    ctx.tick.session_status = function(id)
        if id == "idle-session" then return {status = "done", control_released = true} end
        return {status = "running", control_released = true}
    end
    main(ctx)
    assert(count_move("player_stop") >= 1, "ended session window must release owned input")
end

-- 5) 旧 Runtime（无插件会话 API）：记录一次可诊断事件并保持停手。
do
    local ctx = context("idle")
    hosted.install(ctx, {sessions = {}, plugins = false})
    events = {}
    main(ctx)
    ctx.tick.time, ctx.tick.index = 2, 2
    main(ctx)
    assert(count("plugin_host/unavailable") == 1, "missing plugins API must be reported exactly once")
    assert(count_move("player_stop") >= 1, "missing plugins API must keep the controller hands-off")
end

-- 6) world 观察投影继续上报平台访问（死亡/撤退/模式切换原因）。
do
    local ctx = context("hunt")
    hosted.install(ctx, {sessions = ALL_SESSIONS})
    moves, events = {}, {}
    ctx.state.hunt_visit = {}
    ctx.state.last_poll = nil
    main(ctx)
    assert(visits[1] and visits[1].platform ~= nil and visits[1].reason == nil,
        "standing platform must be reported to the visit observer")
    ctx.state.supply_retreat = {reason = "low"}
    ctx.state.last_poll = nil
    ctx.tick.time, ctx.tick.index = 2, 2
    main(ctx)
    assert(visits[#visits].reason == "retreat", "active supply retreat must close the visit")
    ctx.state.supply_retreat = nil
    ctx.state.bot.behavior_kind = "idle"
    ctx.state.hunt_visit = {}
    ctx.state.last_poll = nil
    ctx.tick.time, ctx.tick.index = 3, 3
    main(ctx)
    assert(visits[#visits].reason == "mode_changed", "leaving hunt must close the visit")
    ctx.state.bot.behavior_kind, ctx.game.character.hp = "hunt", 0
    ctx.state.hunt_visit = {}
    ctx.state.last_poll = nil
    ctx.tick.time, ctx.tick.index = 4, 4
    main(ctx)
    assert(visits[#visits].reason == "death", "death must close an active visit")
end

hunt_module.observe_visit = old_observe_visit
io_module.poll, io_module.publish, io_module.event = old_poll, old_publish, old_event
print("hosted controller contract ok")
