package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local storage = require("lib.observation.map_heat_storage")
local open, rename, remove, config = io.open, os.rename, os.remove, package.config
local root, map_id, day = "/test/maps", 10000, 20000
local path = root .. "/10000.json"
local temporary, backup = path .. ".tmp", path .. ".bak"
local limit = 256 * 1024
local files = {}
local open_error, read_error, write_error, close_error
local windows, fail_install, fail_restore, fail_cleanup

io.open = function(name, mode)
    if open_error == name then return nil, "access denied", 13 end
    if mode == "rb" then
        local data = files[name]
        if data == nil then return nil, "missing", 2 end
        return {read = function(_, length)
            assert(type(length) == "number" and length <= limit + 1, "reads must be bounded")
            if read_error == name then return nil, "read I/O error", 5 end
            if #data > 0 then return data:sub(1, length) end
        end, close = function() return true end}
    end
    assert(mode == "wb" and name == temporary, "writes must use the same-directory temporary file")
    local data = ""
    return {write = function(_, text)
        if write_error then return nil, "disk full" end
        data = data .. text
        return true
    end, close = function()
        files[name] = data
        if close_error then return nil, "close error" end
        return true
    end}
end
os.rename = function(from, to)
    if not files[from] or (windows and files[to]) then return nil, "rename failed" end
    if (fail_install and from == temporary) or (fail_restore and from == backup) then
        return nil, "rename failed"
    end
    files[to], files[from] = files[from], nil
    return true
end
os.remove = function(name)
    if fail_cleanup and name == backup then return nil, "remove failed" end
    files[name] = nil
    return true
end

local function snapshot()
    return {schema = 1, map_id = map_id, updated_at_ms = 1728000000000, contexts = {}}
end
local function bucket(dwell, targets)
    return {dwell_s = dwell, visits = 1, exp_s = 0, exp_samples = 0, unknown_exp_samples = 1, targets = targets or {}}
end
local function count(entries)
    local result = 0
    for _ in pairs(entries) do result = result + 1 end
    return result
end
local function invalid(text)
    files[path] = text
    local doc, reason = storage.load(root, map_id)
    assert(doc and doc.schema == 1 and doc.map_id == map_id and doc.updated_at_ms == 0 and not next(doc.contexts))
    assert(reason == "invalid_snapshot", "bad bytes or schema must return an empty document with a reason")
end

local empty, reason = storage.load(root, map_id)
assert(empty.schema == 1 and empty.map_id == map_id and empty.updated_at_ms == 0 and not next(empty.contexts) and not reason)
local minimal = '{ "schema": 1, "map_id": 10000, "updated_at_ms": 1e3, "contexts": {} }'
files[path] = minimal .. string.rep(" ", limit - #minimal)
local decoded
decoded, reason = storage.load(root, map_id)
assert(decoded and decoded.updated_at_ms == 1000 and not reason, "256 KiB is inclusive")
invalid(files[path] .. " ")
invalid("")
invalid(minimal .. "{}")
invalid(minimal:gsub("10000", "9999"))
invalid(minimal:gsub("10000", "010000"))
invalid(minimal:gsub("1e3", "1e"))
invalid(minimal:gsub("1e3", "1e999"))
invalid(minimal:gsub("1e3", "-1e-999"))
invalid(minimal:gsub("1e3", "9007199254740992"))
invalid(minimal:gsub("1e3", "-1"))
invalid(minimal:gsub('"schema": 1,', '"schema": 1, "schema": 1,'))
invalid(minimal:gsub('"contexts": {}', '"contexts": []'))
invalid(minimal:gsub('"contexts": {}', '"contexts": {"not+safe": {"platforms": {}}}'))
invalid(minimal:gsub('"contexts": {}', '"contexts": {"u\\u0031": {"platforms": {}}}'))
invalid(minimal:gsub('"contexts": {}', '"contexts": {"c": {"platforms": {"01":{"days":{}}}}}'))
invalid(minimal:gsub('"contexts": {}', '"contexts": {"c": {"platforms": {"1":{"days":{}}},"unknown":0}}'))
invalid(minimal:gsub('"contexts": {}', '"contexts": {"a":{"platforms":{}},"b":{"platforms":{}},'
    .. '"c":{"platforms":{}},"d":{"platforms":{}}}'))
invalid(string.rep('{"a":', 50) .. "0" .. string.rep("}", 50))
files[path] = minimal
open_error = path
local result
result, reason = storage.load(root, map_id)
assert(not result and reason:match("^open_failed:"))
open_error = nil
read_error = path
result, reason = storage.load(root, map_id)
assert(not result and reason:match("^read_failed:"))
read_error = nil

local value = snapshot()
local active = bucket(0.125)
active.exp_s, active.exp_samples, active.exp_delta_observed = 0.125, 1, 0
active.targets["9"] = {samples = 2, hp_drop_percent = 150.75, hp_drop_samples = 2, mob_templates = {["10200"] = 2}}
local earliest = bucket(1)
value.contexts["cond_1:level-20.0"] = {platforms = {
    ["1"] = {days = {["20000"] = active, ["19987"] = earliest, ["19986"] = bucket(3), ["20001"] = bucket(10)}},
    ["2"] = {days = {["19986"] = bucket(5)}}, ["3"] = {days = {}},
}}
value.contexts.future = {platforms = {["1"] = {days = {["20001"] = bucket(1)}}}}
value.contexts.empty = {platforms = {}}
storage.expire(value, day)
local retained = value.contexts["cond_1:level-20.0"].platforms
assert(count(value.contexts) == 1 and count(retained) == 1 and count(retained["1"].days) == 2)
assert(retained["1"].days["20000"] == active and retained["1"].days["19987"] == earliest)
assert(storage.save(root, value, day))
local good = files[path]
local loaded = assert(storage.load(root, map_id))
assert(loaded.updated_at_ms == value.updated_at_ms)
local days = loaded.contexts["cond_1:level-20.0"].platforms["1"].days
assert(days["20000"].exp_delta_observed == 0 and days["19987"].exp_delta_observed == nil)
assert(days["20000"].targets["9"].hp_drop_percent == 150.75 and days["20000"].targets["9"].mob_templates["10200"] == 2)
assert(days["20000"].dwell_s == 0.125 and days["20000"].exp_s == 0.125)
invalid(good:gsub('"visits":1', '"visits":1.5'))
invalid(good:gsub('"dwell_s":0.125', '"dwell_s":-1'))
invalid(good:gsub('"10200":2', '"10200":2,"1":1,"2":1,"3":1,"4":1,"5":1,"6":1,"7":1,"8":1'))
local excessive_days = {}
for i = 19986, 20000 do
    excessive_days[#excessive_days + 1] = '"' .. i .. '":{"dwell_s":0,"visits":0,"exp_s":0,"exp_samples":0,'
        .. '"unknown_exp_samples":0,"targets":{}}'
end
invalid('{"schema":1,"map_id":10000,"updated_at_ms":0,"contexts":{"a":{"platforms":{"1":{"days":{'
    .. table.concat(excessive_days, ",") .. '}}}}}}')

local function context(bucket_day, dwell, targets)
    return {platforms = {["1"] = {days = {[tostring(bucket_day)] = bucket(dwell, targets)}}}}
end
local templates = {["2"] = 6, ["10"] = 6, ["3"] = 0}
for i = 100, 106 do templates[tostring(i)] = i end
local multi = snapshot()
multi.contexts = {
    current = context(day - 13, 1, {["1"] = {samples = 10, mob_templates = templates}}),
    recent_low = context(day - 1, 1), recent_high = context(day - 1, 4),
    recent_middle = context(day - 1, 2), old = context(day - 2, 100),
    expired = context(day - 14, 10000),
}
assert(storage.save(root, multi, day, "current"))
assert(count(multi.contexts) == 3 and multi.contexts.current and multi.contexts.recent_high and multi.contexts.recent_middle)
assert(count(templates) == 8 and templates["2"] == 6 and not templates["10"] and not templates["3"])
assert(assert(storage.load(root, map_id)).contexts.current, "capacity reduction must persist a readable document")

local function many_targets(n, reversed)
    local targets = {}
    for key = 1, n do
        local id = reversed and n + 1 - key or key
        local samples = id == 1 and 1000 or 1
        local mobs = {}
        for i = 500001, 500008 do mobs[tostring(i)] = 3 end
        targets[tostring(id)] = {samples = samples, mob_templates = mobs}
    end
    return targets
end
local wide = snapshot()
wide.contexts.current = context(day, 5, many_targets(1400))
wide.contexts.other = context(day - 1, 15, many_targets(1400))
wide.contexts.current.platforms["2"] = {days = {["19999"] = bucket(1, many_targets(1400))}}
assert(storage.save(root, wide, day, "current"))
assert(#files[path] <= limit and count(wide.contexts) == 1 and count(wide.contexts.current.platforms) == 1)
assert(count(wide.contexts.current.platforms["1"].days["20000"].targets) == 1400,
    "file cap should discard lower-priority contexts and stands before target data")

local current_bytes
for _, reversed in ipairs({false, true}) do
    local dense = snapshot()
    dense.contexts.current = context(day, 5, many_targets(1400, reversed))
    local buckets = dense.contexts.current.platforms["1"].days
    buckets["19999"] = bucket(1, many_targets(1400, reversed))
    assert(storage.save(root, dense, day, "current"))
    assert(#files[path] <= limit and storage.load(root, map_id))
    assert(count(buckets["20000"].targets) == 1400 and buckets["19999"].dwell_s == 1)
    assert(buckets["19999"].targets["1"].samples == 1000 and not buckets["19999"].targets["1400"],
        "target trimming must retain the newest days and best sampled targets without removing day aggregates")
    if current_bytes then assert(files[path] == current_bytes, "output and trimming must not depend on insertion order") end
    current_bytes = files[path]
end

files[path] = good
value.updated_at_ms = value.updated_at_ms + 1
write_error = true
local ok
ok, reason = storage.save(root, value, day)
assert(not ok and reason:match("^write_failed:") and files[path] == good and not files[temporary])
write_error, close_error = false, true
ok, reason = storage.save(root, value, day)
assert(not ok and reason:match("^write_failed:") and files[path] == good and not files[temporary])
close_error, fail_install = false, true
ok, reason = storage.save(root, value, day)
assert(not ok and reason:match("^rename_failed:") and files[path] == good and not files[backup] and not files[temporary])
windows, package.config = true, "\\"
ok, reason = storage.save(root, value, day)
assert(not ok and reason:match("^rename_failed:") and files[path] == good and not files[backup],
    "failed Windows replacement must restore the old complete snapshot")
fail_restore = true
ok, reason = storage.save(root, value, day)
assert(not ok and reason == "recovery_required: " .. backup and not files[path] and files[backup] == good)
result, reason = storage.load(root, map_id)
assert(not result and reason == "recovery_required: " .. backup)
ok, reason = storage.save(root, value, day)
assert(not ok and reason == "recovery_required: " .. backup and files[backup] == good)
fail_install, fail_restore = false, false
assert(os.rename(backup, path))
assert(storage.save(root, value, day) and files[path] ~= good and not files[backup] and not files[temporary])
assert(assert(storage.load(root, map_id)).updated_at_ms == value.updated_at_ms)
fail_cleanup = true
ok, reason = storage.save(root, value, day)
assert(not ok and reason == "recovery_required: " .. backup and files[path] and files[backup])
result, reason = storage.load(root, map_id)
assert(not result and reason == "recovery_required: " .. backup)

io.open, os.rename, os.remove, package.config = open, rename, remove, config
print("map heat storage tests ok")
