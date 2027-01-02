-- 本人按已学技能和实装报到。其他玩家的外观和名牌不能证明可瞬移、隐身或远射。
local M = {}
local titles = {
    mage = "瞬移法师",
    magic = "魔法攻击",
    bow = "远程弓手",
    throw = "隐身投手",
    thief = "隐身飞侠",
    ranged = "远程投手",
    physical = "物理攻击",
}
local replies = {}
for kind, label in pairs(titles) do
    replies[label] = kind
end

function M.duty(game)
    local c, inv = game.character, game.inventory
    if not c.skills_complete or not c.job or inv.status ~= "ok" or not inv.checksums_valid or not inv.equipped then
        return
    end
    local function learned(id, level)
        local skill = c.skills[tostring(id)]
        return skill and skill.level >= (level or 1)
    end
    local weapon
    for _, item in ipairs(inv.equipped) do
        if item.slot == -11 and item.item_id then weapon = item.item_id // 10000 end
    end
    if not weapon then return end
    if c.job // 100 == 2 or c.job // 100 == 12 then
        if learned(2101002, 15) or learned(2201002, 15) or learned(2301001, 15) or learned(12101003, 15) then
            return "mage"
        end
        return "magic"
    end
    local stealth = learned(4001003, 3) or learned(14001003, 2)
    if weapon == 145 or weapon == 147 then
        local shooter = require("lib.lpq.boss").shooter(game)
        if shooter then return stealth and shooter == "ranged" and "throw" or shooter end
    end
    return stealth and "thief" or "physical"
end

local function stage(level) return level == 1 and "首关" or ("第%d关"):format(level) end

function M.report(kind, level)
    local prefix = level and stage(level) .. "报到" or "准备就绪"
    return "时空裂缝" .. prefix .. "，我是" .. titles[kind] .. "。"
end

function M.parse(text)
    local label = text:match("^时空裂缝准备就绪，我是(.+)。$")
    if replies[label] then return { kind = "ready", duty = replies[label] } end
    local title, body = text:match("^时空裂缝(.-关)(.+)$")
    if not title then return end
    local level = title == "首关" and 1 or tonumber(title:match("^第([2-9])关$"))
    if not level then return end
    if body == "，请补报分工。" then return { kind = "repeat_duty", level = level } end
    local duty = replies[body:match("^报到，我是(.+)。$")]
    if duty then return { kind = "duty", duty = duty, level = level } end
end

-- 选择只依赖可信名册的顺序，不依赖谁的队聊先到。弓手优先打鼠，飞侠可以兼任。
function M.assign(workers, duties, level)
    local roles = {}
    for _, id in ipairs(workers) do
        local duty = duties[id]
        if not duty then return nil, "lpq_member_not_ready" end
        if duty == "mage" then roles.mage = roles.mage or id end
        if duty == "thief" or duty == "throw" then roles.thief = roles.thief or id end
        if duty == "bow" then roles.bow = roles.bow or id end
        if duty == "throw" or duty == "ranged" then roles.ranged = roles.ranged or id end
        if duty == "physical" then roles.physical = roles.physical or id end
    end
    roles.ranged = roles.bow or roles.ranged
    roles.physical = roles.physical or roles.thief or roles.ranged
    if level <= 5 and not roles.mage then return nil, "room_mage_missing" end
    if level <= 5 and not roles.thief then return nil, "room_thief_missing" end
    if not roles.ranged then return nil, "lpq_ranged_missing" end
    return roles
end

-- 入场重新报到，玩家带队时也能按同一名册分配子房间。晚入者可以请求补报，
-- 已开始清怪的人只重发原分工，不重新选人。
function M.meet(ctx, s, q)
    local now, me = ctx.tick.time, ctx.game.character.id
    local repeat_duty = false
    q.duties = q.duties or {}
    for _, msg in ipairs(q.messages) do
        if msg.signal.kind == "duty" then q.duties[msg.id] = msg.signal.duty end
        if msg.signal.kind == "repeat_duty" then repeat_duty = true end
    end
    if s.roles and not repeat_duty then return true end
    if not q.duties[me] then q.duties[me] = s.duty or q.all and M.duty(ctx.game) end
    if q.duties[me] and (not q.reported or repeat_duty and now - q.reported > 2) then
        q.say(M.report(q.duties[me], q.level))
        q.first_report = q.first_report or now
        q.reported = now
    end
    if s.roles then return true end
    q.phase = "formation"
    if now - q.start > 30 then return nil, "lpq_member_not_ready" end
    if not q.all or not q.reported then return end
    -- 大厅确认不代表本轮由托管队长带队。本关全员可见后留一轮补报时间，
    -- 只有队长实际报到才把他纳入清场和交接名册。
    local bot_leader = q.duties[q.leader] ~= nil
    local workers = bot_leader and q.members or q.crew
    local roles, reason = M.assign(workers, q.duties, q.level)
    if not bot_leader and now - q.first_report < 10 or reason == "lpq_member_not_ready" then
        if now - (q.requested or q.first_report) >= 5 then
            q.say("时空裂缝" .. stage(q.level) .. "，请补报分工。")
            q.requested = now
        end
        return
    end
    if reason then return nil, reason end
    s.roles, s.workers, s.bot_leader, s.duty = roles, workers, bot_leader, q.duties[me]
    q.roles, q.workers, q.bot_leader = roles, workers, bot_leader
    return true
end

return M
