package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

dofile("bot/test/quest/test_management.lua")

for _, case in ipairs({"travel", "approach", "consumable", "movement_probe", "safe_spot", "sustain", "patrol", "hunt", "collect"}) do
    dofile("bot/test/quest/test_" .. case .. ".lua")
end
