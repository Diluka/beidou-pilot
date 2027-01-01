-- 装备、清包与购置共用同一套穿戴和比较规则。计划不保留原生只读代理。
local config = require("lib.config")
local routes = require("lib.profession.skill_templates")
local M = {}
local beginner_weapons = { [1302000] = true, [1312004] = true, [1322005] = true }
-- 商品编号只指定允许补购的入门款。现物按类别、原版动作与实际攻魔判断。
local starter_routes = { shadower = 1332007, corsair = 1492000 }

local function matches(plan, category)
    return category == plan.weapon_category or plan.weapon_category == 137 and category == 138
end

local function usable_weapon(item)
    if item.destination_slot ~= -11 then return false end
    if item.category == 137 or item.category == 138 then
        return item.action_set == 6 and item.after_image == "mace" and item.magic_attack > 0
    elseif item.category == 133 then
        return item.action_set == 1 and (item.after_image == "swordOS" or item.after_image == "swordOL")
            and item.weapon_attack > 0
    elseif item.category == 149 then
        return item.action_set == 9 and item.after_image == "gun" and item.weapon_attack > 0
    end
end

local stats = {
    "strength", "dexterity", "intelligence", "luck", "max_hp", "max_mp", "weapon_attack", "magic_attack",
    "weapon_defense", "magic_defense", "accuracy", "avoidability", "hands", "speed", "jump",
}
local attributes = { strength = "str", dexterity = "dex", intelligence = "int", luck = "luk" }
local requirements = { "level", "job", "strength", "dexterity", "intelligence", "luck", "pop" }
local job_masks = { 1, 2, 4, 8, 16 }
local empty_slots = { [100] = -1, [101] = -2, [102] = -3, [103] = -4, [104] = -5,
    [106] = -6, [107] = -7, [108] = -8, [110] = -9 }

local function integer(value)
    return type(value) == "number" and math.tointeger(value) or nil
end

function M.starter_weapon(root, job)
    if not routes.adventurer_jobs[job] then return end
    local settings = config.read_values(root)
    if not settings or settings.target_job_duplicate then return end
    local route = routes.templates[routes.by_job[tonumber(settings.target_job)]]
    if not route or settings.target_job ~= tostring(route.jobs[4]) or not routes.job_stage(route, job) then return end
    return route.first_job == 200 and 1372005 or starter_routes[route.id]
end

-- eq1 的槽号随背包移动、穿戴而变，指针和内容在同一运行、角色、场景内必须一致。
-- 只用去槽后的身份做比较，提交时仍原样使用本拍正槽中的完整引用。
function M.identity(ref)
    if type(ref) ~= "string" then return end
    local instance, run, actor, generation, slot, fingerprint, object =
        ref:match("^eq1|([^|]+)|([^|]+)|(%d+)|(%d+)|1|(%-?%d+)|([0-9a-f]+)|(%x+)$")
    if not instance or #fingerprint ~= 32 or not object:find("[^0]") then return end
    local key = table.concat({ instance, run, actor, generation, fingerprint, object:lower() }, "|")
    return key, tonumber(slot), fingerprint, tonumber(actor), tonumber(generation), instance
end

local function normalize(raw, plan)
    local e, id = raw.equipment, integer(raw.item_id)
    if not id or id // 1000000 ~= 1 or type(e) ~= "table" or e.ordinary ~= true
        or type(e.body_slots) ~= "table" or e.requirements_known ~= true
        or type(e.requirements) ~= "table" or not integer(e.remaining_upgrade_slots)
        or e.remaining_upgrade_slots < 0 or not integer(e.upgrade_count) or e.upgrade_count < 0
        or type(e.expiration) ~= "string" or not e.expiration:match("^%d+$") then return end
    -- 性别不合时背包实物可以没有可穿部位，仍可核对职业。缺失、损坏或多槽不能当作空数组。
    local dest
    for index, slot in pairs(e.body_slots) do
        if index ~= 1 then return end
        dest = integer(slot)
        if not dest or dest > -1 or dest < -19 then return end -- 其余负槽没有实例详情，无法复核。
    end
    if not dest and (not plan or raw.slot < 0) then return end
    if dest == -11 and (not integer(e.attack_speed) or e.attack_speed <= 0) then return end
    local item = { item_id = id, category = id // 10000, destination_slot = dest, requirements = {},
        action_set = e.action_set, after_image = e.after_image,
        attack_speed = e.attack_speed, remaining_upgrade_slots = e.remaining_upgrade_slots,
        upgrade_count = e.upgrade_count, expiration = e.expiration:gsub("^0+", "") }
    if plan then
        local key, slot, fp, actor, scene, instance = M.identity(e.object_ref)
        if not key or slot ~= raw.slot or raw.quantity ~= 1 or fp ~= e.instance_fingerprint
            or actor ~= plan.character_id or scene ~= plan.scene_generation
            or plan.instance_id and instance ~= plan.instance_id or slot < 0 and slot ~= dest then return end
        item.slot, item.object_ref, item.fingerprint, item.identity = slot, e.object_ref, fp, key
    elseif e.facts_complete ~= true or e.upgrade_count ~= 0 then
        return
    end
    for _, field in ipairs(requirements) do
        local value = integer(e.requirements[field])
        if not value or value < 0 then return end
        item.requirements[field] = value
    end
    for _, field in ipairs(stats) do
        local value = integer(e[field])
        if not value then return end
        item[field] = value
    end
    return item
end

function M.snapshot(game, starter)
    local c, world, inv = game.character, game.world, game.inventory
    if not world or not world.ready or not integer(world.scene_generation) or world.scene_generation <= 0
        or not c or c.status ~= "ok" or not integer(c.id) or c.id <= 0 or not integer(c.job)
        or not integer(c.level) then return nil, "character_unavailable" end
    if not inv or inv.status ~= "ok" or inv.checksums_valid ~= true or not inv.unavailable or #inv.unavailable > 0
        or not inv.items or not inv.equipped then return nil, "inventory_unavailable" end
    local plan = { character_id = integer(c.id), scene_generation = integer(world.scene_generation),
        instance_id = world.instance_id, level = c.level, mask = job_masks[c.job // 100],
        route_weapon = starter, weapon_category = starter and starter // 10000,
        totals = {}, equipped = {}, bag = {}, last_slot = 0, protected = 0, sales = {} }
    for field, short in pairs(attributes) do
        local value = integer(c[field] or c[short])
        if not value then return nil, "attributes_unavailable" end
        plan.totals[field] = value
    end
    for _, raw in ipairs(inv.equipped) do
        local slot = integer(raw.slot)
        if raw.inventory_type ~= 1 or not slot or slot >= 0 or plan.equipped[slot] then
            return nil, "equipped_unavailable"
        end
        if slot >= -19 then
            local item = normalize(raw, plan)
            if not item then return nil, "equipped_unavailable" end
            plan.equipped[slot] = item
            for field in pairs(attributes) do plan.totals[field] = plan.totals[field] + item[field] end
        end
    end
    local capacity = inv.capacities and integer(inv.capacities["1"])
    for _, raw in ipairs(inv.items) do
        if raw.inventory_type == 1 then
            local slot = integer(raw.slot)
            if not slot or slot <= 0 or slot > 256 or capacity and slot > capacity or plan.bag[slot] ~= nil then
                return nil, "inventory_unavailable"
            end
            -- false 是有物但详情不全；不能拿它当作空槽确认换装。
            local item = normalize(raw, plan)
            plan.bag[slot] = item or false
            -- 装备未知、目标类别的实例无法核对或已持有同款时，不重复购买。
            local id = item and item.item_id or integer(raw.item_id)
            if not id or id // 1000000 ~= 1 or id == starter
                or matches(plan, id // 10000) and (not item or not usable_weapon(item)) then
                plan.skip_starter_purchase = true
            end
            plan.last_slot = math.max(plan.last_slot, slot)
            plan.protected = plan.protected + 1
        end
    end
    plan.free_slots = capacity and capacity - plan.protected
    return plan
end

local function wearable(plan, item)
    if not item.destination_slot then return false end
    local req = item.requirements
    if req.pop > 0 or req.level > plan.level or req.job ~= 0 and (not plan.mask or req.job & plan.mask == 0) then
        return false
    end
    local top = plan.equipped[-5]
    if item.destination_slot == -6 and top and top.category == 105 then return false end
    local prior = plan.equipped[item.destination_slot]
    for field in pairs(attributes) do
        local before = plan.totals[field]
        local after = before - (prior and prior[field] or 0) + item[field]
        if before < req[field] or after < req[field] then return false end
    end
    return true
end

-- true：严格提升；false：各项不差但没有有效提升；nil：用途不同或有损失。
-- 剩余升级槽只作保护条件，不能独自构成购买、换装或淘汰理由。
local function compare(a, b)
    -- 魔法手套使用箭矢，普通拳套使用飞镖，不能按相同编号前缀互相淘汰。
    if (a.item_id == 1472063) ~= (b.item_id == 1472063) then return nil end
    if a.destination_slot ~= b.destination_slot or a.category ~= b.category
        or a.remaining_upgrade_slots < b.remaining_upgrade_slots then return nil end
    local x, y = a.expiration, b.expiration -- FILETIME 不经浮点转换。
    if #x < #y or #x == #y and x < y then return nil end
    local better = x ~= y
    if a.destination_slot == -11 then
        if a.attack_speed > b.attack_speed then return nil end
        better = better or a.attack_speed < b.attack_speed
    end
    for _, field in ipairs(stats) do
        if a[field] < b[field] then return nil end
        if a[field] > b[field] then better = true end
    end
    return better
end

local function fills_empty(item)
    if empty_slots[item.category] ~= item.destination_slot then return false end
    local better = false
    for _, field in ipairs(stats) do
        if item[field] < 0 then return false end
        if item[field] > 0 then better = true end
    end
    return better
end

function M.plan(state, game, expected_ref)
    local starter = M.starter_weapon(state.root, game.character and game.character.job)
    local plan, reason = M.snapshot(game, starter)
    if not plan then return nil, reason end
    local expected = expected_ref and M.identity(expected_ref)
    local weapon = plan.equipped[-11]
    plan.weapon_ready = weapon and matches(plan, weapon.category) and usable_weapon(weapon) and wearable(plan, weapon)
    -- 跨类只核对武器槽，不能同时处理已穿的盾牌。
    local switch = starter and not plan.equipped[-10]
        and (not weapon or beginner_weapons[weapon.item_id] and wearable(plan, weapon))
    local replacement
    local claimed = {}
    -- 按正槽升序处理，内容等价的副本只选最小槽。V17 背包数组至多 256 格。
    for slot = 1, plan.last_slot do
        local item = plan.bag[slot]
        -- 已转职的冒险家不会跨职业系。不能把等级、四维、人气或空槽不符当作职业不符。
        if item and plan.mask and routes.adventurer_jobs[game.character.job] and item.requirements.job > 0
            and item.requirements.job <= 31 and item.requirements.job & plan.mask == 0
            and item.upgrade_count == 0 and not state.proofs[item.fingerprint] then
            plan.sales[slot] = { item_id = item.item_id, slot = slot, quantity = 1, incompatible = true,
                subject_fingerprint = item.fingerprint, requirements = item.requirements }
            plan.protected = plan.protected - 1
        elseif item and wearable(plan, item) then
            item.wearable = true
            local current = plan.equipped[item.destination_slot]
            local usable = current and wearable(plan, current)
            local matching = not expected_ref or expected == item.identity
            -- 不先换成更强的棍棒，否则下一拍就失去了用新手武器换职业武器的条件。
            local prefer_weapon = switch and item.destination_slot == -11
            if matches(plan, item.category) and not usable_weapon(item) then goto continue end
            if prefer_weapon and matches(plan, item.category) then
                if matching and (not replacement or compare(item, replacement)) then replacement = item end
            elseif matching and not prefer_weapon
                and (usable and compare(item, current) or not expected_ref and not current and fills_empty(item)) then
                local selected = plan.candidate
                if not selected or compare(item, selected) then plan.candidate = item end
            elseif usable and item.upgrade_count == 0 and compare(current, item) then
                -- 动作不支持的现穿武器，不能据面板淘汰背包中真正可用的同类武器。
                if matches(plan, current.category) and not usable_weapon(current) then goto continue end
                local fp = item.fingerprint
                local proof = state.proofs[fp]
                -- 已售、当前支配者变化或同指纹的额外副本都不能退回普通清包。
                if proof then
                    if proof.sold or claimed[fp] or proof.actor ~= plan.character_id or proof.slot ~= current.slot
                        or proof.dominator ~= current.fingerprint then goto continue end
                    claimed[fp] = true
                end
                plan.sales[slot] = { item_id = item.item_id, slot = slot, quantity = 1, subject_fingerprint = fp,
                    dominator_slot = current.slot, dominator_fingerprint = current.fingerprint,
                    requirements = item.requirements, proof = proof and proof.id }
                plan.protected = plan.protected - 1
            end
        end
        ::continue::
    end
    -- 交易要复核现穿实例。空武器槽或旧客户端没有动作资料时，只可从背包穿戴。
    if replacement then
        plan.candidate, plan.weapon_in_bag = replacement, replacement.item_id
    elseif switch and weapon and weapon.action_set and weapon.after_image
        and not plan.skip_starter_purchase and not expected_ref then
        plan.starter_weapon = starter
    end
    return plan
end

-- 只表达装备需求，不选择商店、定价或下单。先补职业武器，其余候选只接受唯一的明确升级。
function M.need(plan, offers)
    if not plan.free_slots or plan.free_slots < 1 then return end
    local options, best, starter = {}, nil, nil
    for _, offer in ipairs(offers) do
        local item = normalize(offer)
        local current = item and plan.equipped[item.destination_slot]
        if not current or not wearable(plan, current) or not wearable(plan, item) then goto continue end
        if matches(plan, item.category) and not usable_weapon(item) then goto continue end
        if item.item_id == plan.route_weapon then
            if plan.starter_weapon == item.item_id and item.destination_slot == -11 then
                if starter then return end
                starter = { item_id = item.item_id, destination_slot = -11, current_fingerprint = current.fingerprint }
            end
        elseif (item.destination_slot ~= -11 or not (plan.starter_weapon or plan.weapon_in_bag))
            and compare(item, current) then
            for _, owned in pairs(plan.bag) do
                if owned and owned.wearable and compare(owned, item) ~= nil then goto continue end
            end
            options[#options + 1] = item
            if not best or compare(item, best) then best = item end
        end
        ::continue::
    end
    if starter then return starter end
    if not best then return end
    for _, item in ipairs(options) do
        if item ~= best and not compare(best, item) then return end
    end
    return { item_id = best.item_id, destination_slot = best.destination_slot,
        current_fingerprint = plan.equipped[best.destination_slot].fingerprint }
end

return M
