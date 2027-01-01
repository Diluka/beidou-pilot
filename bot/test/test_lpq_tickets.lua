package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local tickets = require("lib.lpq.tickets")

-- 收集关号与本关实际要求；第九关的首领凭证不是第七关剩下的票。
for level, target in pairs({ [1] = 25, [2] = 15, [3] = 32, [4] = 6, [5] = 24, [7] = 3, [9] = 1 }) do
    local report = "时空裂缝第%d关，我有%d张票。"
    local signal = assert(tickets.parse(report:format(level, target)))
    assert(signal.kind == "tickets" and signal.level == level and signal.count == target)
    assert(not tickets.parse(report:format(level, target + 1)))
end
for _, text in ipairs({
    "时空裂缝第6关，我有1张票。",
    "时空裂缝第8关，我有1张票。",
    "时空裂缝第1关，我有-1张票。",
    "时空裂缝第1关，队长已捡走我的0张票。",
    "时空裂缝第1关，票已落地，请捡第0号物品。",
    "时空裂缝第1关，票已落地，请捡第4294967296号物品。",
    "时空裂缝第1关，我有1张票。等等",
    "我已到集合点，带了3张票。",
}) do
    assert(not tickets.parse(text), text)
end
local invite = assert(tickets.parse("时空裂缝第5关，小明，请交票。"))
assert(invite.kind == "invite" and invite.name == "小明" and invite.level == 5)
local landed = assert(tickets.parse("时空裂缝第9关，票已落地，请捡第93号物品。"))
assert(landed.kind == "landed" and landed.object == 93 and landed.level == 9)

-- 纯队聊账本：跨房间保留各人最新报告，重复回报不累加，旧关、名册外及自己的回声不计。
local function message(id, text) return { id = id, signal = assert(tickets.parse(text)) } end
local book = {}
local q = { members = { 11, 12, 13, 14, 15 }, leader = 11, bot_leader = true, level = 4, target = 6, passes = 1 }
q.messages = {
    message(11, "时空裂缝第4关，我有1张票。"),
    message(13, "时空裂缝第4关，我有1张票。"),
    message(13, "时空裂缝第4关，我有2张票。"),
    message(13, "时空裂缝第4关，我有2张票。"),
    message(14, "时空裂缝第3关，我有32张票。"),
    message(15, "时空裂缝第4关，票已收齐，请集合。"),
    message(16, "时空裂缝第4关，我有6张票。"),
    message(12, "时空裂缝第4关，我有6张票。"),
}
local total, done = tickets.tally(book, q, 12)
assert(total == 4 and not done)
q.passes, q.messages = nil, { message(11, "时空裂缝第3关，票已收齐，请集合。") }
total, done = tickets.tally(book, q, 12)
assert(total == 3 and not done)
q.messages = { message(11, "时空裂缝第4关，票已收齐，请集合。") }
q.bot_leader = false
assert(not select(2, tickets.tally(book, q, 12)))
q.bot_leader = true
assert(select(2, tickets.tally(book, q, 12)))

-- 冻结集合数后，队长入包与本人扣减不改变交接顺序，不能把不匹配的回执算作已交。
book, q.passes = {}, 4
q.messages = { message(13, "时空裂缝第4关，我已到集合点，带了2张票。") }
total, done = tickets.tally(book, q, 12)
assert(total == 6 and done and book.gathered[13] == 2)
q.passes = 0
q.messages = {
    message(13, "时空裂缝第4关，我有0张票。"),
    message(13, "时空裂缝第4关，队长已捡走我的1张票。"),
    message(14, "时空裂缝第4关，队长已捡走我的2张票。"),
}
total, done = tickets.tally(book, q, 12)
assert(total == 2 and done and not book.received[13] and not book.received[14])
q.messages = { message(13, "时空裂缝第4关，队长已捡走我的2张票。") }
total, done = tickets.tally(book, q, 12)
assert(total == 0 and done and book.received[13] and book.gathered[13] == 2)

-- 队长已拿齐不要求其他人有票，交接未确认时不能重复计入正在转手的一叠。
book, q.is_leader, q.passes, q.messages = {}, true, 6, {}
total, done = tickets.tally(book, q, 11)
assert(total == 6 and done)
book, q.passes = {}, 4
q.messages = { message(13, "时空裂缝第4关，我已到集合点，带了2张票。") }
assert(tickets.tally(book, q, 11) == 6)
book.turn, q.passes, q.messages = { id = 13 }, 6, {}
assert(tickets.tally(book, q, 11) == 6)
