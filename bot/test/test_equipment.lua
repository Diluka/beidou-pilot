package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
os.execute("mkdir -p tmp")

local equipment = require("lib.equipment")
local memory = require("lib.memory")
local move = require("lib.move")
local terrain = require("lib.terrain")
local fixture = dofile("bot/test/fixtures/synthetic.lua")

local stat_fields = {
    "strength", "dexterity", "intelligence", "luck", "max_hp", "max_mp",
    "weapon_attack", "magic_attack", "weapon_defense", "magic_defense",
    "accuracy", "avoidability", "hands", "speed", "jump",
}

local function properties(fingerprint, object_ref, overrides)
    local value = {
        object_ref = object_ref,
        instance_fingerprint = fingerprint,
        ordinary = true,
        body_slots = {-11.0},
        remaining_upgrade_slots = 7,
        upgrade_count = 0,
        attack_speed = 5,
        expiration = "150842304000000000",
        requirements_known = true,
        requirements = {level = 10, job = 4, strength = 0, dexterity = 0,
            intelligence = 0, luck = 0, pop = 0},
    }
    for _, field in ipairs(stat_fields) do value[field] = 0 end
    for key, item in pairs(overrides or {}) do value[key] = item end
    return value
end

local function item(slot, item_id, fingerprint, object_ref, overrides)
    local equipment_properties = properties(fingerprint, object_ref, overrides)
    equipment_properties.object_ref = table.concat({"eq1", "instance", "run", "1", "1", "1",
        tostring(slot), fingerprint, object_ref}, "|")
    return {inventory_type = 1, slot = slot, item_id = item_id, quantity = 1,
        equipment = equipment_properties}
end

local function context(items, equipped, spawns)
    local calls = {equip = 0, move = 0, skill = 0}
    local character = {
        id = 1, level = 30, job = 310, strength = 50, dexterity = 50,
        intelligence = 20, luck = 20, hp = 100, x = 50, y = 100,
        on_ground = true, on_rope = false, action_idle = true, attacking = false,
        movement = {max_speed = 125, max_jump_height = 75},
    }
    local ctx = {
        tick = {time = 0, index = 0},
        state = {store = {schema = 1}, store_path = "tmp/bot-test-equipment-state.lua",
            bot = {config = {resident_equipment_safe_maps = tostring(fixture.map_id)}}},
        scene = {scene_generation = 1, terrain = {status = "available",
            navigation = fixture.navigation, monster_spawns = spawns or {}}},
        game = {
            character = character,
            inventory = {status = "ok", checksums_valid = true, unavailable = {},
                items = items, equipped = equipped},
            player = {
                equip = function(object_ref, destination)
                    assert(math.type(destination) == "integer", "native equip requires an integer destination slot")
                    calls.equip = calls.equip + 1
                    calls.object_ref, calls.destination = object_ref, destination
                    return true, "equip_dispatched"
                end,
                move = function(direction) calls.move = calls.move + 1; calls.direction = direction; return true end,
                skill = function(skill) calls.skill = calls.skill + 1; calls.skill_id = skill; return true end,
            },
        },
    }
    local world = {ready = true, now = 0, scene_generation = 1, map_id = fixture.map_id,
        character = character, monsters_known = true, mobs = {}}
    return ctx, world, calls
end

local old = item(-11, 1452000, "old-instance", "old-ref", {weapon_attack = 0})
local old_bag = item(5, 1452000, "old-instance", "old-ref", {weapon_attack = 0})
local same_weak = item(1, 1452000, "same-id-weak", "weak-ref", {weapon_attack = 1})
local same_best = item(2, 1452000, "same-id-best", "best-ref", {weapon_attack = 2})
local ctx, world, calls = context({same_weak, same_best}, {old})
os.remove("tmp/bot-test-equipment-state.lua")
os.remove("tmp/bot-test-equipment-auto.lua")
ctx.state.store_path = "tmp/bot-test-equipment-auto.lua"

-- 同 item_id 的实例必须按 fingerprint/object_ref 选择；安全位置连续两次稳定后才发换装。
local result = equipment.step(ctx, world)
assert(result.block_dynamic and result.reason == "safe_stabilizing" and calls.equip == 0)
world.now, ctx.tick.time = 0.2, 0.2
result = equipment.step(ctx, world)
assert(result.block_dynamic and result.action_owned and calls.equip == 1
    and calls.object_ref == same_best.equipment.object_ref and calls.destination == -11,
    "the strictly stronger instance must be selected precisely")

-- 目标负槽出现 fingerprint 仍不够；提交源槽必须不再持有同一 object_ref。
local equipped_best = item(-11, 1452000, "same-id-best", "best-ref", {weapon_attack = 2})
ctx.game.inventory.items = {same_weak, same_best, old_bag}
ctx.game.inventory.equipped = {equipped_best}
world.now = 0.3
result = equipment.step(ctx, world)
assert(result.reason == "equip_confirmation_pending" and #equipment.state(ctx.state.store).sell_list == 0,
    "the exact submitted source object must disappear before confirmation: " .. tostring(result.reason))
ctx.game.inventory.items = {same_weak, old_bag}
world.now = 0.4
result = equipment.step(ctx, world)
assert(result.status == "idle" and result.reason == "equipment_confirmed")
local queue = equipment.state(ctx.state.store).sell_list
assert(#queue == 1 and queue[1].instance_fingerprint == "old-instance"
    and queue[1].dominator_fingerprint == "same-id-best" and queue[1].approved == false
    and queue[1].ambiguous == true,
    "only the dominated old instance enters the unapproved sell queue")
local auto_reloaded = assert(memory.load("tmp/bot-test-equipment-auto.lua"))
assert(equipment.state(auto_reloaded).sell_list[1].instance_fingerprint == "old-instance",
    "a confirmed dominated swap must flush the persistent queue")
os.remove("tmp/bot-test-equipment-auto.lua")

-- 普通装备内容指纹不是物理唯一 ID，Phase 1 生成的待售项始终保持歧义且不可批准。
assert(queue[1].ambiguous and not equipment.approve(ctx.state.store, "old-instance"))
local duplicate_old = item(3, 1452000, "old-instance", "duplicate-old-ref", {weapon_attack = 0})
ctx.game.inventory.items = {old_bag, duplicate_old}
ctx.game.inventory.equipped = {equipped_best}
equipment.step(ctx, world)
assert(queue[1].ambiguous and not queue[1].approved
    and not equipment.approve(ctx.state.store, "old-instance"),
    "identical ordinary instances cannot be approved by a shared content fingerprint")
ctx.game.inventory.items = {old_bag}
equipment.step(ctx, world)
assert(queue[1].ambiguous and not equipment.approve(ctx.state.store, "old-instance"),
    "ambiguity must remain sticky after one indistinguishable sibling disappears")
queue[#queue + 1] = {item_id = 1452000, instance_fingerprint = "other-instance",
    approved = false, ambiguous = false, status = "present"}
assert(equipment.approve(ctx.state.store, "other-instance") and not queue[1].approved and queue[2].approved)
assert(equipment.mark_sold(ctx.state.store, "other-instance"))
assert(#equipment.state(ctx.state.store).sell_list == 1
    and equipment.state(ctx.state.store).sell_list[1].instance_fingerprint == "old-instance")
queue = equipment.state(ctx.state.store).sell_list
queue[#queue + 1] = {item_id = 1452000, instance_fingerprint = "transient-instance",
    approved = true, ambiguous = false, status = "present"}
ctx.game.inventory.items = {}
equipment.step(ctx, world)
assert(queue[2].status == "missing" and not queue[2].approved,
    "a missing queued instance must lose approval")
ctx.game.inventory.items = {item(4, 1452000, "transient-instance", "transient-ref", {weapon_attack = 0})}
equipment.step(ctx, world)
assert(queue[2].status == "present" and queue[2].ambiguous
    and not equipment.approve(ctx.state.store, "transient-instance"),
    "a reappearing content fingerprint cannot prove it is the original instance")

-- 同子类武器还必须保护静态攻速：更高数值代表更慢，不能用少量攻击力交换攻速。
local speed_old = item(-11, 1452000, "speed-old", "speed-old-ref", {weapon_attack = 10, attack_speed = 5})
local slower = item(3, 1452001, "speed-slower", "speed-slower-ref", {weapon_attack = 11, attack_speed = 6})
ctx, world, calls = context({slower}, {speed_old})
result = equipment.step(ctx, world)
assert(result.reason == "no_strict_upgrade" and calls.equip == 0, "a slower weapon is not a strict upgrade")
local faster = item(3, 1452001, "speed-faster", "speed-faster-ref", {weapon_attack = 10, attack_speed = 4})
ctx, world, calls = context({faster}, {speed_old})
equipment.step(ctx, world)
world.now = 0.2
result = equipment.step(ctx, world)
assert(result.block_dynamic and calls.equip == 1 and calls.object_ref == faster.equipment.object_ref,
    "a faster otherwise-equal weapon is a strict upgrade")
local permanent_old = item(-11, 1452000, "permanent-old", "permanent-old-ref", {
    weapon_attack = 10, expiration = "150842304000000000",
})
local expiring_better = item(4, 1452000, "expiring-better", "expiring-better-ref", {
    weapon_attack = 11, expiration = "134500000000000000",
})
ctx, world, calls = context({expiring_better}, {permanent_old})
result = equipment.step(ctx, world)
assert(result.reason == "no_strict_upgrade" and calls.equip == 0,
    "an earlier-expiring item cannot dominate a permanent item")

-- 仅差等级/四维的未来装备，以及未知、多槽位装备，都要标记保护且不发换装。
local future = item(3, 1452000, "future-instance", "future-ref", {
    weapon_attack = 5,
    requirements = {level = 40, job = 4, strength = 0, dexterity = 60,
        intelligence = 0, luck = 0, pop = 0},
})
local multi = item(4, 1452000, "multi-instance", "multi-ref", {body_slots = {-11, -10}, weapon_attack = 9})
ctx, world, calls = context({future, multi}, {old})
result = equipment.step(ctx, world)
local protected = equipment.state(ctx.state.store).protected
assert(result.reason == "no_strict_upgrade" and calls.equip == 0)
assert(protected["future-instance"].reason == "future_requirements")
assert(protected["multi-instance"].reason == "body_slots_unknown")

-- requirements 使用 base + 换装后装备总属性；不能借将被替换的旧装备满足新装备自身要求。
local stat_old = item(-11, 1452000, "stat-old", "stat-old-ref", {dexterity = 10})
local self_dependent = item(5, 1452000, "self-dependent", "self-dependent-ref", {
    weapon_attack = 3,
    requirements = {level = 10, job = 4, strength = 0, dexterity = 55,
        intelligence = 0, luck = 0, pop = 0},
})
ctx, world, calls = context({self_dependent}, {stat_old})
result = equipment.step(ctx, world)
assert(result.reason == "no_strict_upgrade" and calls.equip == 0)
assert(equipment.state(ctx.state.store).protected["self-dependent"].reason == "future_requirements")
local candidate_self_boot = item(6, 1452000, "candidate-self-boot", "candidate-self-boot-ref", {
    dexterity = 10, weapon_attack = 3,
    requirements = {level = 10, job = 4, strength = 0, dexterity = 55,
        intelligence = 0, luck = 0, pop = 0},
})
ctx, world, calls = context({candidate_self_boot}, {old})
result = equipment.step(ctx, world)
assert(result.reason == "no_strict_upgrade" and calls.equip == 0)
assert(equipment.state(ctx.state.store).protected["candidate-self-boot"].reason == "future_requirements",
    "candidate bonuses must not satisfy native pre-swap admission")

-- 空槽只补明确无联动的普通单槽防具；武器/整体服等空槽保持保守等待。
local hat = item(6, 1000000, "empty-hat", "empty-hat-ref", {
    body_slots = {-1}, weapon_defense = 2,
    requirements = {level = 0, job = 0, strength = 0, dexterity = 0,
        intelligence = 0, luck = 0, pop = 0},
})
ctx, world, calls = context({hat}, {})
equipment.step(ctx, world)
world.now = 0.2
result = equipment.step(ctx, world)
assert(calls.equip == 1 and calls.object_ref == hat.equipment.object_ref and calls.destination == -1,
    "a complete non-linking armor instance may fill an empty slot")
local negative_hat = item(7, 1000000, "negative-hat", "negative-hat-ref", {
    body_slots = {-1}, weapon_defense = 2, speed = -10,
    requirements = {level = 0, job = 0, strength = 0, dexterity = 0,
        intelligence = 0, luck = 0, pop = 0},
})
ctx, world, calls = context({negative_hat}, {})
result = equipment.step(ctx, world)
assert(result.reason == "no_strict_upgrade" and calls.equip == 0,
    "empty-slot armor must dominate the all-zero baseline")
local overall = item(-5, 1050000, "overall", "overall-ref", {body_slots = {-5}, weapon_defense = 5})
local pants = item(8, 1060000, "pants", "pants-ref", {body_slots = {-6}, weapon_defense = 6})
ctx, world, calls = context({pants}, {overall})
result = equipment.step(ctx, world)
assert(result.reason == "no_strict_upgrade" and calls.equip == 0,
    "pants must not displace an equipped overall through linked-slot behavior")
local top = item(9, 1040000, "top", "top-ref", {body_slots = {-5}, weapon_defense = 9})
ctx, world, calls = context({top}, {overall})
result = equipment.step(ctx, world)
assert(result.reason == "no_strict_upgrade" and calls.equip == 0,
    "a top and an overall are not same-purpose replacements")
ctx, world, calls = context({same_best}, {})
result = equipment.step(ctx, world)
assert(result.reason == "no_strict_upgrade" and calls.equip == 0, "an empty weapon slot is never auto-filled")

-- 怪物列表未知时不能把 nil 当作无怪；不建立安全证明、不移动、不换装。
ctx, world, calls = context({same_best}, {old})
world.monsters_known, world.mobs = false, nil
result = equipment.step(ctx, world)
assert(not result.block_dynamic and result.reason == "monsters_unavailable"
    and calls.equip == 0 and calls.move == 0)

-- 默认只在无怪城镇启用；野外和绳上都必须显式列入已真机验收 map 白名单。
ctx, world, calls = context({same_best}, {old}, {{x = 250, y = 100}})
ctx.state.bot.config.resident_equipment_safe_maps = ""
ctx.game.character.on_ground, ctx.game.character.on_rope = false, true
world.mobs = {{x = 260, y = 100, active = true}}
result = equipment.step(ctx, world)
assert(result.reason == "field_map_unverified" and calls.equip == 0 and calls.move == 0)
for _, malformed in ipairs({tostring(fixture.map_id) .. "-200000000", tostring(fixture.map_id) .. ".1",
    "," .. tostring(fixture.map_id), tostring(fixture.map_id) .. ","}) do
    ctx, world, calls = context({same_best}, {old}, {{x = 250, y = 100}})
    ctx.state.bot.config.resident_equipment_safe_maps = malformed
    result = equipment.step(ctx, world)
    assert(result.reason == "field_map_unverified" and calls.equip == 0,
        "malformed field allowlist must fail closed: " .. malformed)
end

-- 战斗或动作忙时不接管、不换装。
ctx, world, calls = context({same_best}, {old})
ctx.game.character.attacking = true
result = equipment.step(ctx, world)
assert(not result.block_dynamic and result.reason == "combat_active" and calls.equip == 0)
ctx.game.character.attacking, ctx.game.character.action_idle = false, false
result = equipment.step(ctx, world)
assert(not result.block_dynamic and result.reason == "action_busy" and calls.equip == 0)

-- 绳上仍要求动作空闲、位置稳定，且附近没有活动怪物。
ctx, world, calls = context({same_best}, {old})
ctx.game.character.on_ground, ctx.game.character.on_rope = false, true
world.mobs = {{x = 60, y = 100, active = true}}
result = equipment.step(ctx, world)
assert(not result.block_dynamic and result.reason == "rope_monster_nearby" and calls.equip == 0)

-- 静态刷怪模型判定当前位置不安全时，先建立最近可达安全平台 mover，不猜测直接换装。
local original_plan, original_new, original_set, original_step = terrain.plan, move.new, move.set_path, move.step
local planned, moved = 0, 0
terrain.plan = function(_, from, to)
    planned = planned + 1
    return {{kind = "walk", from = from, to = to, x = 50, destination = 150, rise = 0}}
end
move.new = function(graph) return {graph = graph} end
move.set_path = function(mover, edges) mover.edges = edges; return true end
move.step = function() moved = moved + 1; return "running" end
ctx, world, calls = context({same_best}, {old}, {{x = 50, y = 100}})
result = equipment.step(ctx, world)
assert(result.block_dynamic and not result.movement_owned and result.reason == "seeking_safe_platform"
    and planned > 0 and calls.equip == 0)
world.now = 0.2
result = equipment.step(ctx, world)
assert(result.block_dynamic and result.movement_owned and result.action_owned
    and moved == 1 and calls.equip == 0, "safe movement owns both resident input channels before equip")
terrain.plan, move.new, move.set_path, move.step = original_plan, original_new, original_set, original_step

-- 很窄或斜坡重叠仍必须按所有分段端点保守传播下落威胁，不能漏采样后误判安全。
local narrow_navigation = {
    model = {stand_height = 70, wall_margin = 12, min_platform_width = 1,
        jump_rise = 75, drop_min = 4, drop_max = 65, rope_grab = 95},
    terrain_left = 0, terrain_right = 100,
    platforms = {
        {index = 1, left = 0, right = 100, open_left = true, open_right = true,
            segments = {0, 100, 50, 50}},
        {index = 2, left = 40, right = 45, open_left = true, open_right = true,
            segments = {40, 45, 100, 100}},
    },
    walls = {}, ropes = {}, candidates = {walk = {}, step = {}, jumpup = {}, drop = {}, rope = {}},
}
ctx, world, calls = context({same_best}, {old}, {{x = 10, y = 50}})
ctx.scene.terrain.navigation = narrow_navigation
ctx.game.character.x, ctx.game.character.y = 42, 100
result = equipment.step(ctx, world)
assert(result.reason == "platform:2" and calls.equip == 0,
    "narrow vertical overlap must remain reachable by a dropping monster: " .. tostring(result.reason))

-- 已受理请求若无法确认，进入 unknown；后续只观察，绝不重放。
ctx, world, calls = context({same_best}, {old})
equipment.step(ctx, world)
world.now = 0.2
equipment.step(ctx, world)
assert(calls.equip == 1)
world.now = 2.3
result = equipment.step(ctx, world)
assert(result.status == "unknown" and not result.block_dynamic and calls.equip == 1)
world.now = 5
result = equipment.step(ctx, world)
assert(result.status == "unknown" and calls.equip == 1, "unknown equip result must never be replayed")

-- 未决事务先落持久 fence；脚本重启后只观察，不会丢失 at-most-once 边界。
local fenced = assert(memory.load("tmp/bot-test-equipment-state.lua"))
local restart_ctx, restart_world, restart_calls = context({same_best}, {old})
restart_ctx.state.store = fenced
result = equipment.step(restart_ctx, restart_world)
assert(result.status == "unknown" and restart_calls.equip == 0,
    "a persisted unresolved fence must block replay after script restart")
restart_ctx.game.inventory.items = {old_bag}
restart_ctx.game.inventory.equipped = {equipped_best}
result = equipment.step(restart_ctx, restart_world)
assert(result.reason == "equipment_confirmed_after_restart" and restart_calls.equip == 0)
assert(#equipment.state(restart_ctx.state.store).sell_list == 1
    and equipment.state(restart_ctx.state.store).sell_list[1].instance_fingerprint == "old-instance",
    "restart recovery must retain the dominated-old sell proof")

-- fence 无法持久化时不得提交原生换装。
ctx, world, calls = context({same_best}, {old})
ctx.state.store_path = "tmp/bot-test-missing/equipment.lua"
equipment.step(ctx, world)
world.now = 0.2
result = equipment.step(ctx, world)
assert(result.status == "fault" and result.reason == "open_failed" and calls.equip == 0)

-- 顶层观察不完整时 fail closed；native contract 不要求 native_values_valid。
ctx, world, calls = context({same_best}, {old})
ctx.game.inventory.checksums_valid = false
result = equipment.step(ctx, world)
assert(result.status == "idle" and result.reason == "inventory_unavailable" and calls.equip == 0)
ctx.game.inventory.checksums_valid = true
assert(equipment.normalize_inventory(ctx.game.inventory), "actual inventory contract must normalize without native_values_valid")

-- 待售队列可通过原子 memory 文件跨重登保留。
os.remove("tmp/bot-test-equipment.lua")
assert(memory.save(ctx.state.store, "tmp/bot-test-equipment.lua"))
local reloaded = assert(memory.load("tmp/bot-test-equipment.lua"))
assert(type(equipment.state(reloaded).sell_list) == "table")
os.remove("tmp/bot-test-equipment.lua")
os.remove("tmp/bot-test-equipment-state.lua")
print("equipment tests ok")
