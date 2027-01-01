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
    if not c.skills_complete or not c.job or inv.status ~= "ok" or not inv.checksums_valid then return end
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
    if weapon == 145 and learned(3000002, 8) and (learned(3001004) or learned(3001005)) then return "bow" end
    if weapon == 147 and learned(4000001, 8) and learned(4001344) then return stealth and "throw" or "ranged" end
    return stealth and "thief" or "physical"
end

function M.report(kind, lobby)
    return (lobby and "时空裂缝准备就绪，我是" or "时空裂缝首关报到，我是")
        .. titles[kind]
        .. "。"
end

function M.parse(text)
    local label = text:match("^时空裂缝准备就绪，我是(.+)。$")
    local duty = replies[label or text:match("^时空裂缝首关报到，我是(.+)。$")]
    if duty then return { kind = label and "ready" or "duty", duty = duty } end
end

-- 选择只依赖可信名册的顺序，不依赖谁的队聊先到。弓手优先打鼠，飞侠可以兼任。
function M.assign(workers, duties)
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
    if not roles.mage then return nil, "room_mage_missing" end
    if not roles.thief then return nil, "room_thief_missing" end
    if not roles.ranged then return nil, "lpq_ranged_missing" end
    return roles
end

-- 入场重新报到，玩家带队时也能按同一名册分配子房间。晚入者可以请求补报，
-- 已开始清怪的人只重发原分工，不重新选人。
function M.meet(ctx, s, q, protocol)
    local now, me = ctx.tick.time, ctx.game.character.id
    local repeat_duty = false
    q.duties = q.duties or {}
    for _, msg in ipairs(q.messages) do
        if msg.signal.kind == "duty" then q.duties[msg.id] = msg.signal.duty end
        if msg.signal.kind == "repeat_duty" then repeat_duty = true end
    end
    if not q.duties[me] and q.all then q.duties[me] = M.duty(ctx.game) end
    if q.duties[me] and (not q.reported or repeat_duty and now - q.reported > 2) then
        q.say(M.report(q.duties[me], false))
        q.reported = now
    end
    if s.roles then return true end
    q.phase = "formation"
    if now - q.start > 30 then return nil, "lpq_member_not_ready" end
    if not q.all or not q.reported then return end
    local workers = q.bot_leader and q.members or q.crew
    local roles, reason = M.assign(workers, q.duties)
    if reason == "lpq_member_not_ready" then
        if now - (q.requested or q.reported) > 5 then
            q.say(protocol.repeat_duty)
            q.requested = now
        end
        return
    end
    if reason then return nil, reason end
    s.roles, s.workers = roles, workers
    q.roles, q.workers = roles, workers
    return true
end

return M
