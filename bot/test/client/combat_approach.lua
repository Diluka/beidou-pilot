local f = dofile(BOT_ROOT .. "/test/lpq_fixture.lua")
local c = f.lobby(11)
local a = c.character
a.job, a.magic_origin_is_caster = 210, true
a.skills = {
    ["2101002"] = { level = 15 },
    ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } },
}
a.movement = { max_speed = 125, max_jump_height = 77 }
c.inventory.equipped = { { slot = -11, item_id = 1372016 } }
c.attack_terrain = true

-- 合成三段地形：左台射程不足，中台能隔崖施法，右侧短台被怪物占满。
local nav = c.terrain.navigation
nav.terrain_left, nav.terrain_right = -300, 166
nav.walls, nav.ropes = {}, {}
nav.candidates = { walk = { 1, 2, -180, -160, -12 }, step = {}, jumpup = {}, drop = {}, rope = {} }
nav.platforms = {
    {
        index = 1,
        left = -300,
        right = -180,
        open_left = true,
        open_right = false,
        segments = { -300, -180, -3028, -3028 },
    },
    { index = 2, left = -180, right = 10, open_left = false, open_right = true, segments = { -180, 10, -3016, -3016 } },
    { index = 3, left = 132, right = 166, open_left = true, open_right = true, segments = { 132, 166, -3016, -3016 } },
}
f.pose(c, -260, -3028)
c.scene.party_events = { clear = false, wrong = 0, pickups = {} }
for _, peer in ipairs(c.scene.players) do
    peer.x, peer.y = -280, -3028
end
c.scene.monsters = {
    {
        object_id = 7,
        template_id = 9300006,
        x = 149,
        y = -3016,
        active = true,
        can_fly = false,
        attack_rect = { left = 131, right = 167, top = -3061, bottom = -3016 },
    },
}
c:enter(922010100, -260, -3028)
f.sent(c, "时空裂缝首关报到，我是瞬移法师。")
for i, role in ipairs({ "物理攻击", "隐身飞侠", "远程弓手", "物理攻击" }) do
    f.say(c, 11 + i, "时空裂缝首关报到，我是" .. role .. "。")
end
local worker = assert(c:session("lib.lpq.run")).id
-- 若在途改追怪物脚点，每拍都会撤掉刚规划的左台→中台行程，始终停在 fight。
f.stand(c, -260, -3028)
assert(c:session(worker).return_reason.phase == "fight", c:read("state.json"))
assert(c.held[1] == "right", "首关锁定玩具鼠后没有向射击台移动")
a.physics.velocity.x = 100
for x = -254, -182, 6 do
    f.pose(c, x, -3028)
    c:advance(60)
    assert(c.held[1] == "right" and c:count("skill") == 0)
end
a.physics.velocity.x = 0
f.stand(c, -165, -3016, 2)
local cast = c:expect("skill")
assert(cast.skill_id == 2001005 and cast.session_id == worker)
assert(#c.held == 0 and c:count("jump") == 0)
c:dispatch(cast)
c.scene.monsters = {}
assert(c:expect("release").token == cast.token)

-- 两只重合的玩具鼠都属于本段，允许原版在两者之间替选。名单外干扰仍应阻止发射。
for _, allowed in ipairs({ true, false }) do
    local archer = f.lobby(11)
    local actor = archer.character
    actor.job = 310
    actor.skills = {
        ["3000002"] = { level = 8 },
        ["3001005"] = { level = 20, resource = { mpCon = 16, damage = 130, bulletCount = 2 } },
    }
    actor.attack_profile = { weapon_id = 1452022, family = "bow", action_set = 3 }
    archer.inventory.equipped = { { slot = -11, item_id = 1452022 } }
    archer.inventory.items = { { inventory_type = 2, slot = 1, item_id = 2060000, quantity = 100 } }
    archer.attack_terrain = true
    f.enter(archer, 922010100, 60, -3016)
    local function rat(id, template)
        return {
            object_id = id,
            template_id = template,
            x = 190,
            y = -3016,
            active = true,
            can_fly = false,
            attack_rect = { left = 172, right = 208, top = -3061, bottom = -3016 },
        }
    end
    archer.scene.monsters = { rat(7, 9300006), rat(8, allowed and 9300005 or 9300007) }
    f.sent(archer, "时空裂缝首关报到，我是远程弓手。")
    for i, role in ipairs({ "瞬移法师", "隐身飞侠", "物理攻击", "物理攻击" }) do
        f.say(archer, 11 + i, "时空裂缝首关报到，我是" .. role .. "。")
    end
    f.stand(archer, 60, -3016)
    assert(archer:session("lib.lpq.run").return_reason.phase == "fight")
    if allowed then
        assert(archer:expect("skill").skill_id == 3001005)
    else
        assert(archer:count("skill") == 0)
    end
end
