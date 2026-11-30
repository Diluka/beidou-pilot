package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local supply, state = require("lib.supply"), require("lib.state")
local real_open = io.open
local config
io.open = function(path, mode)
    if path == "/supply-test/supply.conf" then
        if not config then return nil end
        local lines = {}
        for line in config:gmatch("[^\n]+") do lines[#lines + 1] = line end
        local index = 0
        return {lines = function() return function() index = index + 1; return lines[index] end end,
            close = function() end}
    end
    return real_open(path, mode)
end
local missing = supply.check("/supply-test", {})
assert(missing.status == "not_configured" and missing.reason == "not_configured")
config = "red_item=2000000\nred_low=5\narrow_item=2060000\narrow_low=50\n"
local low = supply.check("/supply-test", {{item_id=2000000, quantity=5}, {item_id=2060000, quantity=49}})
assert(low.status == "low" and low.reason == "low" and #low.items == 1 and low.items[1].kind == "arrow")
local full = supply.check("/supply-test", {{item_id=2000000, quantity=5}, {item_id=2060000, quantity=50}})
assert(full.status == "full" and full.reason == "full")
local unavailable = supply.check("/supply-test", nil)
assert(unavailable.status == "error" and unavailable.reason == "inventory_unavailable")
config = "red_item=2000000\nred_low=oops\n"
local invalid = supply.check("/supply-test", {})
assert(invalid.status == "error" and invalid.reason == "invalid_config")
local bot = {}
assert(state.apply(bot, {id="supply-a", kind="supply"}) == true and bot.supply_requested == "supply-a")
local accepted, reason = state.apply(bot, {id="supply-b", kind="supply"})
assert(accepted == false and reason == "supply_busy" and bot.supply_requested == "supply-a")
bot.supply_requested, bot.supply_inflight = nil, "supply-a"
accepted, reason = state.apply(bot, {id="supply-c", kind="supply"})
assert(accepted == false and reason == "supply_busy" and bot.supply_inflight == "supply-a")

local root = "tmp/bot-test-supply-busy"
os.execute("rm -rf " .. root .. " && mkdir -p " .. root .. "/queue/done " .. root .. "/queue/rejected")
for slot, id in ipairs({"mail-a", "mail-b"}) do
    local file = assert(real_open(root .. "/queue/slot" .. slot .. ".cmd", "w"))
    file:write("id=" .. id .. "\nkind=supply\nttl=0\nsource=test\n"); file:close()
end
local mailbox_io = dofile("bot/lib/io.lua")
local commands = assert(mailbox_io.poll({state={bot_root=root}}, 0))
local mailbox_bot = {}
for _, command in ipairs(commands) do
    command._ok, command._reason = state.apply(mailbox_bot, command)
end
local context = {tick={script_id="busy-session"},
    state={bot_root=root, bot=mailbox_bot, pending_receipts=commands}}
assert(mailbox_io.publish(context, {character={}}, 0))
local accepted_receipt = assert(real_open(root .. "/queue/done/mail-a", "r"),
    "first supply command must be durably accepted")
accepted_receipt:close()
local rejected = assert(real_open(root .. "/queue/rejected/mail-b", "r"))
assert(rejected:read("*a"):find("supply_busy", 1, true), "later supply command must be durably rejected")
rejected:close()
local expired_file = assert(real_open(root .. "/queue/slot3.cmd", "w"))
expired_file:write("id=expired-hunt\nkind=hunt\nttl=2\nsource=host\ncreated_ms=1\n"); expired_file:close()
local future = assert(mailbox_io.poll({state={bot_root=root}}, 0))
assert(#future == 1 and future[1]._ok == false and future[1]._reason == "expired",
    "a future bot session must reject rather than execute the expired hunt command")
local future_bot = {mode="idle"}
if future[1]._ok then state.apply(future_bot, future[1]) end
assert(future_bot.mode == "idle", "expired hunt must never switch a future session to hunt")
os.execute("rm -rf " .. root)
io.open = real_open
print("supply tests passed")
