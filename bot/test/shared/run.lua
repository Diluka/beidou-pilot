package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- 同一份内存文件系统模拟工作台。保留真实的配置解析、槽位认领、序列化和回执写入逻辑。
local files, failed_writes = {}, {}
local open, rename, remove, time = io.open, os.rename, os.remove, os.time
local clock = 1000
os.time = function() return clock end
io.open = function(path, mode)
    if mode == "r" then
        if not files[path] then return nil end
        return {lines = function() return files[path]:gmatch("[^\n]+") end, close = function() return true end}
    end
    assert(mode == "w" or mode == "a+" or mode == "a", mode)
    local text = mode == "w" and "" or files[path] or ""
    return {
        seek = function(_, whence) assert(whence == "end"); return #text end,
        write = function(handle, ...)
            if failed_writes[path] then return nil, "write failed" end
            text = text .. table.concat({...})
            return handle
        end,
        close = function() files[path] = text; return true end,
    }
end
os.rename = function(source, destination)
    -- Windows 上不能直接覆盖现有文件。
    if not files[source] or files[destination] then return nil end
    files[destination], files[source] = files[source], nil
    return true
end
os.remove = function(path) files[path] = nil; return true end

local root = "test-role"
local config = require("lib.config")
assert(config.root({state = {bot_root = root}, bot_root = "other"}) == root)
assert(config.root({state = {}, bot_root = root}) == root)
assert(config.root(nil) == "/work/bot")
assert(config.read_values(root) == nil)
files[root .. "/config.conf"] = ""
assert(next(config.read_values(root)) == nil)
files[root .. "/config.conf"] = "a=1\na=3\nb=x=y\nmisspelled\n=x\n spaced=bad\n"
local values = assert(config.read_values(root))
assert(values.a == "3" and values.b == "x=y" and not values[""] and not values[" spaced"])

local receipts = require("lib.receipts")
local mailbox = require("lib.io")
local ctx = {tick = {script_id = "test-session"}, state = {bot_root = root}}
local world = {map_id = 7, scene_generation = 2, character = {hp = 0}}
local queue = root .. "/queue/"
local events = root .. "/events.jsonl"
local function publish(now)
    assert(mailbox.publish(ctx, world, now))
end

-- 同一轮接收新鲜命令、到期命令和上次异常退出遗留的认领文件。
files[queue .. "slot1.cmd"] = "id=new\nkind=hunt\nsource=cli\nttl=1\ncreated_ms=999001\n"
    .. "map_id=7\nmob_ids=100100,100101\n"
files[queue .. "slot2.cmd"] = "id=late\nkind=hunt\nsource=cli\nttl=1\ncreated_ms=999000\n"
files[queue .. "slot8.processing"] = "id=old\nkind=stop\nsource=host\nttl=0\n"
local commands = mailbox.poll(ctx, 1)
assert(#commands == 3 and commands[1]._ok and commands[1].id == "new")
assert(not commands[2]._ok and commands[2]._reason == "expired")
assert(not commands[3]._ok and commands[3]._reason == "interrupted")
for _, command in ipairs(commands) do assert(receipts.offer(ctx, command)) end
local copy = receipts.pending(ctx)
copy[1] = nil
assert(receipts.pending(ctx)[1] == commands[1] and ctx.state.force_publish)
assert(#mailbox.poll(ctx, 1) == 0, "未落盘的命令不能再次认领")

-- 一条回执写入失败时，其余照常落盘；下一轮只补写回执，不再执行命令。
failed_writes[queue .. "done/new.tmp"] = true
publish(1)
local state = files[root .. "/state.json"]
assert(state:find('"session_id":"test-session"', 1, true) and state:find('"hp":0', 1, true))
assert(state:find('"mode":"agent"', 1, true) and state:find('"map_id":7', 1, true))
assert(files[queue .. "rejected/late"] == "rejected=expired\n")
assert(files[queue .. "rejected/old"] == "rejected=interrupted\n")
assert(files[queue .. "slot1.processing"] and not files[queue .. "done/new"])
assert(files[events]:find("receipt_write_failed", 1, true))
assert(#receipts.pending(ctx) == 1 and receipts.pending(ctx)[1].id == "new")
failed_writes[queue .. "done/new.tmp"] = nil
assert(#mailbox.poll(ctx, 1.1) == 0)
publish(1.1)
assert(files[queue .. "done/new"] == "ok\n" and not files[queue .. "slot1.processing"])
assert(#receipts.pending(ctx) == 0)
files[queue .. "slot3.cmd"] = "id=new\nkind=stop\nsource=host\nttl=0\n"
local duplicate = assert(mailbox.poll(ctx, 2)[1])
assert(not duplicate._ok and duplicate._skip_receipt and duplicate._reason == "duplicate_id")
assert(files[queue .. "done/new"] == "ok\n" and not files[queue .. "slot3.processing"])

local combat = "kind=combat\nsource=cli\nttl=0\nsession_id=test-session\ncharacter_id=7\nmode=objects\nobject_ids="
files[queue .. "slot4.cmd"] = "id=fight\n" .. combat .. "1000000004,1000000005\n"
files[queue .. "slot5.cmd"] = "id=bad\n" .. combat .. "1000000004,\n"
commands = mailbox.poll(ctx, 3)
assert(#commands == 2 and commands[1]._ok and not commands[2]._ok)
for _, command in ipairs(commands) do assert(receipts.offer(ctx, command)) end
publish(3)
assert(files[queue .. "rejected/bad"] == "rejected=invalid_object_ids\n")
assert(files[queue .. "done/fight"] == "ok\n" and not files[queue .. "move-results/fight"])
assert(mailbox.move_result(ctx, "fight", "cancelled"))
assert(files[queue .. "move-results/fight"] == "rejected=cancelled\n")

local guard = "source=cli\nttl=0\nif_request_id=" .. ("ab01"):rep(8) .. "\n"
local identity = "session_id=test-session\ncharacter_id=7\n"
files[queue .. "slot1.cmd"] = "id=valid\nkind=stop\n" .. identity .. guard
files[queue .. "slot2.cmd"] = "id=no-session\nkind=stop\ncharacter_id=7\n" .. guard
files[queue .. "slot3.cmd"] = "id=bad-id\nkind=stop\n" .. identity .. guard:gsub("ab01", "AB01")
files[queue .. "slot4.cmd"] = "id=wrong-kind\nkind=stay\n" .. identity .. guard
commands = mailbox.poll(ctx, 3)
assert(#commands == 4 and commands[1]._ok and commands[1].if_request_id == ("ab01"):rep(8))
assert(commands[2]._reason == "stop_identity_missing" and commands[3]._reason == "invalid_request_id")
assert(commands[4]._reason == "unknown_field")
for _, command in ipairs(commands) do assert(receipts.offer(ctx, command)) end
publish(3)

-- 慢帧候选和覆盖重试按时间聚合，避免连续写日志。
local function event_count(kind)
    local _, count = files[events]:gsub('"type":"' .. kind .. '"', "")
    return count
end
clock = 1002
publish(4)
assert(event_count("tick/slow") == 0)
clock = 1005
publish(5)
clock = 1008
publish(6)
assert(event_count("tick/slow") == 1 and event_count("io/rename_retry") == 1)
assert(files[events]:find('"wall_gap_seconds":3', 1, true))
clock = 1065
publish(66)
assert(event_count("tick/slow") == 2 and event_count("io/rename_retry") == 2)
local large = {text = string.rep("x", 600 * 1024)}
assert(mailbox.event(ctx, "first", large) and mailbox.event(ctx, "second", large))
assert(files[root .. "/events.1.jsonl"]:find('"type":"first"', 1, true))
assert(files[events]:find('"type":"second"', 1, true))

dofile("bot/test/shared/world.lua")
dofile("bot/test/shared/navigation.lua")
io.open, os.rename, os.remove, os.time = open, rename, remove, time
print("shared: ok")
