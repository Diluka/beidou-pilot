-- 同一关的分房共用库存报告。回主图集合后另记交接底数，不用收集途中的估计来丢票。
local handoff = require("lib.party_quest.handoff")
local cards = require("lib.lpq.cards")
local pool = require("lib.agent.goal_pool")
local M = {}
local prefix = "时空裂缝第%d关，"
local tickets = "我有%d张票。"
local rally = "票已收齐，请集合。"
local gather = "我已到集合点，带了%d张票。"
local repeat_gather = "请补报集合票数。"
local invite = "%s，请交票。"
local landed = "票已落地，请捡第%d号物品。"
local delivered = "队长已捡走我的%d张票。"

local function pattern(template) return "^" .. template:gsub("%%d", "(%%d+)"):gsub("%%s", "(.+)") .. "$" end

local header = pattern(prefix .. "%s")
local counts = { tickets = pattern(tickets), gather = pattern(gather), delivered = pattern(delivered) }
local receiver, object_id = pattern(invite), pattern(landed)

function M.parse(text)
    local number, body = text:match(header)
    local level = tonumber(number)
    if not cards[level] or #number ~= 1 then return end
    local target = cards[level].target
    if body == rally then return { kind = "rally", level = level } end
    if body == repeat_gather then return { kind = "repeat_gather", level = level } end
    for kind, format in pairs(counts) do
        local count = tonumber(body:match(format))
        if count and count <= target and (kind ~= "delivered" or count > 0) then
            return { kind = kind, level = level, count = count }
        end
    end
    local name = body:match(receiver)
    if name then return { kind = "invite", level = level, name = name } end
    local object = tonumber(body:match(object_id))
    if object and object > 0 and object <= 0xffffffff then
        return { kind = "landed", level = level, object = object }
    end
end

-- 按本关名册汇总；队聊可重发，只有本人背包决定自己的持有量。
function M.tally(s, q, me)
    if not s.stock then
        s.stock, s.gathered, s.received, s.early_receipt = {}, {}, {}, {}
    end
    for _, msg in ipairs(q.messages) do
        local id, signal = msg.id, msg.signal
        if id ~= me and signal.level == q.level then
            if signal.kind == "tickets" and not s.gathered[id] then
                s.stock[id] = signal.count
            elseif signal.kind == "rally" and q.bot_leader and id == q.leader then
                s.done = true
            elseif signal.kind == "gather" and not s.gathered[id] then
                s.gathered[id], s.stock[id] = signal.count, signal.count
                -- 回程加载漏了集合数，前一位交完的消息可能先到；只认与补报相符的确认。
                if s.early_receipt[id] == signal.count then
                    s.received[id], s.stock[id] = true, 0
                end
            elseif signal.kind == "delivered" and id ~= q.leader then
                if not s.gathered[id] then
                    s.early_receipt[id] = signal.count
                elseif s.gathered[id] == signal.count then
                    s.received[id], s.stock[id] = true, 0
                end
            end
        end
    end
    s.stock[me] = q.passes
    -- 队长可能先看到入包、后收到交接确认；当前这一叠不可在两人名下重复计算。
    local incoming = q.is_leader and s.turn and s.turn.id
    local total = 0
    for _, id in ipairs(q.members) do
        if id ~= incoming then total = total + (s.stock[id] or 0) end
    end
    if total >= q.target then s.done = true end
    return total, s.done == true
end

-- 只排待同步的需求。发送时才取当前库存或已冻结的集合数，不改已进发件箱的消息。
function M.sync(s, q, me, now)
    if q.clear then return end
    s.goals = s.goals or pool.new()
    local count = s.gathered[me]
    local reply, missing
    if count and now >= (s.next_reply or 0) then
        for _, msg in ipairs(q.messages) do
            if msg.id ~= me and msg.signal.level == q.level and msg.signal.kind == "repeat_gather" then
                reply = true
                break
            end
        end
    end
    if count and q.all and not s.finished and not s.turn and (s.requests or 0) < 3 then
        s.next_request = s.next_request or now + 5
        for _, id in ipairs(q.members) do
            if (q.bot_leader or id ~= q.leader) and not s.gathered[id] then
                missing = true
                break
            end
        end
    end
    local changed = not count and q.passes and ((s.reported or 0) ~= q.passes or (s.refresh and q.passes > 0))
    pool.update(s.goals, "reply", reply, pool.URGENT)
    pool.update(s.goals, "request", missing, pool.NORMAL, missing and now < s.next_request and "request_cooldown")
    pool.update(s.goals, "report", changed, pool.BACKGROUND,
        not q.collect_done and now < (s.next_report or 0) and "report_cooldown")
    local goal = pool.first(s.goals)
    if not goal then return end
    pool.remove(s.goals, goal.id)
    if goal.id == "reply" then
        s.next_reply = now + 3
        return gather:format(count)
    elseif goal.id == "request" then
        s.requests, s.next_request = (s.requests or 0) + 1, now + 8
        return repeat_gather
    end
    s.reported, s.next_report, s.refresh = q.passes, now + 1, nil
    return tickets:format(q.passes)
end

function M.observe(ctx, s, q)
    local me, now = ctx.game.character.id, ctx.tick.time
    s.prefix = s.prefix or prefix:format(q.level)
    q.total, q.collect_done = M.tally(s, q, me)
    q.gathered, q.received = s.gathered, s.received
    -- 分房期间可能错过队聊；本人换图或队员重聚后补报。连续拾取时合并为最新值。
    if s.scene ~= q.scene or (q.all and not s.all) then s.refresh = true end
    s.scene, s.all = q.scene, q.all
    local sync = M.sync(s, q, me, now)
    if sync then q.say(s.prefix .. sync) end
    if not s.gathered[me] and q.passes and not q.clear and q.is_leader and q.collect_done and not s.announced then
        q.say(s.prefix .. rally)
        s.announced = true
    end
end

function M.step(ctx, s, q)
    local me = ctx.game.character.id
    local map = 922010000 + q.level * 100
    local item = q.card.item
    if not q.target or ctx.game.world.map_id ~= map or q.map ~= map or q.item ~= item or q.target ~= q.card.target then
        return "failed", "handoff_state"
    end
    if q.clear or s.finished then return end
    -- team.observe 的 all 仅说明队员齐了，不保证场内只有队员。
    if q.all and #ctx.game.scene.players ~= #q.crew then return "failed", "handoff_unexpected_player" end
    if not s.gathered[me] then
        if not q.all or not q.passes or q.hold then return end
        if q.passes > q.target then return "failed", "handoff_count" end
        s.gathered[me] = q.passes
        q.say(s.prefix .. gather:format(q.passes))
        s.rules =
            { map = map, item = item, target = q.target, invite = s.prefix .. invite, landed = s.prefix .. landed }
    end
    local result, reason = handoff.step(ctx, s, q)
    if result == "delivered" then
        s.finished = true
        if s.gathered[me] > 0 then q.say(s.prefix .. delivered:format(s.gathered[me])) end
    else
        return result, reason
    end
end

return M
