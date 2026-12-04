package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
os.execute("mkdir -p tmp")
local sales_root = "tmp/bot-test-equipment-sales"
os.execute("rm -rf " .. sales_root .. " && mkdir -p "
    .. sales_root .. "/equipment-sales/ready " .. sales_root .. "/equipment-sales/pending "
    .. sales_root .. "/equipment-sales/done " .. sales_root .. "/equipment-sales/unknown")

local equipment = require("legacy.lib.equipment")
local memory = require("legacy.lib.memory")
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
            bot_root = sales_root,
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
-- Preview uses the same selection without mutating runtime or persistent state.
assert(equipment.wants(ctx, world) == true)
assert(ctx.state.store.equipment == nil and ctx.state.store.__dirty == nil and ctx.state.equipment_runtime == nil)
assert(calls.equip == 0 and calls.move == 0 and calls.skill == 0)
local preview, preview_world = context({}, {old})
assert(not equipment.wants(preview, preview_world))
preview.game.inventory.items = {same_best}
preview.game.inventory.status = "unknown"
assert(not equipment.wants(preview, preview_world))
preview.game.inventory.status = "ok"
preview.state.store.equipment = {schema = 2, fence = {status = "unknown"}}
assert(not equipment.wants(preview, preview_world) and preview.state.store.equipment.schema == 2)
preview.state.store.equipment = nil
preview.state.equipment_runtime = {pending = {}}
assert(not equipment.wants(preview, preview_world))
preview.state.equipment_runtime = {unknown = {}}
assert(not equipment.wants(preview, preview_world))
preview.state.equipment_runtime = nil
preview_world.monsters_known = false
assert(not equipment.wants(preview, preview_world))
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
assert(result.reason == "equip_confirmation_pending" and #equipment.state(ctx.state.store).proofs == 0,
    "the exact submitted source object must disappear before confirmation: " .. tostring(result.reason))
ctx.game.inventory.items = {same_weak, old_bag}
world.now = 0.4
result = equipment.step(ctx, world)
assert(result.status == "idle" and result.reason == "equipment_confirmed")
local equipment_state = equipment.state(ctx.state.store)
local proof = equipment_state.proofs[1]
assert(equipment_state.schema == 3 and #equipment_state.proofs == 1
    and proof.proof_id == "equipment-00000001" and proof.quantity == 1
    and proof.content_signature == "old-instance" and proof.item_id == 1452000
    and proof.dominator.content_signature == "same-id-best" and proof.dominator.slot == -11
    and proof.handoff_status == "new",
    "one confirmed dominated swap must authorize exactly one matching content item")
local auto_reloaded = assert(memory.load("tmp/bot-test-equipment-auto.lua"))
assert(equipment.state(auto_reloaded).proofs[1].proof_id == proof.proof_id,
    "a confirmed proof id must be persistent and idempotent")
os.remove("tmp/bot-test-equipment-auto.lua")

-- 内容指纹可以对应多个普通副本；定量 proof 仍只授权一次，文件 claim 后绝不重发。
local duplicate_old = item(3, 1452000, "old-instance", "duplicate-old-ref", {weapon_attack = 0})
ctx.game.inventory.items = {old_bag, duplicate_old}
ctx.game.inventory.equipped = {equipped_best}
result = equipment.step(ctx, world)
assert(result.reason == "no_strict_upgrade" and #equipment_state.proofs == 1)
local ready = sales_root .. "/equipment-sales/ready/" .. proof.proof_id .. ".json"
local pending = sales_root .. "/equipment-sales/pending/" .. proof.proof_id .. ".json"
local unknown = sales_root .. "/equipment-sales/unknown/" .. proof.proof_id .. ".json"
local done = sales_root .. "/equipment-sales/done/" .. proof.proof_id .. ".json"
local ready_file = assert(io.open(ready, "r"))
local ready_json = ready_file:read("*a")
ready_file:close()
assert(ready_json:find('"proof_id":"' .. proof.proof_id .. '"', 1, true)
    and ready_json:find('"quantity":1', 1, true)
    and ready_json:find('"content_signature":"old-instance"', 1, true)
    and ready_json:find('"content_signature":"same-id-best"', 1, true),
    "ready handoff must contain the quantitative subject and equipped dominator proof")
assert(os.rename(ready, pending))
equipment.step(ctx, world)
assert(not io.open(ready, "r") and equipment_state.proofs[1].handoff_status == "pending",
    "pending proof must not be republished")
assert(os.rename(pending, unknown))
equipment.step(ctx, world)
assert(not io.open(ready, "r") and equipment_state.proofs[1].handoff_status == "unknown",
    "unknown proof must remain terminal and never replay")
assert(os.rename(unknown, done))
equipment.step(ctx, world)
assert(#equipment_state.proofs == 0 and not io.open(done, "r"),
    "done proof may be removed only after persistent state cleanup")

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
assert(#equipment.state(ctx.state.store).proofs == 0,
    "future and unknown multi-slot equipment must never produce a sale proof")

-- schema 2 历史歧义项只能在当前完整观察中重新证明严格支配后迁移。
ctx, world, calls = context({old_bag}, {equipped_best})
ctx.state.store.equipment = {schema = 2, protected = {}, sell_list = {{
    item_id = 1452000, instance_fingerprint = "old-instance", destination_slot = -11,
    dominator_fingerprint = "same-id-best", source = "dominated_swap", rule_version = 1,
    approved = false, ambiguous = true, status = "present",
}}}
result = equipment.step(ctx, world)
equipment_state = equipment.state(ctx.state.store)
assert(result.reason == "no_strict_upgrade" and equipment_state.schema == 3
    and #equipment_state.legacy_sell_list == 0 and #equipment_state.proofs == 1
    and equipment_state.proofs[1].quantity == 1 and equipment_state.proofs[1].handoff_status == "ready",
    "schema 2 entry must migrate only through a current strict live proof")
ready = sales_root .. "/equipment-sales/ready/" .. equipment_state.proofs[1].proof_id .. ".json"
done = sales_root .. "/equipment-sales/done/" .. equipment_state.proofs[1].proof_id .. ".json"
assert(os.rename(ready, done))
equipment.step(ctx, world)

ctx, world, calls = context({multi}, {equipped_best})
ctx.state.store.equipment = {schema = 2, protected = {}, sell_list = {{
    item_id = 1452000, instance_fingerprint = "multi-instance", destination_slot = -11,
    dominator_fingerprint = "same-id-best", source = "dominated_swap", rule_version = 1,
    approved = false, ambiguous = true, status = "present",
}}}
result = equipment.step(ctx, world)
equipment_state = equipment.state(ctx.state.store)
assert(#equipment_state.legacy_sell_list == 1 and #equipment_state.proofs == 0,
    "incomplete legacy equipment must remain quarantined without a proof")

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
local fenced_proof_id = fenced.equipment.fence.proof_id
local restart_ctx, restart_world, restart_calls = context({same_best}, {old})
restart_ctx.state.store = fenced
result = equipment.step(restart_ctx, restart_world, true)
assert(result.status == "unknown" and restart_calls.equip == 0,
    "a persisted unresolved fence must block replay after script restart")
restart_ctx.game.inventory.items = {old_bag}
restart_ctx.game.inventory.equipped = {equipped_best}
result = equipment.step(restart_ctx, restart_world, true)
assert(result.reason == "equipment_confirmed_after_restart" and restart_calls.equip == 0)
local restart_proof = equipment.state(restart_ctx.state.store).proofs[1]
assert(restart_proof and restart_proof.proof_id == fenced_proof_id,
    "restart recovery must reuse the persisted fence proof id")
assert(restart_proof and restart_proof.content_signature == "old-instance" and restart_proof.quantity == 1,
    "restart recovery must retain the exact dominated-old quantitative proof")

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

-- schema 3 proof 队列可通过原子 memory 文件跨重登保留。
os.remove("tmp/bot-test-equipment.lua")
assert(memory.save(restart_ctx.state.store, "tmp/bot-test-equipment.lua"))
local reloaded = assert(memory.load("tmp/bot-test-equipment.lua"))
assert(equipment.state(reloaded).schema == 3 and reloaded.equipment.proofs[1].proof_id == fenced_proof_id)
os.remove("tmp/bot-test-equipment.lua")
os.remove("tmp/bot-test-equipment-state.lua")
os.execute("rm -rf " .. sales_root)
print("equipment tests ok")
