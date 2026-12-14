local original_open = io.open
local disabled
io.open = function(path, mode)
    if path ~= "role/bot/config.conf" then return original_open(path, mode) end
    local lines = {"manage_" .. disabled .. "=0"}
    return {lines = function() return function() return table.remove(lines) end end, close = function() end}
end

for _, entry in ipairs({"approach", "movement_probe", "hunt", "travel", "safe_spot"}) do
    local file = assert(io.open("bot/quest/" .. entry .. ".lua"))
    local tick = assert(load(file:read("*a") .. "\nreturn main"))()
    file:close()
    local modules = {hunt = "hunt", travel = "travel", safe_spot = "refuge"}
    for _, module in ipairs({"quest", modules[entry]}) do
        disabled = module
        local stopped
        local ctx = {state = {bot_root = "role/bot"}, game = {player = {stop = function(scope) stopped = scope end}}}
        local status, reason = tick(ctx)
        assert(status == "failed" and reason == "management_disabled" and stopped == "owned", entry)
    end
end

local sustain = require("lib.quest.sustain")
local items = {}
local ctx = {
    state = {bot_root = "role/bot", sustain = {config = {hp_item = 2000000}}},
    game = {player = {use_item = function(id) items[#items + 1] = id or "released"; return true end}},
}
local world = {
    character = {hp = 10, max_hp = 100, mp = 100, max_mp = 100},
    inventory = {{item_id = 2000000, quantity = 1}},
}
disabled = "scroll"
assert(sustain.step(ctx, world) and items[1] == 2000000)
disabled = "potions"
assert(not sustain.step(ctx, world) and items[2] == "released")
assert(not sustain.step(ctx, world) and #items == 2)
io.open = original_open
print("quest management tests passed")
