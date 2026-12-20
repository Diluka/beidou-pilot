package.path = "bot/?.lua;" .. package.path
local field = require("lib.hunt.battlefield")
local mailbox = require("lib.io")
local root = assert(arg[1])
local graph = {model = {stand_height = 8}, platforms = {}}
for _, y in ipairs({10, 30}) do
    table.insert(graph.platforms, {left = 0, right = 100, segments = {0, 100, y, y}})
end
local a = {id = 7, x = 50, y = 10, on_ground = true, hp = 90, max_hp = 100, mp = 20, max_mp = 30,
    buffs_status = "ok", buffs = {}}
local sample = {policy = "auto", character_id = a.id, terrain_version = "t1-1234abcd", party_id = 42,
    party_generation = 1, party_status = "joined", party_member_ids = {7, 8}, sample_seq = 5, players_complete = true,
    visible_ids = {8}}
local ctx = {state = {bot_root = root, coordination = sample, field_graph = graph, support_activity = "hunt"},
    tick = {script_id = "self", time = 1}, game = {character = a}}
local function mob(id, y, fly)
    return {object_id = id, active = true, x = 50, y = y, template_id = 12.0, can_fly = fly}
end
local world = {ready = true, character = a, map_id = 10.0, scene_generation = 2.0, monsters_complete = true,
    mobs = {mob(1,10,false),mob(1,10,false),mob(2,10,false),mob(3,10,true)}}
local stamp = 1800000000000
os.time = function() return stamp // 1000 end
local function write(name, text)
    local file = assert(io.open(root .. "/" .. name .. ".conf", "wb"))
    assert(file:write(text)); file:close()
end
local function snapshot(seq, data, partial, version, generation, observed)
    local base = ("v1 self 7 10 2 42 1 %d %d\n"):format(sample.sample_seq, stamp + 2400)
    local p = ("8 friend %d 9 %d %d %d "):format(generation or 3, seq, observed or stamp - 100, (observed or stamp - 100) + 2500)
    write("support", base .. "peer " .. p .. "70 30 hunt 100 100 20 30 0\n")
    write("battlefield", base .. "field " .. p .. (version or sample.terrain_version) .. (partial and " 0 " or " 1 ") .. "2 " .. data .. "\n")
    ctx.state.force_publish = true
    assert(mailbox.publish(ctx, world, ctx.tick.time, "agent"))
    local file = assert(io.open(root .. "/state.json"))
    local body = file:read("a"); file:close()
    assert(body:find('"battlefield":') and not body:find('"object_id"'))
    ctx.tick.time, stamp = ctx.tick.time + 1, stamp + 1000
    return ctx.state.field_previous.sources, body
end
local s, text = snapshot(99, "1,12,2;-1,12,1")
assert(s["7"].counts["1"] == 2 and s["8"].platform == 2 and s["7"].platform == 1)
assert(text:find('"1":{"complete":true,"disputed":false,"max":2,"min":2,"source":"7","visible":2}', 1, true))
world.mobs = {mob(3,10,true),mob(4,30,false)}
s, text = snapshot(100, "1,12,1;2,12,1;-1,12,1")
assert(s["7"].change.entered["2:12"] == 1 and s["7"].change.left["1:12"] == 2)
assert(s["8"].change.net_visible["1"] == -1 and text:find('"disputed":true'))
s, text = snapshot(98,"1,12,10")
assert(not s["8"] and ctx.state.field_water["8"].seq == 100, "旧序号不能重放或降低水位")
assert(not snapshot(99,"1,12,10")["8"], "缺报不能重置水位")
assert(not snapshot(101,"1,12,10",false,nil,2)["8"], "同号重入不能退回旧场景代次")
world.monsters_complete = false
s, text = snapshot(102,"2,12,3")
assert(text:find('"2":{"complete":true,"disputed":true,"max":3,"min":1,"source":"8","visible":3}',1,true))
assert(not s["7"].change and not s["8"].change)
assert(not snapshot(102,"2,12,4",false,nil,3,stamp-1100)["8"], "同一序号不能改写内容")
world.mobs = {}
s, text = snapshot(103,"2,12,3",true)
assert(text:find('"2":{"complete":false,"disputed":false,"max":3,"min":3,"source":"8","visible":3}',1,true))
assert(not s["7"].complete and not s["7"].change)
world.mobs, world.monsters_complete = {mob(5,20,false),mob(6,30),mob(7,10,true)}, true
s = snapshot(104,"-",false,"t1-aaaa0000")
assert(not s["8"] and s["7"].counts["0"] == 2 and s["7"].counts["-1"] == 1)
assert(not snapshot(105,"1,12,1;1,12,1")["8"])
sample.visible_ids = {}
assert(not snapshot(106,"1,12,2")["8"])
sample.visible_ids, world.scene_generation = {8}, 4
world.mobs = {mob(5,30,false)}
s = snapshot(107,"1,12,2")
assert(not s["8"] and not s["7"].change)
world.mobs = nil
assert(not field.observe(ctx, world, sample, root, {}, graph, stamp))
assert(not ctx.state.field_previous)
print("battlefield: ok")
