package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- Exercise main with the real world, resident and sustain pipeline. Dynamic
-- controllers are spies so the test checks arbitration rather than pathfinding.
local calls, action, item_action, held = {}, "combat", nil, {}
local function record(name, value)
    calls[#calls + 1] = {name = name, value = value}
    return true
end
local saved_game = game
local player = {
    status = function() return {held = held, slots = {item = {input_action = item_action}}} end,
    use_item = function(id) return record("item", id) end,
    move = function(direction) return record("move", direction) end,
    jump = function(held) return record("jump", held) end,
    skill = function(id) return record("skill", id) end,
    pickup = function(held) return record("pickup", held) end,
    stop = function() return record("stop") end,
    revive = function() return record("revive") end,
}
game = {player = player}
local fake = {
    ["lib.io"] = {event = function() return true end, publish = function() return true end,
        poll = function() return {} end},
    ["lib.terrain"] = {platform_at = function() return 1 end},
    ["lib.follow_crossmap"] = {step = function() return false end},
    ["lib.supply"] = {current = function() return {status = "not_configured", reason = "not_configured"} end},
    ["lib.combat"] = {
        select = function() if action == "combat" then return {} end end,
        step = function(ctx) ctx.game.player.skill(123); return "running" end,
    },
    ["lib.loot"] = {
        select = function() if action == "loot" then return {} end end,
        step = function(ctx) ctx.game.player.pickup(true); return "running" end,
    },
    ["lib.hunt"] = {step = function(ctx) ctx.game.player.move("right"); return "running" end,
        observe_visit = function() end},
}
local env = setmetatable({}, {__index = _G})
env.require = function(name)
    if name == "lib.hunt_phase" then return assert(loadfile("bot/lib/hunt_phase.lua", "t", env))() end
    return fake[name] or require(name)
end
local file = assert(io.open("bot/main.lua"))
local tick = assert(load(file:read("*a") .. "\nreturn main", "bot/main.lua", "t", env))()
file:close()
local function context()
    return {
        tick = {time = 1, index = 1},
        state = {bot_root = "/potion-test", started_at = 0, last_poll = 1,
            bot = { behavior_kind = "hunt", player = player, config = {metrics_enabled = 0,
                resident_equipment_enabled = 0, resident_ap_enabled = 0, resident_sp_enabled = 0}},
            sustain = {config = {hp_item = 2000000, mp_item = 2000001}},
            graph = {}, graph_generation = 1, mover = {}},
        scene = {terrain = {status = "available", navigation = {model = {stand_height = 5}}}},
        game = {player = player, world = {ready = true, map_id = 1, scene_generation = 1},
            character = {x = 1, y = 2, hp = 50, max_hp = 100, mp = 100, max_mp = 100,
                on_ground = true},
            scene = {players = {}, monsters = {}, drops = {}},
            inventory = {status = "ok", items = {{item_id = 2000000, quantity = 10},
                {item_id = 2000001, quantity = 10}}}},
    }
end
local function seen(name, value)
    for _, call in ipairs(calls) do
        if call.name == name and call.value == value then return true end
    end
    return false
end
for _, kind in ipairs({"combat", "loot", "patrol"}) do
    action, calls = kind, {}
    local ctx = context()
    tick(ctx)
    assert(seen("item", 2000000), "resident must submit the HP potion")
    assert(not seen("item", nil), "main must preserve the potion item slot")
    local name, value = kind == "combat" and "skill" or kind == "loot" and "pickup" or "move",
        kind == "combat" and 123 or kind == "loot" and true or "right"
    assert(seen(name, value), kind .. " must continue on the potion tick")
end
calls = {}; action = "combat"
local mp = context()
mp.game.character.hp, mp.game.character.mp = 100, 10
tick(mp)
assert(seen("item", 2000001) and seen("skill", 123) and not seen("item", nil),
    "MP potion must coexist with attack without clearing item")
calls, item_action = {}, "use_item"
local split = context()
split.survival_session_id = "sidecar-session"
tick(split)
for _, call in ipairs(calls) do assert(call.name ~= "item", "split main must not submit or clear potions") end
assert(seen("skill", 123), "dynamic combat must continue while the sidecar owns the item slot")
item_action, calls = nil, {}
local missing = context()
missing.game.character.max_mp = nil
tick(missing)
assert(seen("move", nil) and seen("skill", nil) and seen("pickup", false),
    "incomplete observation must release dynamic inputs")
assert(not seen("skill", 123), "incomplete observation must block combat")
calls = {}
local dead = context()
dead.game.character.hp = 0
tick(dead)
assert(seen("stop", nil) and mode_of(dead.state.bot) == "dead", "death must stop the player")
assert(not seen("skill", 123), "death must block combat")
game = saved_game
print("bot potion concurrency tests ok")
