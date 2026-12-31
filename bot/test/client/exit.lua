local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:manage("party", "chat", "travel")
c:allow("move", "whisper")
c.world.map_id = 103000890
c.character.x, c.character.y = -671, 153
c.character.party = { status = "none" }
c:start()
c:advance(500)
local function follow(name)
    local n = c:count("whisper") + 1
    c.inbox = {
        {
            id = "follow" .. n,
            sender = name,
            text = "#跟随",
            channel = "whisper",
            created_ms = os.time() * 1000,
        },
    }
    assert(c:expect("whisper", n).text == "跟随请求已受理：" .. name)
end
follow("队长")
assert(c:expect("move").keys[1] == "left")
local old = c:session("lib.kpq.run").id
c:enter(103000805, 567, 165)
c:advance(600)
c:expect_failure(old, "unexpected_map")
assert(c:session(old).control_released and #c.held == 0)
assert(not c:read("follow-find.request"))

-- 再次回到退场图，途中切换跟随对象不能创建第二笔回城请求。
c:enter(103000890, -671, 153)
c:advance(400)
follow("队长")
c:wait(function() return c.held[1] == "left" end)
local worker = c:session("lib.kpq.run").id
assert(worker ~= old)
follow("队友")
assert(c:session("lib.kpq.run").id == worker)
c.scene.players = { { character_id = 33, name = "队友", x = 35, y = 100 } }
c:enter(103000000, 10, 100)
c:advance(1200)
local done = c:session(worker)
assert(done.return_reason == "returned" and done.control_released and not c:session("lib.kpq.run"))
assert(c:read("targets.json"):match('"follow":{[^}]*"target":"队友"') and not c:read("follow-find.request"))
