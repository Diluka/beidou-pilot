local heat = require("lib.observation.map_heat")
local storage = require("lib.observation.map_heat_storage")
local key = "sample"
-- Storage has its own IO tests. Isolate only that boundary so this fixture controls
-- wall time, flushes, I/O faults and when an independently loaded snapshot is visible.
local load, save = storage.load, storage.save
local disk, fail_write, corrupt = {}, false, false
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
    disk[doc.map_id] = copy(doc)
    return true
end

local day = 20789
local base = day * 86400 + 4000
local s = heat.new("/maps")
local visit = {}
local function target(seq, hp, source, id, template, platform)
    return heat.target({object_id = id or 13.0, template_id = template or 100100.0,
        hp_source = source or "server_mob_hp", hp_sequence = seq, hp_percent = hp}, platform or 2.0)
end
local function tick(t, exp, opts)
    opts = opts or {}
    return heat.observe(s, {time = t, wall = opts.wall or base + t, map_id = opts.map or 9,
        scene = opts.scene or 1, platform = opts.platform or 1, active = not opts.inactive, ended = opts.ended,
        overrun = opts.overrun, level = opts.level or 32, key = opts.key or key,
        visit = not opts.candidate and (opts.visit or visit) or nil,
        exp = exp, target = opts.target})
end
local function read(map, read_key, wall)
    return assert(heat.read("/maps", map or 9, read_key or key, wall or base))
end
assert(tick(0, 100, {candidate = true, target = target(1, 100)}))
assert(tick(1, 600, {target = target(2, 80)}))
assert(tick(1, 900, {target = target(3, 1)}), "replaying the tick must not affect state")
assert(tick(2, 600, {target = target(3, 70)}))
assert(tick(3, 600, {target = target(4, 20, nil, 14, 100101)}))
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

-- Only consecutive, trusted samples of the same selected monster and platform can establish a drop.
for _, other in ipairs({target(1, 50), target(3, 50), target(2, 50, "estimated"), target(2, 0),
    target(2, 50.5), target(2, 50, nil, 14), target(2, 50, nil, nil, 100101), target(2, 50, nil, nil, nil, 3)}) do
    s = heat.new("/maps")
    disk[17] = nil
    assert(tick(0, 0, {map = 17, target = target(1, 90)}))
    assert(tick(1, 0, {map = 17, target = other}))
    assert(tick(2, 0, {map = 17, ended = true, inactive = true}))
    for _, sample in pairs(read(17)["1"].targets) do assert(not sample.hp_drop_percent) end
end

storage.load, storage.save = load, save
print("map heat sampling tests passed")
