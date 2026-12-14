package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

for _, case in ipairs({"travel", "approach", "consumable", "movement_probe", "safe_spot", "sustain", "patrol", "hunt", "collect"}) do
    dofile("bot/test/quest/test_" .. case .. ".lua")
end
