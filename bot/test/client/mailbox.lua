-- 真实文件槽、当前会话与实战目标。读回模板聚合和筛选结果，不伪造调度事实。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:manage("hunt")
c:allow("move", "skill")
c.character.job, c.character.level, c.character.magic_origin_is_caster = 212, 150, true
c.character.skills = {
    ["2001005"] = { level = 20, name = "魔法双击", resource = { mpCon = 20, mad = 40, attackCount = 2 } },
    ["2111002"] = { level = 1, name = "末日烈焰", resource = { mpCon = 30, mad = 60, mobCount = 6 } },
    ["4101004"] = { level = 1, name = "轻功", resource = { mpCon = 5 } },
}
c.world.facing = "Right"
c.terrain.monster_spawns =
    { { template_id = 100101, name = "蓝蜗牛" }, { template_id = 100101 }, { template_id = 100100 } }
c.terrain.portals = { { index = 1, name = "east", x = 95, y = 100, target_name = "城镇" } }
c.scene.npcs = { { object_id = 3, name = 'A\n"B', x = 30, y = 100 } }
c.scene.monsters = {
    {
        object_id = 7,
        template_id = 100100,
        name = "蜗牛",
        x = 60,
        y = 100,
        active = true,
        hp_percent = 100,
        attack_rect = { left = 44, right = 76, top = 60, bottom = 100 },
    },
    { object_id = 8, template_id = 100100, x = 90, y = 100, active = true },
    { object_id = 9, template_id = 100101, x = 50, y = 100, active = false },
}
c:start()
c:advance(500)
local text = assert(c:read("targets.json"))
for _, fragment in ipairs({
    'A\\n\\"B',
    '"object_id":7',
    '"name":"east"',
    '"auto_skill_id":2001005',
    '"auto_area_skill_id":2111002',
    '"count":2,"name":"蜗牛"',
    '"count":0,"name":"蓝蜗牛"',
}) do
    assert(text:find(fragment, 1, true), fragment .. ": " .. text)
end
assert(not text:find('"id":4101004', 1, true))
local current = c:command("move", { move_kind = "portal", target = "east" })
assert(c:expect("move").keys[1] == "right")
local function refused(kind, fields, reason)
    local id = c:command(kind, fields)
    local reply = c:wait(function() return c:read("queue/rejected/" .. id) end)
    assert(reply == "rejected=" .. reason .. "\n", reply)
    assert(not c:read("queue/move-results/" .. current) and c.held[1] == "right")
end
refused("move", { move_kind = "portal", target = "east", character_id = 43 }, "character_changed")
refused("hunt", { map_id = 1, mob_ids = "100100" }, "map_changed")
refused("hunt", { skill_id = 2111002 }, "skill_kind_mismatch")
refused("hunt", { area_skill_id = 2001005 }, "skill_kind_mismatch")
refused("hunt", { area_skill_id = 2321008 }, "skill_not_learned")
refused("hunt", { ttl = 1, created_ms = (os.time() - 1) * 1000 }, "expired")
refused("combat", { mode = "objects", object_ids = "7", skill_id = 4001344 }, "skill_not_learned")

local ids = {}
for i = 1, 32 do
    ids[i] = 2147483648 - i
end
local maximum = table.concat(ids, ",")
for _, field in ipairs({ "", "001", "1,,2", "1,1", maximum .. ",1" }) do
    refused("hunt", { map_id = c.world.map_id, mob_ids = field }, "invalid_mob_ids")
end
for _, skill in ipairs({ 0, 1.5, 2147483648 }) do
    refused("hunt", { area_skill_id = skill }, "invalid_skill")
end
refused("combat", { area_skill_id = 2111002 }, "unknown_field")
refused("move", { area_skill_id = 2111002 }, "unknown_field")
c.scene.monsters[1].template_id = ids[1]
local request = c:command("combat", {
    id = ("r"):rep(32),
    mode = "area_single",
    mob_ids = maximum,
    map_id = c.world.map_id,
    region_left = 10,
    region_right = 100,
    region_top = 10,
    region_bottom = 160,
    skill_id = 2001005,
    hp_floor = 0.3,
})
local cast = c:expect("skill")
assert(cast.skill_id == 2001005 and c:read("queue/done/" .. request) == "ok\n")
assert(c:read("queue/move-results/" .. current) == "rejected=superseded\n")
c:dispatch(cast)
c.scene.monsters = {}
c:advance(500)
assert(c:read("queue/move-results/" .. request) == "ok\n")

-- 同拍收到旧主控或另一角色的指令时，不能覆盖新主控的合法指令。
local next_move = c:command("move", { move_kind = "portal", target = "east", created_ms = 1 })
local stale = {}
for _, kind in ipairs({ "follow", "status", "kpq" }) do
    stale[c:command(kind, { source = "web", session_id = "old", character_id = c.character.id, created_ms = 2 })] =
        "session_changed"
    stale[c:command(kind, { source = "web", session_id = c.id, character_id = 43, created_ms = 2 })] =
        "character_changed"
end
local status = c:command("status", { source = "web", session_id = c.id, character_id = c.character.id })
c:wait(function() return c:read("queue/done/" .. status) == "ok\n" end)
for id, reason in pairs(stale) do
    assert(c:read("queue/rejected/" .. id) == "rejected=" .. reason .. "\n")
end
assert(c:read("queue/done/" .. next_move) == "ok\n")
current = next_move
assert(c:expect("move").keys[1] == "right")
refused("follow", { source = "web", session_id = c.id }, "command_identity_missing")
refused("status", { source = "web" }, "command_identity_missing")
