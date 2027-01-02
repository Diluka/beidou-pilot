local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
-- 先通过普通门换图，再从新场景远端接 Web 本图指令。旧门不能再次触发。
c:manage("travel")
c:allow("move")
c.world.instance_id = "mock-client"
c.terrain.portals = { { index = 3, name = "east", x = 60, y = 110, target_map_id = 101000000, type = 2 } }
c.character.x = 60
c:start(true)
c:advance(500)
c:command("move", { id = "travel", move_kind = "map", target = 101000000 })
local header = c:wait(function() return c:read("agent-routes.request") end)
c:write("agent-routes.result", header .. "G\t101000000\nL\t103000000\t101000000\teast\t60,110\t\nend\n")
c:wait(function() return c.held[1] == "up" end)
c:wait(function() return #c.held == 0 end)
-- 沿用跨图长路场景的 240 座平台和 80 架绳梯，去程需探索大量候选。
local nav = c.terrain.navigation
nav.platforms, nav.ropes, nav.walls = {}, {}, {}
nav.candidates = { walk = {}, step = {}, jumpup = {}, drop = {}, rope = {} }
local walk = nav.candidates.walk
for i = 1, 240 do
    local x = (i - 1) * 100
    nav.platforms[i] = {
        index = i,
        left = x,
        right = x + 100,
        open_left = true,
        open_right = true,
        segments = { x, x + 100, 100, 100 },
    }
    if i > 1 then
        for _, value in ipairs({ i, i - 1, x, x - 10, 0 }) do
            walk[#walk + 1] = value
        end
    end
    if i % 3 == 0 then nav.ropes[#nav.ropes + 1] = { index = i, x = x + 50, y1 = -80, y2 = 80, platforms = {} } end
end
nav.terrain_right = 24000
c.terrain.portals = {}
c.scene.npcs = {
    { object_id = 7, template_id = 9020000, name = "拉克里斯", x = 60, y = 100 },
    { object_id = 8, template_id = 9020001, name = "身边", x = 23990, y = 100 },
}
c:enter(101000000, 23990, 100)
c.character.job = 420
c.character.on_rope = false
c.character.movement = { max_speed = 125, max_jump_height = 77 }
c.character.buffs_status, c.character.buffs = "ok", {}
c:advance(1500)
assert(c:read("events.jsonl"):find('"request_id":"travel","status":"arrived"', 1, true))
local function to_npc(name) return c:command("move", { move_kind = "npc", target = name, source = "web" }) end
local function result(id) return c:read("queue/move-results/" .. id) end
local worker = c:session("lib.movement.executor").id
local before, start = c:count("move"), c.now
local move = to_npc("拉克里斯")
-- 降低帧率使规划本身跨过三秒；每拍有真实处理，尚未到达时不得结算。
for _ = 1, 60 do
    c:tick(240)
    assert(not result(move), result(move))
    if c.held[1] then break end
end
assert(c.now - start > 3000 and c.held[1] == "left" and c:count("move") == before + 1)
assert(c:read("events.jsonl"):find('"reason":"estimate_limit"', 1, true))
c.character.x = 60
assert(c:wait(function() return result(move) end) == "ok\n")
assert(#c.held == 0 and c:session(worker).control_released)

-- 已到达不动；取消或改派到当前所在位置，不能在旧的续算完成后偷偷重新出发。
before = c:count("move")
local arrived = to_npc("拉克里斯")
assert(c:wait(function() return result(arrived) end) == "ok\n")
c.character.x = 23990
for _, cancel in ipairs({ true, false }) do
    local old = to_npc("拉克里斯")
    c:advance(500)
    assert(c:read("queue/done/" .. old) == "ok\n" and not result(old))
    local next_id = cancel and c:command("stop") or to_npc("身边")
    c:advance(3500)
    assert(result(old) == (cancel and "rejected=cancelled\n" or "rejected=superseded\n"))
    assert(c:read("queue/done/" .. next_id) == "ok\n" and (cancel or result(next_id) == "ok\n"))
    assert(c:count("move") == before and #c.held == 0)
end

-- 实际落到目标平台后应改走同台短路；无需展开全图，往返估价仍然可用。
local shifted = to_npc("拉克里斯")
c:advance(500)
assert(not result(shifted) and #c.held == 0)
c.character.x = 10
c.character.movement.max_speed = 100
assert(c:expect("move", before + 1).keys[1] == "right")
assert(c:read("events.jsonl"):find('"total_ms":1000', 1, true))
c.character.x = 60
assert(c:wait(function() return result(shifted) end) == "ok\n")

-- 反复被打到另一个平台不再具备原搜索的起点，重算仍受原有重规划次数限制。
before = c:count("move")
c.character.x = 23990
local unstable = to_npc("拉克里斯")
for i = 1, 60 do
    c:tick(100)
    if result(unstable) then break end
    c.character.x = i % 2 == 0 and 23990 or 23890
end
assert(result(unstable) == "rejected=replan_limit\n" and c:count("move") == before)
assert(c:session(worker).status == "running" and c:session(worker).tick.overruns == 0)
