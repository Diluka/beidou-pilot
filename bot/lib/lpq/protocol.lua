-- 只通报同关能还原的位置集合。队长身份仍需用在场队员和本局名册核对。
local M = {
    map = 922010800,
    leading = "时空裂缝第八关，我来自动检查蓝气球。",
    wrong = "时空裂缝第%d次检查，%s不对，换一组。",
}
local pattern = "^" .. M.wrong:gsub("%%d", "(%%d+)"):gsub("%%s", "(.+)") .. "$"
local by_name

function M.parse(text)
    if text == M.leading then return { kind = "leading", map = M.map } end
    local n, places = text:match(pattern)
    if not n or tonumber(n) <= 0 then return end
    if not by_name then
        by_name = require("lib.party_quest.combinations").index({ [M.map] = require("lib.lpq.board") })
    end
    local combo = by_name[places]
    if combo then return { kind = "wrong", map = M.map, group = combo.group, number = tonumber(n) } end
end

return M
