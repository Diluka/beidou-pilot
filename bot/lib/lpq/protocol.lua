-- 只通报同关能还原的位置集合。队长身份仍需用在场队员和本局名册核对。
local M = {
    lobby = 221024500,
    first = 922010100,
    map = 922010800,
    check = "时空裂缝准备报名，请队员确认等级和分工。",
    repeat_duty = "时空裂缝首关，请补报分工。",
    leading = "时空裂缝第八关，我来自动检查蓝气球。",
    wrong = "时空裂缝第%d次检查，%s不对，换一组。",
}
local pattern = "^" .. M.wrong:gsub("%%d", "(%%d+)"):gsub("%%s", "(.+)") .. "$"
local by_name

function M.parse(text)
    if text:sub(1, #"时空裂缝") ~= "时空裂缝" then return end
    if text == M.check then return { kind = "check" } end
    if text == M.repeat_duty then return { kind = "repeat_duty", level = 1 } end
    if text == M.leading then return { kind = "leading", map = M.map } end
    local n, places = text:match(pattern)
    if not n then return require("lib.lpq.formation").parse(text) or require("lib.lpq.tickets").parse(text) end
    if tonumber(n) <= 0 then return end
    if not by_name then
        by_name = require("lib.party_quest.combinations").index({ [M.map] = require("lib.lpq.board") })
    end
    local combo = by_name[places]
    if combo then return { kind = "wrong", map = M.map, group = combo.group, number = tonumber(n) } end
end

return M
