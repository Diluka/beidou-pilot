-- 分区只从主控公开的目标、地形和队伍身份认领，不向调度器或执行体注入回执。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c, goal, terrain
local function state() return assert(c:read("state.json")) end
local function applied(result)
    return c:wait(function()
        local ack = state():match('"applied":(%b{})')
        return ack and ack:find('"result":"' .. result .. '"', 1, true) and ack
    end)
end
local function issue(phase, revision, fields, extra)
    local ms = os.time() * 1000
    local packet = ([[party_id=37
party_generation=6
participants=42,102
bot_id=dev/Bot
session_id=%s
character_id=42
request_id=hunta
goal_id=%s
map_id=103000000
scene_generation=1
epoch=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
generation=4
revision=%d
phase=%s
issued_ms=%d
lease_until_ms=%d
]]):format(c.id, goal, revision, phase, ms, ms + 8000)
    local band = phase == "active" and "x_max=150\nassist_px=20\n" or "x_max=0\nassist_px=0\n"
    c:write("coord.conf", packet .. (fields or "schema=2\nx_min=0\nx_max_inclusive=0\n" .. band) .. (extra or ""))
end
local function hold(check_invalid)
    c = Client.new()
    c:manage("hunt", "coordination")
    c.character.party = { status = "joined", id = 37, generation = 6, member_ids = { 42, 102, 9 }, leader_id = 9 }
    c.scene.players = { { character_id = 102, x = 80, y = 100, name = "Alice" } }
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    c.inventory.equipped = { { slot = -11, item_id = 1372016 } }
    c:start()
    c:advance(500)
    c:command("hunt", { id = "hunta" })
    c:wait(function() return state():find('"eligible":true', 1, true) end)
    assert(c:read("queue/done/hunta") == "ok\n")
    goal = assert(state():match('"goal_id":"([^"]+)"'))
    terrain = assert(state():match('"terrain_version":"([^"]+)"'))
    assert(state():find('"party_member_ids":[42,102,9]', 1, true) and state():find('"visible_ids":[102]', 1, true))
    if check_invalid then
        for _, extra in ipairs({ "advisory=1", "unknown=1", "schema=2" }) do
            issue("hold", 1, nil, extra)
            c:advance(1100)
            assert(state():find('"applied":null', 1, true))
        end
    end
    issue("hold", 1)
    assert(applied("hold"):find('"participants":"42,102"', 1, true))
    assert(c:session("lib.movement.executor").control_released and c:session("lib.combat.executor").control_released)
end

hold(true)
issue("active", 2)
assert(applied("active"):find('"x_max":150', 1, true))
issue("active", 3)
c:wait(function() return applied("active"):find('"revision":3', 1, true) end)
c:write("coord.conf", "incomplete")
c:advance(1100)
assert(applied("active"):find('"revision":3', 1, true))
issue("release", 4)
assert(applied("released"):find('"revision":4', 1, true))
assert(state():find('"eligible":true', 1, true))

for _, reason in ipairs({ "identity_changed", "safety_exit", "lease_expired", "bounds_conflict", "local_override" }) do
    hold()
    local platform = "schema=3\nterrain_version=" .. terrain .. "\nplatforms=1:0:95\n"
    issue("active", 2, platform)
    assert(applied("active"):find('"platforms":"1:0:95"', 1, true))
    if reason == "identity_changed" then
        c.character.party.generation = 7
    elseif reason == "safety_exit" then
        c.character.hp, c.world.dead = 0, true
    elseif reason == "lease_expired" then
        c:advance(8100)
    elseif reason == "bounds_conflict" then
        issue("active", 3, (platform:gsub("1:0:95", "1:0:94")))
    else
        c:command("stop")
    end
    local ack = applied(reason == "lease_expired" and "expired" or "rejected")
    assert(ack:find('"reason":"' .. reason .. '"', 1, true), ack)
    assert(ack:find('"party_generation":6', 1, true))
end
