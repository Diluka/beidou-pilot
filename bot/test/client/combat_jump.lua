local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local f = dofile(BOT_ROOT .. "/test/lpq_fixture.lua")

-- 最上层玩具鼠与剑客的高差为 100；野图用相同的台面、攻击框和位姿。
local floor = -2916
local function start(run, tower, mage)
    local c = tower and f.signup(11) or Client.new()
    c:allow("attack", "skill", "jump", "move")
    local nav = c.terrain.navigation
    nav.terrain_left, nav.terrain_right = 0, 300
    nav.walls, nav.ropes = {}, {}
    nav.candidates = { walk = {}, step = {}, jumpup = {}, drop = {}, rope = {} }
    nav.platforms = {
        { index = 1, left = 0, right = 300, open_left = true, open_right = true, segments = { 0, 300, floor, floor } },
        {
            index = 2,
            left = 135,
            right = 270,
            open_left = true,
            open_right = true,
            segments = { 135, 270, floor - 100, floor - 100 },
        },
    }
    c.world.facing, c.attack_terrain = "Right", true
    local a = c.character
    f.pose(c, 100, floor)
    a.movement = { max_speed = 125, max_jump_height = 77 }
    a.physics.velocity.x = run and 125 or 0
    a.level, a.buffs_status, a.buffs = 40, "ok", {}
    if mage then
        a.job, a.magic_origin_is_caster = 210, true
        a.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
        c.inventory.equipped = { { slot = -11, item_id = 1372016 } }
    else
        a.job = 110
        a.skills = { ["1001004"] = { level = 1, resource = { mpCon = 4, damage = 108 } } }
        c.inventory.equipped = { { slot = -11, item_id = 1402004 } }
        a.attack_profile = { weapon_id = 1402004, action_set = 5, family = "swordTL" }
    end
    local x, y = run and 210 or 170, floor - 100
    c.scene.monsters = {
        {
            object_id = 7,
            template_id = 9300006,
            active = true,
            can_fly = false,
            x = x,
            y = y,
            attack_rect = { left = x - 18, right = x + 18, top = y - 45, bottom = y },
        },
    }
    if tower then
        for _, peer in ipairs(c.scene.players) do
            peer.x, peer.y = 20, floor
        end
        c.scene.party_events = { clear = false, wrong = 0, pickups = {} }
        c:enter(922010100, 100, floor)
        f.sent(c, "时空裂缝首关报到，我是物理攻击。")
        for i, role in ipairs({ "瞬移法师", "隐身飞侠", "远程弓手", "物理攻击" }) do
            f.say(c, 11 + i, "时空裂缝首关报到，我是" .. role .. "。")
        end
    else
        c:manage("hunt")
        if not mage then c:write("agent-condition.tsv", "1\t1\n1001004\t1\tmpCon=4\tdamage=108\n") end
        c:start()
        c:advance(500)
        c:command("hunt")
    end
    return c
end

local function rise(c, x, height, vy)
    local a, pose = c.character, c.character.physics
    a.x, a.y, a.on_ground, a.attack_profile = x, floor - height, false, nil
    pose.on_ground, pose.x, pose.y, pose.velocity.y = false, a.x, a.y, vy
    pose.support_foothold_id, pose.update_id = nil, pose.update_id + 1
end

local function released(c, call)
    for _, release in ipairs(c.calls.release or {}) do
        if release.token == call.token then return true end
    end
end

-- 助跑后撤销、攻击端失联、目标观察不全或更换对象、换武器，都要松向并撤销本次挥击。
local function interrupted(tower, mode)
    local c = start(true, tower)
    local jump = c:expect("jump")
    c:dispatch(jump)
    assert(c.held[1] == "right")
    local worker
    if mode == "stop" then
        c:command("stop")
    elseif mode == "lost" then
        worker = c:session("lib.combat.executor").id
        c:cancel(worker)
    elseif mode == "missing" then
        c.scene.monsters_complete = false
    elseif mode == "weapon" then
        c.inventory.equipped[1].item_id = 1402003
    else
        c.scene.monsters[1].object_id = 8
    end
    rise(c, 105, 20, -400)
    c:advance(100)
    rise(c, 128, 73, -80)
    c:advance(360)
    if mode == "lost" then assert(c:session(worker).status == "cancelled" and c:session(worker).control_released) end
    assert(released(c, jump) and #c.held == 0, mode)
    assert(c:count("jump") == 1 and c:count("attack") == 0 and c:count("skill") == 0, mode)
end
interrupted(false, "lost")
for _, mode in ipairs({ "stop", "missing", "replace", "weapon" }) do
    interrupted(false, mode)
    interrupted(true, mode)
end

-- 同一高台不授权法师跳砍；目标落到同层后能正常施法。
do
    local c = start(false, false, true)
    c:advance(800)
    assert(c:count("skill") == 0)
    local target = c.scene.monsters[1]
    target.y, target.attack_rect.top, target.attack_rect.bottom = floor, floor - 45, floor
    assert(c:expect("skill", 1, 3000).skill_id == 2001005)
    assert(c:count("jump") == 0 and c:count("attack") == 0)
end

-- 目标一击消失，本地出手环稍后才更新。只认紧跟受理的第一条记录，不补猜缺失脚点。
local function proof(tower, mode)
    local c = start(false, tower)
    c:dispatch(c:expect("jump"))
    local feed = {
        status = "ok",
        character_id = c.character.id,
        map_id = c.world.map_id,
        scene_generation = c.world.scene_generation,
        first_seq = 8,
        last_seq = 7,
        events = {},
        observed_at_ms = 1700000000000 + c.now,
    }
    c.local_attacks = feed
    rise(c, 100, 20, -400)
    c:advance(60)
    rise(c, 100, 73, -80)
    c:dispatch(c:expect("attack", 1, 140))
    c.scene.monsters = {}
    c:advance(60)
    local function land()
        c.character.physics.velocity.y = 0
        f.pose(c, 100, floor)
    end
    local function record(seq)
        return {
            seq = seq,
            at_ms = 1700000000000 + c.now,
            skill_id = 0,
            parsed = true,
            x = 100,
            y = floor - 75,
            targets = { { object_id = 7, hits = { 81, 19 } } },
        }
    end
    local first = record(8)
    if mode == "ground" then
        land()
    elseif mode == "stale" then
        first.at_ms = feed.observed_at_ms - 1
    elseif mode == "missing_y" then
        first.y = nil
    elseif mode == "floor_y" then
        first.y = floor
    elseif mode == "actor" then
        feed.character_id = 77
    elseif mode == "scene" then
        feed.scene_generation = 43
    elseif mode == "other" then
        first.targets[1].object_id = 8
    elseif mode == "miss" then
        first.targets[1].hits = { 0, -1 }
    elseif mode == "unparsed" then
        first.parsed, first.targets = false, nil
    elseif mode == "skill" then
        first.skill_id = 1001004
    end
    feed.observed_at_ms, feed.last_seq, feed.events = 1700000000000 + c.now, 9, { first, record(9) }
    if mode == "gap" then
        feed.first_seq, feed.events = 9, { record(9) }
    end
    c:advance(80)
    land()
    c:advance(100)
    local events = c:read("events.jsonl")
    local hit = events:match('[^\n]*"type":"agent/combat/air_sample"[^\n]*')
    local landing = events:match('[^\n]*"type":"agent/combat/air_landing"[^\n]*')
    assert(landing and landing:find('"y":%-2916'), mode)
    assert(select(2, events:gsub('"type":"agent/combat/air_landing"', "")) == 1, mode)
    if mode == "valid" then
        assert(select(2, events:gsub('"type":"agent/combat/air_sample"', "")) == 1 and landing:find('"seq":8'))
        assert(hit and hit:find('"seq":8') and hit:find('"damage":100') and hit:find('"attack_y":%-2991'), events)
    else
        assert(not hit, mode)
    end
end
proof(true, "valid")
for _, mode in ipairs({
    "valid",
    "ground",
    "stale",
    "missing_y",
    "floor_y",
    "actor",
    "scene",
    "other",
    "miss",
    "unparsed",
    "skill",
    "gap",
}) do
    proof(false, mode)
end

-- 两个入口共享一套外部观察。初升时部分挥击框仍不够高，必须等实际脚点进入窗口。
for _, tower in ipairs({ true, false }) do
    for _, run in ipairs({ false, true }) do
        local c = start(run, tower)
        local jump = c:expect("jump")
        c:dispatch(jump)
        assert((c.held[1] == "right") == run)
        rise(c, run and 105 or 100, 20, -400)
        c:advance(60)
        assert(c:count("attack") == 0 and c:count("skill") == 0)
        rise(c, run and 128 or 100, 73, -80)
        local swing = c:expect("attack", 1, 140)
        local owner = c:session(swing.session_id)
        local modules = {}
        for _, entry in ipairs(owner.modules) do
            modules[entry.name] = true
        end
        assert(modules["lib.combat.executor"] and modules["lib.combat.jump_swing"])
        if tower then
            assert(modules["lib.lpq.run"] and jump.session_id == owner.id)
        else
            assert(jump.session_id == c:session("lib.movement.executor").id and owner.id ~= jump.session_id)
        end
        c:dispatch(swing)
        c:advance(200)
        assert(released(c, swing) and released(c, jump) and #c.held == 0)
        assert(c:count("attack") == 1 and c:count("skill") == 0 and c:count("jump") == 1)
    end
end
