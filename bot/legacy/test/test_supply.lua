package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local supply, state = require("legacy.lib.supply"), require("legacy.lib.state")
local real_open = io.open
local config, binding
io.open = function(path, mode)
    if path == "/work/bot/supply.conf" or path == "/work/bot/plan.conf" then
        local text = path:match("/supply.conf$") and config or binding
        if not text then return nil end
        return {lines = function() return text:gmatch("[^\n]+") end, close = function() end}
    end
    return real_open(path, mode)
end
local character = {id=7, max_hp=100, max_mp=100}
local function check(inventory) return supply.observe("/work/bot", character, inventory) end
assert(check().reason == "not_configured")
binding = "hunt_map=2\nsafe_map=1\nroute=/work/bot/route.json\nplan_revision=1700000000000000001\n"
config = "red_item=2000000\nred_low=5\n"
assert(check().reason == "supply_plan_required", "legacy amounts are not new planned targets")
config = [[version=2
character_id=7
max_hp=100
max_mp=100
hunt_map=2
safe_map=1
plan_revision=1700000000000000001
weapon_category=145
red_item=2000000
red_target=100
blue_item=2000001
blue_target=100
arrow_item=2060000
arrow_target=1000
]]
local item = {item_id=2060000, quantity=49, inventory_type=2}
local inventory = {status="ok", checksums_valid=true, capacities={["2"]=24}, equipped={{slot=-11, item_id=1452000}},
    items={{item_id=2000000, quantity=5, inventory_type=2}, {item_id=2000001, quantity=5, inventory_type=2}, item}}
assert(check(inventory).items[1].kind == "arrow")
assert(check().reason == "inventory_unavailable")
local entrypoint = assert(loadfile("bot/legacy/supply_observer.lua"))()
assert(type(entrypoint) == "table" and type(entrypoint.main) == "function" and type(entrypoint.context) == "table",
    "observer must export the actual managed tick entry point")
local observer = entrypoint.main
local scene = {ready=true, map_id=2, scene_generation=3, character=character}
local entry, publishes
local ctx = {state={}, tick={time=0}, game={world=scene, character=character, inventory=inventory},
    shared={publish=function(topic, value, ttl, scope)
        assert(topic=="bot.supply_status" and ttl==1500 and scope=="scene")
        for _, v in pairs(value) do assert(type(v)~="table", "shared facts must remain flat") end
        entry = {session_id="resident-supply", value=value}; publishes = (publishes or 0) + 1
    end, read=function() return entry end}}
assert(observer(ctx).status == "low" and supply.current(ctx, scene).items[1].quantity == 49)
item.quantity, ctx.tick.time = 50, 0.2
assert(observer(ctx).status == "low" and publishes == 1, "observer owns its cadence")
scene.scene_generation = 4
assert(supply.current(ctx, scene).reason == "supply_observation_unavailable")
assert(observer(ctx).status == "full" and publishes == 2, "new scene requires a fresh observation")
entry.session_id = "other"
assert(supply.current(ctx, scene).status == "error", "a strategy cannot replace the trusted observer")
config = config .. "red_item=2000002\n"
assert(check(inventory).reason == "invalid_supply_plan")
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
    state={bot_root=root, bot=mailbox_bot, receipt_outbox=commands}}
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
local future_bot = { behavior_kind = "idle"}
if future[1]._ok then state.apply(future_bot, future[1]) end
assert(mode_of(future_bot) == "idle", "expired hunt must never switch a future session to hunt")
os.execute("rm -rf " .. root)
io.open = real_open
print("supply tests passed")
