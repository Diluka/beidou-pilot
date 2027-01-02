local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:allow("move")
c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "拉克里斯", x = 95, y = 100 } }
c:start()
c:advance(500)
local move = c:command("move", { move_kind = "npc", target = "拉克里斯" })
assert(c:expect("move").keys[1] == "right")
assert(c:read("queue/done/" .. move) == "ok\n")
assert(c:read("state.json"):find('"activity":{"kind":"move","phase":"travel"}', 1, true))
assert(not c:read("queue/move-results/" .. move), "受理不是到达")
local stale = c:command("move", { move_kind = "npc", target = "拉克里斯", session_id = "old" })
c:advance(200)
assert(c:read("queue/rejected/" .. stale) == "rejected=session_changed\n")
assert(c.held[1] == "right", "拒绝过期指令不能打断原移动")
local stop = c:command("stop")
assert(#c:expect("move", 2).keys == 0)
c:advance(500)
assert(c:read("queue/done/" .. stop) == "ok\n")
assert(c:read("state.json"):find('"activity":{"kind":"idle","phase":"idle"}', 1, true))
assert(c:count("move") == 2 and #c.held == 0)
assert(c:session("lib.movement.executor").control_released)
assert(c:read("queue/move-results/" .. move) == "rejected=cancelled\n")

-- 对照正常到达：只在观察到实际位置变化后返回成功。
local next_move = c:command("move", { move_kind = "npc", target = "拉克里斯" })
assert(c:expect("move", 3).keys[1] == "right")
c.character.x = 94
c:wait(function() return c:read("queue/move-results/" .. next_move) end)
assert(c:read("queue/move-results/" .. next_move) == "ok\n" and #c.held == 0)

-- 玩家编号在参照物快照和移动指令中都按十进制整数匹配。
c.scene.players = { { character_id = 123, name = "朋友", x = 10, y = 100 } }
c:advance(1100)
assert(c:read("targets.json"):find('"character_id":123,', 1, true), "菜单需要整数编号")
local player = c:command("move", { move_kind = "player", target = "123" })
c:wait(function() return c.held[1] == "left" end)
assert(c:read("queue/done/" .. player) == "ok\n")

-- 同一场景中玩家刚刚离开，即便菜单还列着也不能走向旧坐标。
c.scene.players = {}
local missing = c:command("move", { move_kind = "player", target = "123" })
c:advance(400)
assert(c:read("queue/rejected/" .. missing) == "rejected=target_not_found\n")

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
