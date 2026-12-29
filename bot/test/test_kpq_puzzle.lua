package.path = "bot/?.lua;" .. package.path
local puzzle = require("lib.kpq.puzzle")
local parse = require("lib.kpq.protocol").parse
local positions = require("lib.kpq.positions")

-- 复现实测落点。夹具只模拟移动完成和原版回执，不向执行体提供答案。
local points = {
    [103000801] = {
        [0] = { -348, 100 },
        { -753, -25 },
        { -719, -264 },
        { -584, -255 },
        { -481, 25 },
        [9] = { -218, 100 },
    },
    [103000802] = {
        [0] = { 1186, -75 },
        { 678, -135 },
        { 861, -75 },
        { 1028, -135 },
        { 949, -195 },
        { 772, -195 },
        [9] = { 1331, -121 },
    },
    [103000803] = {
        [0] = { 1147, -75 },
        { 927, -234 },
        { 894, -182 },
        { 963, -182 },
        { 862, -130 },
        { 927, -130 },
        { 998, -130 },
        [9] = { 1331, -121 },
    },
}

local function party(map, count, human)
    local members = count == 3 and { 5, 10, 20 } or { 5, 10, 20, 30 }
    local crew = count == 3 and { 5, 20 } or { 5, 20, 30 }
    local team = { players = {}, bots = {}, wrong = 0, all = true, time = 0, told = {}, talks = 0, replies = 0 }
    team.messages = {}
    function team:place(id, number)
        local c = self.players[id]
        c.x, c.y = table.unpack(points[map][number])
        c.on_rope = map == 103000801 and number ~= 0 and number ~= 9
        c.on_ground = not c.on_rope
        if c.on_rope then
            c.physics = nil
        else
            c.physics = { velocity = { x = 0 } }
        end
    end
    for _, id in ipairs(members) do
        team.players[id] = { id = id }
        team:place(id, 0)
        if id ~= 10 or not human then
            local p = {}
            p.move = function(side) p.side = side end
            p.jump = function(value) p.jumping = value ~= false end
            local ctx = { tick = {}, game = { world = { map_id = map }, character = team.players[id], player = p } }
            local q = {
                leader = 10,
                is_leader = id == 10,
                bot_leader = not human,
                members = members,
                crew = crew,
                players = team.players,
                say = function(text)
                    assert(id == (human and 5 or 10))
                    local signal = parse(text)
                    if signal then
                        table.insert(team.messages, { id = id, signal = signal })
                    else
                        assert(human)
                        table.insert(team.told, text)
                    end
                end,
                talk = function(npc)
                    assert(id == 10 and npc == 9020001)
                    team.talks = team.talks + 1
                    if team.talks == 1 then return "嗨。欢迎来到第二阶段。" end
                    if team.last then return "传送门已经打开了！" end
                    return "看起来你还没有找到正确的绳子。"
                end,
                reply = function(action)
                    assert(id == 10 and action == "next")
                    if team.busy then return end
                    team.replies = team.replies + 1
                    return true
                end,
            }
            team.bots[id] = { ctx = ctx, q = q, s = {} }
        end
    end
    function team:tick(delta)
        self.time = self.time + delta
        local batch = self.messages
        self.messages = {}
        for id, bot in pairs(self.bots) do
            bot.q.messages = {}
            for _, msg in ipairs(batch) do
                if msg.id ~= id then table.insert(bot.q.messages, msg) end
            end
            bot.ctx.tick.time = self.time
            bot.q.wrong, bot.q.clear, bot.q.all = self.wrong, self.clear, self.all
            local status, reason = puzzle.step(bot.ctx, bot.s, bot.q)
            assert(not status, reason)
        end
    end
    function team:formation()
        local targets = self.bots[5].s.targets
        local sorted = {}
        for _, id in ipairs(members) do
            local goal = targets[id]
            for _, bot in pairs(self.bots) do
                assert(bot.s.targets[id] == goal)
            end
            assert((goal == 0) == (count == 4 and id == 10))
            self:place(id, goal)
            if goal ~= 0 then sorted[#sorted + 1] = goal end
        end
        table.sort(sorted)
        assert(#sorted == 3 and sorted[1] < sorted[2] and sorted[2] < sorted[3])
        return table.concat(sorted)
    end
    team:tick(0)
    team:tick(0.4)
    team:tick(0.1)
    assert(team.replies == (human and 0 or 1))
    return team
end

-- 同一轮站位，某端较晚看到队友到达，玩家在该端未满 0.45 秒时就点了检查。
for _, late in ipairs({ 5, 20 }) do
    local skew = party(103000801, 4, true)
    local original = skew:formation()
    local lag = skew.bots[late]
    lag.q.players =
        { [5] = skew.players[5], [10] = skew.players[10], [20] = skew.players[20], [30] = { x = -348, y = 100 } }
    skew:tick(0.1)
    lag.q.players = skew.players
    skew:tick(0.55)
    skew.wrong = 1
    skew:tick(0.1)
    skew:tick(0.5)
    assert((skew:formation() == original) == (late == 5))
    if late == 5 then
        skew:tick(1)
        skew.wrong = 2
        skew:tick(0.1)
        skew:tick(0.1)
        assert(skew:formation() ~= original)
    end
end

-- 队聊可早于本端特效；非指挥发言、别关的排除记录、同一条重放均不能代替检查。
local async = party(103000803, 4, true)
async:formation()
async:tick(0.1)
async:tick(1.1)
local captain, peer = async.bots[5], async.bots[20]
local initial = peer.s.group
captain.q.wrong = 1
assert(not puzzle.step(captain.ctx, captain.s, captain.q))
local report = assert(async.messages[1])
peer.q.messages = { report }
assert(not puzzle.step(peer.ctx, peer.s, peer.q))
assert(peer.s.group == initial)
peer.q.wrong, peer.q.messages = 1, {}
assert(not puzzle.step(peer.ctx, peer.s, peer.q))
assert(peer.s.group == captain.s.group and peer.s.group ~= initial)
local nextGroup = peer.s.group
peer.q.messages = {
    report,
    { id = 30, signal = parse("废都第2次检查，中层右桶、底层中桶、底层右桶不对，换一组。") },
    { id = 5, signal = parse("废都第2次检查，左上绳、右上绳、右下绳不对，换一组。") },
}
peer.q.wrong = 2
assert(not puzzle.step(peer.ctx, peer.s, peer.q))
assert(peer.s.group == nextGroup)

for map, n in pairs({ [103000801] = 4, [103000802] = 10, [103000803] = 20 }) do
    for count = 3, 4 do
        for _, human in ipairs({ true, false }) do
            local team = party(map, count, human)
            local seen = {}
            for i = 1, n do
                local key = team:formation()
                assert(not seen[key], "重复检查 " .. key)
                seen[key] = true
                local told = #team.told
                team.last = i == n
                team:tick(0.1)
                team:tick(0.05)
                team:tick(0.5)
                assert(team.talks == (human and 0 or i))
                team:tick(0.6)
                assert(team.talks == (human and 0 or i + 1))
                assert(#team.told == told + (human and 1 or 0))
                -- 错题可能先于关页，也可能滞后；连点不能越过下一组。
                if i % 2 == 1 then team:tick(0.1) end
                team.busy = true
                team.clear = team.last
                team.wrong = team.wrong + 2
                team:tick(0.1)
                team.busy = false
                team.wrong = team.wrong + 1
                team:tick(0.1)
                if not human then assert(team.replies == i + 1) end
                team:tick(0.5)
            end
            team.all = false
            for id in pairs(team.bots) do
                team:place(id, 9)
                team.bots[id].q.wait_gate = true
            end
            team:tick(0.1)
            team:tick(0.4)
            for _, bot in pairs(team.bots) do
                assert(bot.ctx.game.player.side == nil)
                bot.q.wait_gate = false
            end
            team:tick(0.1)
            for _, bot in pairs(team.bots) do
                assert(bot.ctx.game.player.side == "up")
            end
            team:tick(0.4)
            for _, bot in pairs(team.bots) do
                assert(bot.ctx.game.player.side == nil)
            end
        end
    end
end

-- 玩家选任意合法点时，持续用完所有含该点的组合才提示他换位。
for map, capacity in pairs({ [103000801] = 3, [103000802] = 6, [103000803] = 10 }) do
    for k = 1, #points[map] do
        local team = party(map, 3, true)
        team:place(10, k)
        team:tick(0.1)
        local seen = {}
        for _ = 1, capacity do
            assert(team.bots[5].s.targets[10] == k)
            local key = team:formation()
            assert(not seen[key])
            seen[key] = true
            team:tick(0.1)
            team:tick(1.1)
            team.wrong = team.wrong + 1
            team:tick(0.1)
            team:tick(0.5)
        end
        assert(team.bots[5].s.targets[10] ~= k)
        assert(team.told[#team.told]:find("换到"))
    end
end

-- 四人队长也计入判定；重叠、队员缺失、刚落地和桶面下方都不应计错换题。
local team = party(103000803, 4, true)
local first = team:formation()
for _, disturb in ipairs({
    function() team:place(10, 1) end,
    function() team:place(20, 4) end,
    function() team.all = false end,
    function() team.players[30].y = -127 end,
}) do
    disturb()
    team:tick(1.1)
    team.wrong = team.wrong + 1
    team:tick(0.1)
    team.all = true
    assert(team:formation() == first)
    team:tick(0.1)
    team.wrong = team.wrong + 1
    team:tick(0.1)
    team:tick(0.5)
    assert(team:formation() == first)
end
assert(positions.at(103000802, { x = 861, y = -72 }) == 0)
assert(positions.at(103000801, { x = -751, y = -25 }) == 0)
assert(positions.at(103000803, { x = 910, y = -236 }) == 1)

-- 关页后尚未见到错题特效，不重发检查请求、不换位。
local delay = party(103000802, 3, false)
local current = delay:formation()
delay:tick(0.1)
delay:tick(1.1)
delay:tick(0.1)
delay:tick(4)
assert(delay.talks == 2 and delay.replies == 2 and delay:formation() == current)
local leader = delay.bots[10]
leader.ctx.tick.time = delay.time + 2
local status, reason = puzzle.step(leader.ctx, leader.s, leader.q)
assert(status == "failed" and reason == "puzzle_result_missing")

-- 上绳先从同侧下绳上爬；绳上没有 velocity，改去别侧或过门应先下绳。
local ropes = party(103000801, 4, false)
local bot = ropes.bots[5]
local p = bot.ctx.game.player
ropes:place(5, 1)
local route = {}
positions.step(bot.ctx, route, 2)
assert(p.side == "up" and not p.jumping)
ropes:place(5, 2)
positions.step(bot.ctx, route, 2)
assert(p.side == nil)
positions.step(bot.ctx, route, 9)
assert(p.side == "down")

-- 木桶跨层短跳需要保留起跳边沿，腾空后反向制动，速度反向即松开。
local barrels = party(103000803, 4, false)
barrels:place(5, 4)
local ctx = barrels.bots[5].ctx
local keys, c = ctx.game.player, ctx.game.character
route = {}
positions.step(ctx, route, 2)
assert(keys.jumping and keys.side == "right")
ctx.tick.time = ctx.tick.time + 0.05
positions.step(ctx, route, 2)
assert(keys.jumping)
c.on_ground, c.physics.velocity.x = false, 85
ctx.tick.time = ctx.tick.time + 0.08
positions.step(ctx, route, 2)
assert(not keys.jumping and keys.side == "left")
c.physics.velocity.x = -2
positions.step(ctx, route, 2)
assert(keys.side == nil)

-- 木桶入口实测：贴着 x=798 阶壁起跳，腾空时 vx 仍是零。必须过墙后再撤方向。
for _, sample in ipairs({ { 798, 195, "left", -1 }, { 957, 465, "right", 1 } }) do
    route = {}
    c.x, c.y, c.on_ground, c.physics.velocity.x = sample[1], sample[2], true, 0
    positions.step(ctx, route, 4)
    assert(keys.jumping and keys.side == sample[3])
    c.on_ground, c.y = false, sample[2] - 17
    ctx.tick.time = ctx.tick.time + 0.03
    positions.step(ctx, route, 4)
    assert(not keys.jumping and keys.side == sample[3])
    c.x, c.y, c.physics.velocity.x = sample[1] + sample[4] * 3, sample[2] - 62, sample[4] * 9
    ctx.tick.time = ctx.tick.time + 0.35
    positions.step(ctx, route, 4)
    assert(keys.side == sample[3])
    c.y, c.on_ground = sample[2] - 60, true
    positions.step(ctx, route, 4)
    assert(not route.stair and not keys.jumping)
end

print("kpq puzzle ok")
