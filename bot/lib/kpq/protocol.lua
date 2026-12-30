-- 只定义收件后驱动协作的队聊。给真人看的提示直接由各关发送。
local combinations = require("lib.kpq.combinations")
local M = {
    check = "废都准备报名，请队员确认等级。",
    level_ready = "废都等级符合要求，我准备好了。",
    leading = "这局废都我来自动带队，大家按题收券。",
    ready = "优惠券收齐了，我继续帮忙。",
    resume = "我已恢复组队任务，请同步一下本关进度。",
    coupon_stopped = "我退券时停了，还没换证。请检查弹窗和背包，别重复丢券。",
    delivered = "通行证已经由队长捡起。",
}
local fixed = {}
for kind, text in pairs(M) do fixed[text] = kind end

-- 从发送格式生成整句匹配，避免收件端另写一遍文案。
local function pattern(template)
    return "^" .. template:gsub("%%d", "(%%d+)"):gsub("%%s", "(.+)") .. "$"
end

M.gather = "我已到克鲁特身边，带了%d张通行证。"
M.handed = "我交的%d张通行证，队长已捡。"
M.invite = "%s，请把通行证交给我。"
M.landed = "通行证已落地，队长请捡第%d号物品。"
M.wrong = "废都第%d次检查，%s不对，换一组。"
local gather, invite, landed, wrong = pattern(M.gather), pattern(M.invite), pattern(M.landed), pattern(M.wrong)
local handed = pattern(M.handed)

function M.parse(text)
    if fixed[text] then return { kind = fixed[text] } end
    local count = tonumber(text:match(gather))
    if count and count <= 10 then return { kind = "gather", count = count } end
    count = tonumber(text:match(handed))
    if count and count > 0 and count <= 10 then return { kind = "handed", count = count } end
    local name = text:match(invite)
    if name then return { kind = "invite", name = name } end
    local object = tonumber(text:match(landed))
    if object then return { kind = "landed", object = object } end
    local n, places = text:match(wrong)
    local combo = combinations.by_name[places]
    local number = tonumber(n)
    if combo and number > 0 then
        return { kind = "wrong", number = number, map = combo.map, group = combo.group }
    end
end

return M
