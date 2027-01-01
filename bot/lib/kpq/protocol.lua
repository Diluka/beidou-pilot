-- 只定义收件后驱动协作的队聊。给真人看的提示直接由各关发送。
local by_name = require("lib.party_quest.combinations").index(require("lib.kpq.boards"))
local M = {
    check = "废都准备报名，请队员确认等级。",
    level_ready = "废都等级符合要求，我准备好了。",
    leading = "这局废都我来自动带队，大家按题收集证书。",
    ready = "证书收齐了，我继续帮忙。",
    resume = "我已恢复组队任务，请同步一下本关进度。",
    coupon_stopped = "我退还证书时停了，还没换到通行许可证。请检查弹窗和背包，别重复丢证书。",
    delivered = "通行许可证已经由队长捡起。",
}
-- 只在收件时兼容旧版的整句，避免误把队友的协作通知当闲聊。
local fixed = {
    ["这局废都我来自动带队，大家按题收券。"] = "leading",
    ["优惠券收齐了，我继续帮忙。"] = "ready",
    ["我退券时停了，还没换证。请检查弹窗和背包，别重复丢券。"] = "coupon_stopped",
    ["通行证已经由队长捡起。"] = "delivered",
}
for kind, text in pairs(M) do fixed[text] = kind end

-- 从发送格式生成整句匹配，避免收件端另写一遍文案。
local function pattern(template)
    return "^" .. template:gsub("%%d", "(%%d+)"):gsub("%%s", "(.+)") .. "$"
end

M.gather = "我已到克鲁特身边，带了%d张通行许可证。"
M.handed = "我交的%d张通行许可证，队长已捡。"
M.invite = "%s，请把通行许可证交给我。"
M.landed = "通行许可证已落地，队长请捡第%d号物品。"
M.recheck = "请重报第%d号通行许可证的交接结果。"
M.recheck_member = "%s，请重报你交的通行许可证。"
M.wrong = "废都第%d次检查，%s不对，换一组。"
local function pass_message(template)
    local current = pattern(template)
    local legacy = current:gsub("通行许可证", "通行证")
    return function(text) return text:match(current) or text:match(legacy) end
end
local gather, handed = pass_message(M.gather), pass_message(M.handed)
local invite, landed, wrong = pass_message(M.invite), pass_message(M.landed), pattern(M.wrong)
local recheck, recheck_member = pattern(M.recheck), pattern(M.recheck_member)

function M.parse(text)
    if fixed[text] then return { kind = fixed[text] } end
    local count = tonumber(gather(text))
    if count and count <= 10 then return { kind = "gather", count = count } end
    count = tonumber(handed(text))
    if count and count > 0 and count <= 10 then return { kind = "handed", count = count } end
    local name = invite(text)
    if name then return { kind = "invite", name = name } end
    local object = tonumber(landed(text))
    if object then return { kind = "landed", object = object } end
    object = tonumber(text:match(recheck))
    if object then return { kind = "recheck", object = object } end
    name = text:match(recheck_member)
    if name then return { kind = "recheck", name = name } end
    local n, places = text:match(wrong)
    local combo = by_name[places]
    local number = tonumber(n)
    if combo and number > 0 then
        return { kind = "wrong", number = number, map = combo.map, group = combo.group }
    end
end

return M
