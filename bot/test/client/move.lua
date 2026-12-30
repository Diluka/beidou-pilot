local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:allow("move")
c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "拉克里斯", x = 95, y = 100 } }
c:start()
c:advance(500)
local move = c:command("move", { move_kind = "npc", target = "拉克里斯" })
assert(c:expect("move").keys[1] == "right")
assert(c:read("queue/done/" .. move) == "ok\n")
assert(not c:read("queue/move-results/" .. move), "受理不是到达")
local stale = c:command("move", { move_kind = "npc", target = "拉克里斯", session_id = "old" })
c:advance(200)
assert(c:read("queue/rejected/" .. stale) == "rejected=session_changed\n")
assert(c.held[1] == "right", "拒绝过期指令不能打断原移动")
local stop = c:command("stop")
assert(#c:expect("move", 2).keys == 0)
c:advance(500)
assert(c:read("queue/done/" .. stop) == "ok\n")
assert(c:count("move") == 2 and #c.held == 0)
assert(c:session("lib.movement.executor").control_released)
assert(c:read("queue/move-results/" .. move) == "rejected=cancelled\n")

-- 对照正常到达：只在观察到实际位置变化后返回成功。
local next_move = c:command("move", { move_kind = "npc", target = "拉克里斯" })
assert(c:expect("move", 3).keys[1] == "right")
c.character.x = 94
c:wait(function() return c:read("queue/move-results/" .. next_move) end)
assert(c:read("queue/move-results/" .. next_move) == "ok\n" and #c.held == 0)

-- 地图号经真实 Runtime 是浮点数，配置按十进制整数写入。同名异图和相似名称都不能命中。
local point = Client.new()
point:allow("move")
point:write("targets.conf", "101000000:point:东=10,100\n103000000:point:东边=10,100\n103000000:point:东=95,100\n")
point:start()
point:advance(500)
local go = point:command("move", { move_kind = "point", target = "东" })
point:advance(400)
assert(point:read("queue/done/" .. go) == "ok\n", point:read("queue/rejected/" .. go))
assert(point.held[1] == "right" and not point:read("queue/move-results/" .. go))
point.character.x = 95
point:wait(function() return point:read("queue/move-results/" .. go) == "ok\n" end)
point:enter(102000000, 95, 100)
local missing = point:command("move", { move_kind = "point", target = "东" })
point:advance(400)
assert(point:read("queue/rejected/" .. missing) == "rejected=target_not_found\n" and #point.held == 0)

-- 已使用浮点写法的旧配置仍可用。玩家编号也不能依赖显示名或浮点后缀。
point:write("targets.conf", "102000000.0:point:旧=10,100\n")
local legacy = point:command("move", { move_kind = "point", target = "旧" })
point:wait(function() return point:read("queue/done/" .. legacy) end)
point:wait(function() return point.held[1] == "left" end)
point.character.x = 10
point:wait(function() return point:read("queue/move-results/" .. legacy) == "ok\n" end)
point.scene.players = { { character_id = 123, name = "朋友", x = 95, y = 100 } }
point:advance(1100)
assert(point:read("targets.json"):find('"character_id":123,', 1, true), "CLI 预检需要整数编号")
local player = point:command("move", { move_kind = "player", target = "123" })
point:wait(function() return point.held[1] == "right" end)
assert(point:read("queue/done/" .. player) == "ok\n")

-- 重新进入同一张图也必须重建静态站位，不得沿用上次场景的门。
local scene = Client.new()
scene.terrain.portals = { { index = 1, name = "old", x = 10, y = 100 } }
scene:start()
scene:advance(1200)
assert(scene:read("targets.json"):find('"name":"old"', 1, true))
scene.terrain.portals = { { index = 2, name = "new", x = 95, y = 100 } }
scene:enter(scene.world.map_id, 10, 100)
scene:advance(400)
local targets = scene:read("targets.json")
assert(targets:find('"name":"new"', 1, true) and not targets:find('"name":"old"', 1, true))
scene.terrain.navigation = nil
scene:enter(scene.world.map_id, 10, 100)
local stale_gate = scene:command("move", { move_kind = "portal", target = "new" })
scene:advance(500)
assert(scene:read("queue/rejected/" .. stale_gate) == "rejected=targets_unavailable\n")
