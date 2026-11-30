local previous_terrain = package.loaded["lib.terrain"]
local previous_move = package.loaded["lib.move"]

local graph = {
    model = {stand_height = 14},
    platforms = {
        [1] = {
            left = -152,
            right = 665,
            segments = {
                -152, -36, 166, 166,
                -36, 63, 166, 166,
                63, 152, 166, 166,
                152, 335, 166, 156,
                335, 665, 156, 113,
            },
        },
        [12] = {left = -153, right = 301, segments = {-153, 301, 40, -248}},
    },
}
local platform_override
local step_mode = "downjump"
package.loaded["lib.terrain"] = {
    build = function() return graph end,
    platform_at = function(_, x, y)
        if x == -2 and y == 164 then return 1 end
        if platform_override ~= nil then return platform_override end
        return y >= 100 and 1 or 12
    end,
    plan = function()
        return {{kind = "downjump", from = 12, to = 1, x = -14, destination = -14, rise = 94}}
    end,
}
package.loaded["lib.move"] = {
    new = function() return {} end,
    set_path = function(mover, edges)
        mover.edges, mover.index = edges, 1
        return true
    end,
    step = function(_, context)
        if step_mode == "downjump" then return "failed", "downjump_unavailable" end
        if step_mode == "running_walk" then
            context.game.player.move("left")
            return "running"
        end
        return "done"
    end,
}

local file = assert(io.open("cli/beidou_pilot/lua/scheduled_ship_guard.lua", "r"))
local source = file:read("*a")
file:close()
local chunk, load_error = load(source .. "\nreturn main\n", "scheduled_ship_guard_test")
assert(chunk, load_error)
local guard = chunk()

local function make_context()
    local moves = {}
    local slots = {x = nil, y = nil, jump = false}
    return {
        options = {
            instance_id = "test-instance",
            character_id = 7,
            waiting_map = 101000301,
            deck_map = 200090010,
            cabin_map = 200090011,
            target_map = 200000100,
            portal_name = "in00",
            portal_target_name = "st01",
            portal_x = -2,
            portal_y = 164,
            balrog_id = 8150000,
        },
        scene = {
            instance_id = "test-instance",
            map_id = 200090010,
            scene_generation = 4,
            terrain = {
                status = "available",
                navigation = {},
                portals = {{
                    index = 4,
                    name = "in00",
                    x = -2,
                    y = 164,
                    type = 1,
                    target_map_id = 200090011,
                    target_name = "st01",
                }},
            },
        },
        game = {
            character = {
                id = 7,
                x = -14,
                y = -50,
                on_ground = true,
                physics = {on_ground = true, velocity = {x = 0, y = 0}},
                movement = {max_speed = 125, max_jump_height = 77},
            },
            scene = {monsters = {}},
            player = {
                move = function(direction, axis)
                    moves[#moves + 1] = direction == nil and "neutral" or direction
                    if direction == nil then
                        if axis == nil or axis == "x" then slots.x = nil end
                        if axis == nil or axis == "y" then slots.y = nil end
                    elseif direction == "left" or direction == "right" then
                        slots.x = direction
                    else
                        assert(direction == "up" or direction == "down")
                        slots.y = direction
                    end
                    return true
                end,
                jump = function(pressed)
                    slots.jump = pressed
                    return true
                end,
                stop = function()
                    slots.x, slots.y, slots.jump = nil, nil, false
                    moves[#moves + 1] = "stop"
                    return true
                end,
            },
        },
        state = {},
        tick = {time = 1},
        moves = moves,
        slots = slots,
    }
end

local function assert_error(context, reason)
    local ok, err = pcall(guard, context)
    assert(not ok and tostring(err):find(reason, 1, true), tostring(err))
    assert(context.moves[#context.moves] == "stop")
end

local function start_fallback(context)
    platform_override = nil
    step_mode = "downjump"
    assert(guard(context) == nil)
    assert(context.state.edge_fallback == true)
    assert(context.state.edge_fallback_started == context.tick.time)
    assert(context.moves[#context.moves] == "stop")
end

local context = make_context()
start_fallback(context)
context.tick.time = 2
assert(guard(context) == nil)
assert(context.moves[#context.moves] == "right")
assert(context.slots.x == "right" and context.slots.y == nil and not context.slots.jump)
context.game.character.x = 306
context.game.character.y = -200
context.game.character.on_ground = false
context.game.character.physics.on_ground = false
context.tick.time = 3
assert(guard(context) == nil)
assert(context.moves[#context.moves] == "neutral")
assert(context.slots.x == nil and context.slots.y == nil)
context.game.character.y = 156
context.game.character.on_ground = true
context.game.character.physics.on_ground = true
context.tick.time = 4
assert(guard(context) == nil)
assert(context.state.edge_fallback == nil)
assert(context.moves[#context.moves] == "stop")
step_mode = "done"
context.tick.time = 5
assert(guard(context) == nil)
assert(context.state.portal_phase == "align")
context.game.character.x = 10
context.game.character.y = 164
context.game.character.physics.velocity.x = -43
context.tick.time = 6
assert(guard(context) == nil)
assert(context.moves[#context.moves] == "left")
context.game.character.x = 0
context.tick.time = 6.1
assert(guard(context) == nil)
assert(context.moves[#context.moves] == "neutral")
assert(context.slots.x == nil and context.slots.y == nil)
context.game.character.physics.velocity.x = 0
context.tick.time = 6.2
assert(guard(context) == nil)
assert(context.moves[#context.moves] == "stop")
context.tick.time = 6.5
assert(guard(context) == nil)
assert(context.moves[#context.moves] == "up")
assert(context.slots.x == nil and context.slots.y == "up" and not context.slots.jump)
assert(context.state.portal_phase == "release")
context.tick.time = 6.55
assert(guard(context) == nil)
assert(context.slots.y == "up")
context.tick.time = 6.7
assert(guard(context) == nil)
assert(context.state.portal_phase == "waiting")
assert(context.slots.x == nil and context.slots.y == nil and not context.slots.jump)

context = make_context()
start_fallback(context)
context.game.character.x = nil
context.tick.time = 2
assert_error(context, "ship_cabin_edge_fallback_position_unknown")

context = make_context()
start_fallback(context)
platform_override = 9
context.game.character.x = 0
context.game.character.y = 0
context.tick.time = 2
assert_error(context, "ship_cabin_edge_fallback_landing")
platform_override = nil

context = make_context()
start_fallback(context)
context.tick.time = 10
assert_error(context, "ship_cabin_edge_fallback_timeout")

context = make_context()
start_fallback(context)
context.game.scene.monsters = {{template_id = 8150000}}
context.tick.time = 2
assert_error(context, "ship_balrog_present")

context = make_context()
graph.platforms[12].right = 300
assert_error(context, "downjump_unavailable")
assert(context.state.edge_fallback == nil)
graph.platforms[12].right = 301

context = make_context()
graph.platforms[1].segments[13] = 151
assert_error(context, "downjump_unavailable")
assert(context.state.edge_fallback == nil)
graph.platforms[1].segments[13] = 152

context = make_context()
start_fallback(context)
context.game.character.x = 306
context.game.character.y = 156
context.tick.time = 2
assert(guard(context) == nil)
step_mode = "running_walk"
context.tick.time = 3
assert(guard(context) == nil)
assert(context.moves[#context.moves] == "left")
context.game.character.x = nil
context.tick.time = 4
assert_error(context, "ship_cabin_walk_observation_unknown")

context = make_context()
context.state = {
    generation = 4,
    graph = graph,
    portal_phase = "align",
    portal_started = 1,
}
context.scene.terrain.portals[1].target_name = "wrong"
context.tick.time = 2
assert_error(context, "ship_cabin_portal_mismatch")

context = make_context()
context.state = {
    generation = 4,
    graph = graph,
    mover = {},
    portal_phase = "align",
    portal_started = 1,
}
context.scene.scene_generation = 5
context.tick.time = 2
step_mode = "downjump"
assert(guard(context) == nil)
assert(context.state.portal_phase == nil)
assert(context.state.edge_fallback == true)
for _, action in ipairs(context.moves) do
    assert(action ~= "up")
end

package.loaded["lib.terrain"] = previous_terrain
package.loaded["lib.move"] = previous_move
