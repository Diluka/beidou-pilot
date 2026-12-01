local heat = require("lib.map_heat")
local storage = require("lib.map_heat_storage")
local defaults = require("defaults")

local graph = {platforms = {{segments = {0, 100, 100, 100}}, {segments = {100, 200, 100, 100}}}}
local c = {id = 7, job = 200, level = 32, skills_complete = true, skills = {["2001005"] = {level = 8}}}
local inventory = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1372000}}}
local ctx = {game = {character = c, inventory = inventory}}
local config = {attack_mode = "skill", attack_skill_id = 2001005}
local key = assert(heat.context(ctx, config, graph))
c.level = 33
assert(heat.context(ctx, config, graph) == key, "levels in the same band share context")
c.level = 41
assert(heat.context(ctx, config, graph) ~= key)
c.level = 32; c.id = 8
assert(heat.context(ctx, config, graph) ~= key, "a different character must not share data")
c.id = 7; c.skills["2001005"].level = 9
assert(heat.context(ctx, config, graph) ~= key)
c.skills["2001005"].level = 8; c.skills_complete = false
assert(heat.context(ctx, config, graph) == nil, "unknown skill level must not match another context")
c.skills_complete = true; inventory.checksums_valid = false
assert(heat.context(ctx, config, graph) == nil)
inventory.checksums_valid = true; inventory.equipped[1].item_id = 1382000
assert(heat.context(ctx, config, graph) ~= key)
inventory.equipped[1].item_id = 1372000
assert(heat.context(ctx, config, {platforms = {graph.platforms[2], graph.platforms[1]}}) ~= key,
    "identical platform indices with different terrain must not match")
assert(heat.context(ctx, defaults, graph) ~= key)

-- Storage has its own IO tests. Isolate only that boundary so this fixture controls
-- wall time, flushes, I/O faults and when an independently loaded snapshot is visible.
local load, save = storage.load, storage.save
local disk, writes, fail_write, corrupt = {}, {}, false, false
local function copy(t)
    local result = {}
    for k, v in pairs(t) do result[k] = type(v) == "table" and copy(v) or v end
    return result
end
storage.load = function(root, map)
    assert(root == "/maps")
    if corrupt then return {schema = 1, map_id = map, contexts = {}}, "invalid_snapshot" end
    return disk[map] and copy(disk[map]) or {schema = 1, map_id = map, contexts = {}}
end
storage.save = function(root, doc, day, preferred)
    assert(root == "/maps" and doc.contexts[preferred] ~= nil)
    if fail_write then return false, "test_write_failed" end
    storage.expire(doc, day)
    writes[#writes + 1] = doc.map_id
    disk[doc.map_id] = copy(doc)
    return true
end

local day = 20789
local base = day * 86400 + 4000
local s = heat.new("/maps")
local visit, target = {}, {object_id = 13.0, template_id = 100100.0, platform = 2.0}
local function tick(t, exp, opts)
    opts = opts or {}
    return heat.observe(s, {time = t, wall = opts.wall or base + t, map_id = opts.map or 9,
        scene = opts.scene or 1, platform = opts.platform or 1, active = not opts.inactive, ended = opts.ended,
        overrun = opts.overrun, level = opts.level or 32, key = opts.key or key,
        visit = not opts.candidate and (opts.visit or visit) or nil,
        exp = exp, target = opts.target, hp_drop = opts.hp_drop})
end
local function read(map, read_key, wall)
    return assert(heat.read("/maps", map or 9, read_key or key, wall or base))
end
assert(tick(0, 100, {candidate = true, target = target}))
assert(tick(1, 600, {target = target, hp_drop = 20}))
assert(tick(1, 900, {target = target, hp_drop = 90}), "replaying the tick must not affect state")
assert(tick(2, 600, {target = target, hp_drop = 10}))
assert(tick(3, 600, {target = {object_id = 14, template_id = 100101, platform = 2}, hp_drop = 50}))
for t = 4, 10 do assert(tick(t, 600)) end
assert(next(read()) == nil, "samples are visible only after publishing a snapshot")
assert(tick(11, 600))
local row = assert(read()["1"])
assert(row.dwell_s == 11 and row.exp_s == 11 and row.visits == 1 and row.exp_delta_observed == 500)
assert(row.exp_per_minute == nil and row.exp_coverage == 1)
assert(row.targets["2"].samples == 3 and row.targets["2"].hp_drop_percent == 30)
assert(row.targets["2"].hp_drop_samples == 2 and row.targets["2"].mob_templates["100100"] == 2)
assert(row.targets["2"].mob_templates["100101"] == 1, "single-tick target selection still establishes coverage")
assert(row.targets["2"].exp_delta_observed == nil and read()["2"] == nil)
for t = 12, 30 do assert(tick(t, 600)) end
assert(tick(31, nil))
assert(tick(32, 0, {level = 33})) -- changed level, even within the same context
for t = 33, 61 do assert(tick(t, 0, {level = 33})) end
row = assert(read()["1"])
assert(row.dwell_s == 61 and row.exp_s == 59 and row.unknown_exp_samples == 2)
assert(row.exp_per_minute == nil and row.visits == 1)
assert(tick(62, 0, {level = 33}))
assert(tick(63, 1200, {inactive = true, ended = true}))
row = assert(read()["1"])
assert(row.dwell_s == 62 and row.exp_s == 60 and row.exp_coverage == 60/62)
assert(row.exp_per_minute == 500 and row.visits == 1)
assert(next(read(9, "different")) == nil and next(read(9, key, base + 14 * 86400)) == nil)
assert(next(assert(heat.read("/maps", 9, nil, base))) == nil)

-- A short hop or a skipped/slow observation breaks the rate interval. A new
-- scene on the same map must establish a new baseline just like a platform change.
local v2 = {}
assert(tick(64, 1200, {platform = 2, visit = v2}))
assert(tick(65, nil, {platform = 2, visit = v2}))
assert(tick(66, 1300, {platform = 2, visit = v2, overrun = true}))
assert(tick(68.5, 1400, {platform = 2, visit = v2}))
assert(tick(69, 1600, {platform = 2, visit = v2, scene = 2}))
assert(tick(70, 1600, {platform = 2, visit = v2, scene = 2}))
assert(tick(71, 1650, {inactive = true, ended = true, map = 10}))
row = assert(read()["2"])
assert(row.dwell_s == 2 and row.exp_s == 1 and row.exp_delta_observed == 0 and row.unknown_exp_samples == 1)
assert(next(read(10)) == nil, "do not credit experience across scenes or maps")

-- A corrupt snapshot recovers once. A failed write must not duplicate counters
-- on retry, and a new day keeps only its own buckets when older samples expire.
corrupt = true
for t = 72, 73 do
    local ok, reason = tick(t, 1, {map = 10})
    if t == 72 then assert(ok) else assert(not ok and reason == "invalid_snapshot") end
end
corrupt, fail_write = false, true
for t = 74, 83 do
    local ok, reason = tick(t, 1, {map = 10})
    if t == 83 then assert(not ok and reason == "test_write_failed") else assert(ok) end
end
fail_write = false
for t = 84, 1873 do assert(tick(t, 1, {map = 10})) end
row = assert(read(10)["1"])
assert(row.dwell_s == 1801 and row.visits == 1 and row.exp_per_minute == 0)
local count = 0
for _ in pairs(disk[10].contexts[key].platforms["1"].days) do count = count + 1 end
assert(count == 1, "a 30-minute stand should not grow a window or event list")
assert(tick(1874, 1, {map = 10, wall = base + 14 * 86400}))
assert(tick(1875, 4, {map = 10, wall = base + 14 * 86400 + 1}))
assert(tick(1876, 4, {map = 10, wall = base + 14 * 86400 + 2, inactive = true, ended = true}))
row = assert(read(10, key, base + 14 * 86400)["1"])
assert(row.dwell_s == 1 and row.exp_delta_observed == 3 and row.exp_per_minute == nil)

-- Exercise the main's real terrain projection, visit observer and HP samples.
-- Only the combat choice/action and the file boundary are replaced.
local io_module, combat = require("lib.io"), require("lib.combat")
local old_poll, old_event, old_publish = io_module.poll, io_module.event, io_module.publish
local old_select, old_step = combat.select, combat.step
io_module.poll = function() return {} end
io_module.event = function() return true end
io_module.publish = function() return true end
combat.select = function(world) return world.mobs[1] end
combat.step = function() return "running", "attacking" end
local source = assert(io.open("bot/main.lua"))
local main = assert(_G.load(source:read("*a") .. "\nreturn main", "@bot/main.lua"))()
source:close()
local function allowed() return true end
local player = {move = allowed, skill = allowed, stop = allowed, jump = allowed, pickup = allowed,
    use_item = allowed, status = function() return {slots = {item = {}}, held = {}} end}
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
local monster = {object_id = 17.0, template_id = 100100.0, active = true, x = 130, y = 80,
    hp_source = "server_mob_hp", hp_sequence = 1, hp_percent = 100}
local wire_config = {metrics_enabled = 0, map_heat_enabled = 1, resident_equipment_enabled = 0,
    resident_ap_enabled = 0, resident_sp_enabled = 0}
local wire_char = {id = 7.0, level = 32.0, job = 200.0, x = 50, y = 100, on_ground = true, hp = 50, max_hp = 50,
    mp = 10, max_mp = 10, experience = 100}
local wire = {state = {bot_root = "", bot = {mode = "hunt", config = wire_config, player = player}},
    scene = {terrain = {status = "available", navigation = nav}}, tick = {time = 0}, game = {
        world = {ready = true, map_id = 39.0, scene_generation = 1}, character = wire_char, player = player,
        inventory = inventory, scene = {monsters = {monster}, drops = {}}}}
main(wire)
wire.tick.time, wire_char.experience = 1, 120
monster.hp_sequence, monster.hp_percent = 2, 70
main(wire)
wire.tick.time = 2
wire.state.bot.mode = "idle"
main(wire)
local exact_context = assert(heat.context(wire, wire_config, wire.state.graph))
local sampled = assert(heat.read("/maps", 39, exact_context))["1"]
assert(sampled and sampled.visits == 1 and sampled.exp_delta_observed == 20 and sampled.dwell_s == 1)
assert(sampled.targets["2"].hp_drop_percent == 30 and sampled.targets["2"].mob_templates["100100"] == 1)
assert(sampled.targets["2"].exp_delta_observed == nil)

io_module.poll, io_module.event, io_module.publish = old_poll, old_event, old_publish
combat.select, combat.step = old_select, old_step
storage.load, storage.save = load, save
print("map heat sampling tests passed")
