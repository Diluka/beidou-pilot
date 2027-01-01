-- 检查点只保存可续接的业务进度；数字键经过原生返回值边界后是字符串。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local checkpoint = require("lib.kpq.checkpoint")
local combinations = require("lib.party_quest.combinations")
local board = require("lib.kpq.boards")[103000803]
local binding = { actor = 27, party = 5, roster = "3,16,27", generation = 7, started = 1 }
local controller = { controller = "main" }
local q = {
    map = 103000803,
    stage = {
        move = {},
        tried = {},
        group = board.order[2].mask,
        targets = { [3] = 3, [16] = 5, [27] = 6 },
        anchor = 0,
        wrong = 1,
        drawn = true,
    },
    gate = {},
    prize = {},
    transfer = {},
    received = {},
}
combinations.mark(q.stage.tried, board.groups[board.order[1].mask])
local saved = assert(checkpoint.capture(controller, q, binding))
assert(saved.puzzle.targets[27] == 6)
saved.puzzle.targets, saved.puzzle.tried = { ["3"] = 3, ["16"] = 5, ["27"] = 6 }, { ["1"] = saved.puzzle.tried[1] }
local fresh = { map = q.map }
checkpoint.restore({}, fresh, { checkpoint = saved })
assert(fresh.stage.group == board.order[2].mask and fresh.stage.targets[27] == 6 and fresh.stage.drawn)
assert(combinations.choose(board, fresh.stage.tried, 0).mask == fresh.stage.group)
q.stage.move.enter = 1
assert(not checkpoint.capture(controller, q, binding))
q.map, q.stage = 103000804, { pending = { [2] = true } }
saved = assert(checkpoint.capture(controller, q, binding))
fresh = { map = q.map }
checkpoint.restore({}, fresh, { checkpoint = saved })
assert(fresh.stage.pending[2] and not fresh.stage.pending[1] and not fresh.stage.pending[3])

for _, change in ipairs({
    function(v) v.dialog = { sent = true } end,
    function(v) v.stage.sharing = { sent = true } end,
    function(v) v.submitting = true end,
    function(v) v.transfer.turn = { id = 27 } end,
    function(v) v.gate.enter = 1 end,
    function(v) v.prize.talking = true end,
    function(v) v.prize.replied = 1 end,
}) do
    local progress = { map = 103000804, stage = {}, gate = {}, prize = {}, transfer = {}, received = {} }
    assert(checkpoint.capture(controller, progress, binding))
    change(progress)
    assert(not checkpoint.capture(controller, progress, binding))
end
print("废都检查点：站位、剩余楼层与不可重放事务通过")
