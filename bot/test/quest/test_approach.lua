package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local terrain = require("lib.terrain")
local io_module = require("lib.io")
local fixture = dofile("bot/test/fixtures/map_102000003.lua")
local graph = assert(terrain.build(fixture.navigation))
local entrance_x, entrance_y, npc_x, npc_y = 97, 199, -295, 20
local entrance_platform = assert(terrain.platform_at(graph, entrance_x, entrance_y, 20))
local npc_platform = assert(terrain.platform_at(graph, npc_x, npc_y, 20))
assert(entrance_platform == 1 and npc_platform == 19)
assert(not terrain.plan(graph, entrance_platform, npc_platform,
    {speed=125,max_jump_height=77.00625,drop_policy="conservative"}),
    "the exact NPC floor is not needed to satisfy the talk admission radius")

local target_id, object_id = 1022000, 1002
local original_target, original_approach = package.loaded["lib.target"], package.loaded["lib.quest.npc_approach"]
package.loaded["lib.target"], package.loaded["lib.quest.npc_approach"] = nil, nil
local script = assert(io.open("bot/quest/approach.lua"))
local source = script:read("*a")
assert(source:find("-- @tick.budget_ms 250", 1, true))
local tick = assert(load(source .. "\nreturn main"))()
script:close()
local original_event, original_open = io_module.event, io.open
local events, inputs
io_module.event = function(_, kind, data) events[#events+1] = {kind=kind,data=data}; return true end
local map_id = fixture.map_id
io.open = function(path, ...)
    if path ~= "/work/bot/quest_target.conf" then return original_open(path, ...) end
    local lines, index = {"map_id=" .. map_id, "npc_id=" .. target_id}, 0
    return {lines=function() return function() index=index+1; return lines[index] end end, close=function() end}
end
local function context(navigation, x, y, tx, ty)
    events, inputs = {}, {}
    return {
        state={}, tick={time=0,index=1},
        scene={instance_id="fixture",terrain={status="available",navigation=navigation}},
        game={world={ready=true,map_id=map_id,scene_generation=1},
            dialog={script_dialog_open=false,focused_talk_dialog_open=false,registered_talk_dialog_open=false,
                registered_talk_count=0},
            character={x=x,y=y,on_ground=true,movement={max_speed=125,max_jump_height=77.00625}},
            scene={npcs={{object_id=object_id,template_id=target_id,x=tx,y=ty}}},
            player={stop=function() inputs[#inputs+1]="stop" end,
                move=function(dir) inputs[#inputs+1]=dir or "release"; return true end}},
    }
end
local ctx = context(fixture.navigation, entrance_x, entrance_y, entrance_x + 200, entrance_y)
assert(tick(ctx) == "done" and #inputs == 1 and inputs[1] == "stop", "到达 200px 范围后直接交接")
ctx = context(fixture.navigation, entrance_x, entrance_y, entrance_x, entrance_y)
ctx.game.scene.npcs[2] = {object_id=object_id + 1, template_id=target_id, x=entrance_x, y=entrance_y}
assert(select(2, tick(ctx)) == "npc_identity_not_unique", "同模板多个对象不能判定已到达")
ctx = context(fixture.navigation, entrance_x, entrance_y, entrance_x, entrance_y)
ctx.game.character.on_ground = false
assert(tick(ctx) ~= "done", "未落地时不得交接")
ctx = context(fixture.navigation, entrance_x, entrance_y, npc_x, npc_y)
assert(tick(ctx) == nil and inputs[#inputs] == "left",
    "quest approach must walk on the entrance floor rather than wait for a route to the NPC's raised floor")
local event = events[#events]
assert(event.kind == "target/plan" and event.data.from == entrance_platform and event.data.to == entrance_platform)
assert(math.abs(event.data.target_x - npc_x) < 10 and event.data.target_y > 190)
assert(#event.data.edges == 1 and event.data.edges[1].kind == "walk")
ctx.tick.time,ctx.tick.index = .1,2
ctx.game.character.x,ctx.game.character.y = -175,192
assert(tick(ctx) == nil and inputs[#inputs] == "left" and #events == 1,
    "the next tick reuses the selected standing point and continues outside native range")
ctx.game.character.x,ctx.game.character.y = -250,195
assert(tick(ctx) == "done" and inputs[#inputs] == "stop", "actual in-range landing must stop the movement")

ctx = context(fixture.navigation, entrance_x, entrance_y, npc_x, npc_y)
assert(tick(ctx) == nil and inputs[#inputs] == "left")
ctx.game.scene.npcs = {}
local status, reason = tick(ctx)
assert(status == "failed" and reason == "target_disappeared" and inputs[#inputs] == "stop")
ctx = context(fixture.navigation, entrance_x, entrance_y, npc_x, npc_y)
assert(tick(ctx) == nil and inputs[#inputs] == "left")
ctx.game.scene.npcs[1].object_id = object_id + 1
status, reason = tick(ctx)
assert(status == "failed" and reason == "npc_identity_changed" and inputs[#inputs] == "stop")

local talk = {dialog_open=true,npc_id=target_id,script_dialog_open=true,
    focused_talk_dialog_open=true,registered_talk_dialog_open=true,registered_talk_count=1}
ctx = context(fixture.navigation, 305, entrance_y, npc_x, npc_y)
assert(tick(ctx) == nil and inputs[#inputs] == "left")
ctx.game.character.x, ctx.game.character.y = 68, 197
ctx.game.dialog = talk
status, reason = tick(ctx)
assert(status == "done" and reason == "target_dialog_opened" and inputs[#inputs] == "stop",
    "a newly opened precise target talk is a handoff, even before ordinary walking range")
ctx = context(fixture.navigation, entrance_x, entrance_y, npc_x, npc_y)
ctx.game.dialog = talk
status, reason = tick(ctx)
assert(status == "failed" and reason == "dialog_blocks_quest_approach" and #inputs == 1 and inputs[1] == "stop",
    "do not claim a dialog that was already open before movement")
ctx = context(fixture.navigation, entrance_x, entrance_y, npc_x, npc_y)
assert(tick(ctx) == nil and inputs[#inputs] == "left")
ctx.scene.instance_id, ctx.game.dialog = "different-instance", talk
status, reason = tick(ctx)
assert(status == "failed" and reason == "scene_changed" and inputs[#inputs] == "stop")
ctx = context(fixture.navigation, entrance_x, entrance_y, npc_x, npc_y)
assert(tick(ctx) == nil and inputs[#inputs] == "left")
ctx.game.dialog = {dialog_open=true,npc_id=1022001,
    focused_talk_dialog_open=true,registered_talk_dialog_open=true,registered_talk_count=1}
status, reason = tick(ctx)
assert(status == "failed" and reason == "dialog_blocks_quest_approach" and inputs[#inputs] == "stop")
ctx = context(fixture.navigation, entrance_x, entrance_y, npc_x, npc_y)
ctx.game.dialog = {}
status, reason = tick(ctx)
assert(status == "failed" and reason == "dialog_state_unavailable" and inputs[#inputs] == "stop")

-- Another map with no usable point on the starting floor; the reachable shelf
-- is within native range while the NPC's own floor is a separate island.
map_id = 90042
local function platform(index,left,right,y)
    return {index=index,left=left,right=right,segments={left,right,y,y},open_left=true,open_right=true}
end
local nav = {model=fixture.navigation.model,terrain_left=0,terrain_right=380,
    platforms={platform(1,0,200,235),platform(2,120,270,180),platform(3,340,380,25)},
    walls={},ropes={},candidates={walk={},step={},drop={},jumpup={1,2,163,163,55},rope={}}}
ctx = context(nav, 30, 235, 360, 25)
ctx.game.character.movement.max_jump_height = 77.00625
ctx.game.player.jump = function() return true end
assert(tick(ctx) == nil and events[1].kind == "target/plan")
assert(events[1].data.to == 2 and events[1].data.edges[1].to == 2,
    "select the reachable floor within the circle instead of the disconnected NPC floor")

local shelf = terrain.approach_points(assert(terrain.build(nav)), 360, 25, 200, 12)[2]
for _, x in ipairs({shelf.x - 12, shelf.x + 12}) do
    assert(x >= 120 and x <= 270 and (x - 360)^2 + (shelf.y - 25)^2 <= 200^2,
        "the entire final walk band must be supported and within range")
end
nav.platforms[2] = platform(2, 250, 270, 180)
ctx = context(nav, 30, 235, 360, 25)
status, reason = tick(ctx)
assert(status == "failed" and reason == "no_path" and inputs[#inputs] == "stop",
    "a shelf narrower than the walk tolerance cannot be treated as a reachable interaction point")

io_module.event, io.open = original_event, original_open
package.loaded["lib.target"], package.loaded["lib.quest.npc_approach"] = original_target, original_approach
print("quest approach range-target planning tests passed")
