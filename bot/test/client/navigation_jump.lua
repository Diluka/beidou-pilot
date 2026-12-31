local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local map = dofile(BOT_ROOT .. "/test/fixtures/map_10000.lua")

local function move(x, y, target_x, target_y)
    local c = Client.new()
    c.world.map_id, c.terrain.navigation = map.map_id, map.navigation
    c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "目标", x = target_x, y = target_y } }
    local a, p = c.character, c.character.physics
    a.movement = { max_speed = 125, max_jump_height = 77.00625 }
    a.x, a.y, a.on_rope = x, y, false
    p.x, p.y, p.on_ground, p.update_id = x, y, true, 1
    c:allow("move", "jump")
    c:start()
    c:advance(500)
    local id = c:command("move", { move_kind = "npc", target = "目标" })
    return c, "queue/move-results/" .. id
end

local function sample(c, x, y, vx, vy, grounded, display_y)
    local a, p = c.character, c.character.physics
    a.x, a.y, a.on_ground = x, display_y or y, grounded
    p.update_id, p.x, p.y, p.on_ground = p.update_id + 1, x, y, grounded
    p.velocity = { x = vx, y = vy }
    c:advance(80)
end

-- 10000 的 13→3 直上跳以 x=630 为中心。没有支撑编号时必须看到三次独立的稳定物理更新。
for _, retry in ipairs({ false, true }) do
    local c, path = move(633, 425, 690, 365)
    if retry then
        c.character.action_idle = false
        for _ = 1, 4 do
            sample(c, 633, 425, 0, 0, true)
        end
        assert(c:count("jump") == 0, "动作锁内不能起跳")
        c.character.action_idle = true
        sample(c, 633, 425, 80, 0, true)
        assert(c:count("jump") == 0, "横向滑行尚未结束")
        sample(c, 633, 425, 0, 0, true)
    end
    c:advance(320)
    assert(c:count("jump") == 0, "重复发布同一次物理更新不能视为站稳")
    sample(c, 633, 425, 0, 0, true)
    assert(c:count("jump") == 0, "无支撑编号时两次更新不足以起跳")
    sample(c, 633, 425, 0, 0, true)
    c:dispatch(c:expect("jump"))
    sample(c, 633, 394, 0, -435, false)
    c:advance(300)

    if retry then
        -- 落回起跳层：在安全窗 622..638 内从中心右侧移到左侧，不能只改重试计数。
        for _ = 1, 4 do
            sample(c, 633, 425, 0, 0, true)
        end
        assert(c:count("jump") == 1 and c.held[1] == "left", "原地重跳前应向另一侧调整")
        sample(c, 630, 425, -80, 0, true)
        assert(c:count("jump") == 1)
        for _ = 1, 3 do
            sample(c, 625, 425, 0, 0, true)
        end
        c:dispatch(c:expect("jump", 2))
        assert(#c.held == 0, "换位后仍应直上跳")
        sample(c, 625, 394, 0, -435, false)
        c:advance(300)
    end

    -- 显示仍在平台上方 30px，物理脚点已经落台；应结束跳跃，沿目标层向右补走。
    sample(c, retry and 625 or 633, 365, 0, 0, true, 335)
    c:wait(function() return c.held[1] == "right" end)
    local log = c:read("events.jsonl")
    assert(log:find("agent/movement/edge_done") and not log:find("agent/movement/replan"))
    assert(not c:read(path))
    sample(c, 690, 365, 0, 0, true)
    assert(c:wait(function() return c:read(path) end) == "ok\n")
    assert(c:count("jump") == (retry and 2 or 1) and #c.held == 0)
end

-- 4→10 是普通横跳。跨过 1344..1356 的缺口时可反推制动，但不能因没有脚下投影就撤掉方向。
do
    local c, path = move(1236, 365, 1375, 485)
    assert(c:expect("move").keys[1] == "right")
    -- 助跑中必须持续观测到行走，不能用瞬移到起跳窗的单拍替代。
    sample(c, 1316, 365, 125, 0, true)
    sample(c, 1326, 365, 125, 0, true)
    assert(c:count("jump") == 0)
    sample(c, 1336, 365, 125, 0, true)
    c:dispatch(c:expect("jump"))
    sample(c, 1340, 348, 125, -495, false)
    sample(c, 1348, 319, 125, -360, false)
    assert((c.held[1] == "left" or c.held[1] == "right") and not c:read(path))
    sample(c, 1375, 485, 0, 0, true)
    assert(c:wait(function() return c:read(path) end) == "ok\n")
    assert(c:count("jump") == 1 and #c.held == 0)
end
