-- 保守装备升级状态机。原生 inventory schema 只在本模块边界读取，内部只消费规范化实例。
local memory = require("legacy.lib.memory")
local move = require("lib.move")
local terrain = require("lib.terrain")
local growth_action = require("legacy.lib.growth_action")

local M = {}

local STAT_FIELDS = {
    "strength", "dexterity", "intelligence", "luck", "max_hp", "max_mp",
    "weapon_attack", "magic_attack", "weapon_defense", "magic_defense",
    "accuracy", "avoidability", "hands", "speed", "jump",
}
local REQUIREMENT_FIELDS = {"level", "job", "strength", "dexterity", "intelligence", "luck", "pop"}
local RULE_VERSION = 1

local function disposition(status, reason, block, action_owned, movement_owned)
    return {status = status, reason = reason, block_dynamic = block == true,
        action_owned = action_owned == true, movement_owned = movement_owned == true}
end

local function finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function decimal_string(value)
    if type(value) ~= "string" or value == "" or value:find("[^0-9]") then return nil end
    local normalized = value:gsub("^0+", "")
    return normalized == "" and "0" or normalized
end

local function decimal_compare(left, right)
    if #left ~= #right then return #left < #right and -1 or 1 end
    if left == right then return 0 end
    return left < right and -1 or 1
end

local function reference_scope(value)
    if type(value) ~= "string" then return nil end
    return value:match("^(eq1|[^|]+|[^|]+|[^|]+|[^|]+)|")
end

local function dense_singleton(values)
    if type(values) ~= "table" or #values ~= 1 then return nil end
    local count = 0
    for key in pairs(values) do
        if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then return nil end
        count = count + 1
    end
    if count ~= 1 or not finite_number(values[1]) or values[1] >= 0 or values[1] % 1 ~= 0 then return nil end
    return values[1]
end

local function normalize_item(raw)
    if type(raw) ~= "table" or raw.inventory_type ~= 1 or not finite_number(raw.item_id)
        or raw.item_id <= 0 or raw.item_id % 1 ~= 0 or not finite_number(raw.slot) or raw.slot % 1 ~= 0 then
        return nil
    end
    local equipment = raw.equipment
    local item = {
        item_id = raw.item_id,
        slot = raw.slot,
        raw = raw,
        schema_complete = type(equipment) == "table",
    }
    if type(equipment) ~= "table" then return item end
    item.object_ref = type(equipment.object_ref) == "string" and equipment.object_ref ~= "" and equipment.object_ref or nil
    item.reference_scope = reference_scope(item.object_ref)
    item.fingerprint = type(equipment.instance_fingerprint) == "string"
        and equipment.instance_fingerprint ~= "" and equipment.instance_fingerprint or nil
    item.ordinary = equipment.ordinary
    local destination_slot = dense_singleton(equipment.body_slots)
    item.destination_slot = destination_slot and math.tointeger(destination_slot) or nil
    item.remaining_upgrade_slots = equipment.remaining_upgrade_slots
    item.upgrade_count = equipment.upgrade_count
    item.attack_speed = equipment.attack_speed
    item.expiration = decimal_string(equipment.expiration)
    item.requirements_known = equipment.requirements_known
    item.requirements = {}
    item.stats = {}

    if item.ordinary ~= true or not item.destination_slot or not item.fingerprint or not item.reference_scope
        or not item.expiration or not finite_number(item.remaining_upgrade_slots) or item.remaining_upgrade_slots < 0
        or item.remaining_upgrade_slots % 1 ~= 0 or not finite_number(item.upgrade_count)
        or item.upgrade_count < 0 or item.upgrade_count % 1 ~= 0 then
        item.schema_complete = false
    end
    if item.destination_slot == -11 and (not finite_number(item.attack_speed)
        or item.attack_speed <= 0 or item.attack_speed % 1 ~= 0) then item.schema_complete = false end
    for _, field in ipairs(STAT_FIELDS) do
        local value = equipment[field]
        if not finite_number(value) then item.schema_complete = false else item.stats[field] = value end
    end
    local requirements = equipment.requirements
    if item.requirements_known ~= true or type(requirements) ~= "table" then
        item.schema_complete = false
    else
        for _, field in ipairs(REQUIREMENT_FIELDS) do
            local value = requirements[field]
            if not finite_number(value) or value < 0 or value % 1 ~= 0 then
                item.schema_complete = false
            else
                item.requirements[field] = value
            end
        end
    end
    return item
end

-- inventory 顶层完整性在这里一次验证；核心状态机不再直接读取 raw schema。
function M.normalize_inventory(inventory)
    if type(inventory) ~= "table" or inventory.status ~= "ok"
        or inventory.checksums_valid ~= true
        or type(inventory.unavailable) ~= "table" or #inventory.unavailable ~= 0
        or type(inventory.items) ~= "table" or type(inventory.equipped) ~= "table" then
        return nil, "inventory_unavailable"
    end
    local snapshot = {items = {}, items_by_slot = {}, equipped = {}, equipped_by_slot = {},
        by_fingerprint = {}, fingerprint_counts = {}}
    local function index(item)
        if not item.fingerprint then return end
        snapshot.by_fingerprint[item.fingerprint] = item
        snapshot.fingerprint_counts[item.fingerprint] = (snapshot.fingerprint_counts[item.fingerprint] or 0) + 1
    end
    for _, raw in ipairs(inventory.items) do
        if type(raw) == "table" and raw.inventory_type == 1 then
            local item = normalize_item(raw)
            if not item or item.slot <= 0 or snapshot.items_by_slot[item.slot] then
                return nil, "inventory_unavailable"
            end
            snapshot.items[#snapshot.items + 1] = item
            snapshot.items_by_slot[item.slot] = item
            index(item)
        end
    end
    for _, raw in ipairs(inventory.equipped) do
        local item = normalize_item(raw)
        if not item or item.slot >= 0 or snapshot.equipped_by_slot[item.slot] then
            return nil, "inventory_unavailable"
        end
        snapshot.equipped[#snapshot.equipped + 1] = item
        snapshot.equipped_by_slot[item.slot] = item
        index(item)
    end
    return snapshot
end

function M.state(store)
    local previous = store.equipment
    if type(previous) ~= "table" or previous.schema ~= 2 and previous.schema ~= 3 then
        store.equipment = {schema = 3, proofs = {}, legacy_sell_list = {}, protected = {},
            next_proof_sequence = 1}
        store.__dirty = true
    elseif previous.schema == 2 then
        local fence, next_sequence = previous.fence, 1
        if type(fence) == "table" and type(fence.current_fingerprint) == "string"
            and fence.proof_id == nil then
            fence.proof_id, next_sequence = "equipment-00000001", 2
        end
        store.equipment = {
            schema = 3,
            proofs = {},
            -- schema 2 only recorded an ambiguous content fingerprint. Keep it
            -- quarantined until a complete live snapshot can prove it again.
            legacy_sell_list = type(previous.sell_list) == "table" and previous.sell_list or {},
            protected = type(previous.protected) == "table" and previous.protected or {},
            fence = fence,
            next_proof_sequence = next_sequence,
        }
        store.__dirty = true
    end
    local state = store.equipment
    if type(state.proofs) ~= "table" then state.proofs, store.__dirty = {}, true end
    if type(state.legacy_sell_list) ~= "table" then state.legacy_sell_list, store.__dirty = {}, true end
    if type(state.protected) ~= "table" then state.protected, store.__dirty = {}, true end
    if not finite_number(state.next_proof_sequence) or state.next_proof_sequence < 1
        or state.next_proof_sequence % 1 ~= 0 then state.next_proof_sequence, store.__dirty = 1, true end
    local next_sequence = state.next_proof_sequence
    for _, proof in ipairs(state.proofs) do
        local sequence = type(proof) == "table" and type(proof.proof_id) == "string"
            and tonumber(proof.proof_id:match("^equipment%-(%d+)$")) or nil
        if sequence and sequence >= next_sequence then next_sequence = sequence + 1 end
    end
    if next_sequence ~= state.next_proof_sequence then
        state.next_proof_sequence, store.__dirty = next_sequence, true
    end
    if state.sell_list ~= nil or state.equipped ~= nil or state.candidates ~= nil then
        state.sell_list, state.equipped, state.candidates = nil, nil, nil
        store.__dirty = true
    end
    return state
end

function M.interrupt(ctx)
    local runtime = ctx.state and ctx.state.equipment_runtime
    if not runtime then return end
    runtime.mover, runtime.stable = nil, nil
end

local function save_store(ctx)
    local store, path = ctx.state and ctx.state.store, ctx.state and ctx.state.store_path
    if type(store) ~= "table" or type(path) ~= "string" then return false, "memory_unavailable" end
    return memory.save(store, path)
end

local function job_mask(job)
    if not finite_number(job) or job < 0 or job % 1 ~= 0 then return nil end
    local group = math.floor(job / 100)
    return ({[1] = 1, [2] = 2, [3] = 4, [4] = 8, [5] = 16})[group]
end

local function requirement_state(item, character, snapshot, replacing_slot)
    if not item.fingerprint then return "unknown", "identity_unknown" end
    if item.ordinary ~= true then return "unknown", "special_equipment" end
    if not item.destination_slot then return "unknown", "body_slots_unknown" end
    if not item.schema_complete or item.requirements_known ~= true then
        return "unknown", "requirements_or_attributes_unknown"
    end
    if type(character) ~= "table" then return "unknown", "character_unknown" end
    local requirements = item.requirements
    local required_job = requirements.job
    if required_job ~= 0 then
        local mask = job_mask(character.job)
        if not mask then return "unknown", "job_unknown" end
        if math.floor(required_job / mask) % 2 ~= 1 then return "incompatible", "job_incompatible" end
    end
    if requirements.pop > 0 then
        local pop = character.pop or character.fame
        if not finite_number(pop) then return "unknown", "pop_unknown" end
        if pop < requirements.pop then return "incompatible", "pop_requirement" end
    end

    local missing = false
    if not finite_number(character.level) then return "unknown", "level_unknown" end
    if character.level < requirements.level then missing = true end
    for _, field in ipairs({"strength", "dexterity", "intelligence", "luck"}) do
        if not finite_number(character[field]) or type(snapshot) ~= "table" then
            return "unknown", "attributes_unknown"
        end
        local before, after = character[field], character[field]
        for _, equipped in ipairs(snapshot.equipped) do
            if equipped.slot >= -19 then
                if not equipped.schema_complete or not finite_number(equipped.stats[field]) then
                    return "unknown", "attributes_unknown"
                end
                before = before + equipped.stats[field]
                if equipped.slot ~= replacing_slot then after = after + equipped.stats[field] end
            end
        end
        if not finite_number(item.stats[field]) then return "unknown", "attributes_unknown" end
        after = after + item.stats[field]
        -- 原生 canWearEquipment 先按当前总属性准入；换装后仍需保持要求，避免旧件或候选自身自举。
        if before < requirements[field] or after < requirements[field] then missing = true end
    end
    return missing and "later" or "now", missing and "future_requirements" or nil
end

local function weapon_category(item_id)
    return math.floor(item_id / 10000)
end

local function strictly_dominates(candidate, current)
    if not candidate.schema_complete or not current.schema_complete
        or candidate.destination_slot ~= current.destination_slot then return false end
    local candidate_category, current_category = weapon_category(candidate.item_id), weapon_category(current.item_id)
    if candidate.destination_slot == -5 and candidate_category ~= current_category then return false end
    if candidate.destination_slot == -11 then
        if candidate_category ~= current_category
            or not finite_number(candidate.attack_speed) or not finite_number(current.attack_speed)
            or candidate.attack_speed > current.attack_speed then return false end
    end
    local expiration_order = decimal_compare(candidate.expiration, current.expiration)
    if expiration_order < 0 or candidate.remaining_upgrade_slots < current.remaining_upgrade_slots then return false end
    local better = expiration_order > 0
        or candidate.destination_slot == -11 and candidate.attack_speed < current.attack_speed
    for _, field in ipairs(STAT_FIELDS) do
        if candidate.stats[field] < current.stats[field] then return false end
        if candidate.stats[field] > current.stats[field] then better = true end
    end
    return better
end

local function same_entry(left, right)
    return left and right and left.item_id == right.item_id and left.reason == right.reason
end

local function allocate_proof_id(state, store)
    local proof_id = string.format("equipment-%08d", state.next_proof_sequence)
    state.next_proof_sequence = state.next_proof_sequence + 1
    store.__dirty = true
    return proof_id
end

local function append_proof(state, store, old, new, destination_slot, proof_id)
    if not old or not old.fingerprint or not new or not new.fingerprint
        or not strictly_dominates(new, old) or state.protected[old.fingerprint] then return false end
    proof_id = proof_id or allocate_proof_id(state, store)
    for _, proof in ipairs(state.proofs) do
        if proof.proof_id == proof_id then return true end
    end
    state.proofs[#state.proofs + 1] = {
        schema = 1,
        proof_id = proof_id,
        quantity = 1,
        inventory_type = 1,
        item_id = old.item_id,
        content_signature = old.fingerprint,
        source = "dominated_swap",
        rule_version = RULE_VERSION,
        dominator = {
            inventory_type = 1,
            item_id = new.item_id,
            content_signature = new.fingerprint,
            slot = destination_slot,
        },
        handoff_status = "new",
    }
    store.__dirty = true
    return true
end

local function queue_old(state, store, old, new, destination_slot, snapshot, proof_id)
    if type(snapshot) ~= "table" then return false end
    local present = false
    for _, item in ipairs(snapshot.items) do
        if item.fingerprint == old.fingerprint and item.item_id == old.item_id and item.schema_complete then
            present = true
            break
        end
    end
    if not present then return false end
    return append_proof(state, store, old, new, destination_slot, proof_id)
end

local function migrate_legacy(state, store, snapshot, character)
    local kept = {}
    for _, entry in ipairs(state.legacy_sell_list) do
        local old
        if type(entry) == "table" and type(entry.instance_fingerprint) == "string"
            and finite_number(entry.item_id) and finite_number(entry.destination_slot)
            and type(entry.dominator_fingerprint) == "string" then
            for _, item in ipairs(snapshot.items) do
                if item.fingerprint == entry.instance_fingerprint and item.item_id == entry.item_id then
                    old = item
                    break
                end
            end
        end
        local dominator = old and snapshot.equipped_by_slot[entry.destination_slot] or nil
        local old_state = old and requirement_state(old, character, snapshot, entry.destination_slot) or "unknown"
        local dominator_state = dominator and requirement_state(
            dominator, character, snapshot, entry.destination_slot) or "unknown"
        if not old or not dominator or dominator.fingerprint ~= entry.dominator_fingerprint
            or old_state ~= "now" or dominator_state ~= "now"
            or not append_proof(state, store, old, dominator, entry.destination_slot) then
            kept[#kept + 1] = entry
        end
    end
    if #kept ~= #state.legacy_sell_list then
        state.legacy_sell_list = kept
        store.__dirty = true
    end
end

local function sale_file_exists(path)
    local file = io.open(path, "r")
    if not file then return false end
    file:close()
    return true
end

local function sale_path(ctx, status, proof_id)
    local root = ctx.state and ctx.state.bot_root or "/work/bot"
    return root .. "/equipment-sales/" .. status .. "/" .. proof_id .. ".json"
end

local function json_string(value)
    return '"' .. value:gsub('[%z\1-\31\\"]', function(char)
        local escapes = {['\\'] = '\\\\', ['"'] = '\\"', ['\b'] = '\\b', ['\f'] = '\\f',
            ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t'}
        return escapes[char] or string.format("\\u%04x", char:byte())
    end) .. '"'
end

local function proof_json(proof)
    local dominator = proof.dominator
    return table.concat({
        '{"content_signature":', json_string(proof.content_signature),
        ',"dominator":{"content_signature":', json_string(dominator.content_signature),
        ',"inventory_type":', tostring(dominator.inventory_type),
        ',"item_id":', tostring(dominator.item_id),
        ',"slot":', tostring(dominator.slot),
        '},"inventory_type":', tostring(proof.inventory_type),
        ',"item_id":', tostring(proof.item_id),
        ',"proof_id":', json_string(proof.proof_id),
        ',"quantity":', tostring(proof.quantity),
        ',"rule_version":', tostring(proof.rule_version),
        ',"schema":', tostring(proof.schema),
        ',"source":', json_string(proof.source), '}\n',
    })
end

local function sync_sale_files(ctx, proofs)
    local statuses = {}
    for _, proof in ipairs(proofs) do
        local proof_id = type(proof) == "table" and proof.proof_id or nil
        local dominator = type(proof) == "table" and proof.dominator or nil
        if type(proof_id) ~= "string" or not proof_id:match("^[%w_-]+$")
            or proof.schema ~= 1 or proof.quantity ~= 1 or proof.inventory_type ~= 1
            or not finite_number(proof.item_id) or proof.item_id <= 0 or proof.item_id % 1 ~= 0
            or type(proof.content_signature) ~= "string" or proof.content_signature == ""
            or proof.rule_version ~= RULE_VERSION or proof.source ~= "dominated_swap"
            or type(dominator) ~= "table" or dominator.inventory_type ~= 1
            or not finite_number(dominator.item_id) or dominator.item_id <= 0 or dominator.item_id % 1 ~= 0
            or not finite_number(dominator.slot) or dominator.slot >= 0 or dominator.slot % 1 ~= 0
            or type(dominator.content_signature) ~= "string" or dominator.content_signature == "" then
            return nil, "equipment_sale_proof_invalid"
        end
        local status
        for _, candidate in ipairs({"done", "unknown", "pending", "ready"}) do
            if sale_file_exists(sale_path(ctx, candidate, proof_id)) then
                status = candidate
                break
            end
        end
        if not status and proof.handoff_status == "new" then
            local destination = sale_path(ctx, "ready", proof_id)
            local temporary = destination .. ".tmp"
            local file = io.open(temporary, "w")
            if not file then return nil, "equipment_sale_write_failed" end
            local written = file:write(proof_json(proof))
            local closed = file:close()
            if not written or not closed then
                os.remove(temporary)
                return nil, "equipment_sale_write_failed"
            end
            if not os.rename(temporary, destination) then
                os.remove(temporary)
                if not sale_file_exists(destination) then return nil, "equipment_sale_move_failed" end
            end
            status = "ready"
        elseif not status then
            -- A published or claimed proof is at-most-once. If its marker is
            -- absent, the outcome is unknown and resident must never recreate it.
            status = proof.handoff_status == "new" and "new" or "unknown"
        end
        statuses[proof_id] = status
    end
    return statuses
end

local function sync_persistent(ctx, snapshot, protected, character)
    local store = ctx.state and ctx.state.store
    if type(store) ~= "table" then return false end
    local state, changed = M.state(store), false
    for fingerprint in pairs(state.protected) do
        if not protected[fingerprint] then state.protected[fingerprint], changed = nil, true end
    end
    for fingerprint, entry in pairs(protected) do
        if not same_entry(state.protected[fingerprint], entry) then
            state.protected[fingerprint], changed = entry, true
        end
    end
    migrate_legacy(state, store, snapshot, character)
    if changed then store.__dirty = true end
    if store.__dirty then
        local saved, reason = save_store(ctx)
        if not saved then return changed, reason or "memory_save_failed" end
    end

    local statuses, handoff_error = sync_sale_files(ctx, state.proofs)
    if not statuses then return changed, handoff_error end
    local kept, done = {}, {}
    for _, proof in ipairs(state.proofs) do
        local status = statuses[proof.proof_id]
        if status == "done" then
            done[#done + 1] = proof.proof_id
            changed = true
        else
            if proof.handoff_status ~= status then
                proof.handoff_status = status
                changed = true
            end
            kept[#kept + 1] = proof
        end
    end
    if #kept ~= #state.proofs then state.proofs = kept end
    if changed then
        store.__dirty = true
        local saved, reason = save_store(ctx)
        if not saved then return changed, reason or "memory_save_failed" end
    end
    for _, proof_id in ipairs(done) do
        for _, status in ipairs({"ready", "pending", "unknown", "done"}) do
            os.remove(sale_path(ctx, status, proof_id))
        end
    end
    return changed
end

local function height_at(platform, x)
    x = math.max(platform.left, math.min(platform.right, x))
    for index = 1, #platform.segments, 4 do
        local left, right, y1, y2 = platform.segments[index], platform.segments[index + 1],
            platform.segments[index + 2], platform.segments[index + 3]
        if x <= right then
            if right == left then return y1 end
            return y1 + (x - left) / (right - left) * (y2 - y1)
        end
    end
end

local function drops_to(source, target, model)
    local overlap_left, overlap_right = math.max(source.left, target.left), math.min(source.right, target.right)
    if overlap_right >= overlap_left then
        local samples = {[overlap_left] = true, [overlap_right] = true}
        for _, platform in ipairs({source, target}) do
            for index = 1, #platform.segments, 4 do
                local left, right = platform.segments[index], platform.segments[index + 1]
                if left >= overlap_left and left <= overlap_right then samples[left] = true end
                if right >= overlap_left and right <= overlap_right then samples[right] = true end
            end
        end
        for x in pairs(samples) do
            local source_y, target_y = height_at(source, x), height_at(target, x)
            if not source_y or not target_y then return true end
            if source_y - target_y < -model.drop_min then return true end
        end
        return false
    end
    local gap, source_x, target_x
    if source.right < target.left then
        gap, source_x, target_x = target.left - source.right, source.right - 8, target.left + 8
    else
        gap, source_x, target_x = source.left - target.right, source.left + 8, target.right - 8
    end
    if gap > model.drop_max then return false end
    local source_y, target_y = height_at(source, source_x), height_at(target, target_x)
    return not source_y or not target_y or source_y - target_y < -model.drop_min
end

local function graph_for(runtime, ctx, world)
    local scene = ctx.scene
    local terrain_scene = scene and scene.terrain
    if not terrain_scene or terrain_scene.status ~= "available" or type(terrain_scene.navigation) ~= "table"
        or type(terrain_scene.monster_spawns) ~= "table" then return nil, nil, "safe_model_unavailable" end
    if runtime.graph_generation ~= world.scene_generation then
        runtime.graph, runtime.graph_generation = nil, world.scene_generation
    end
    if not runtime.graph then
        local graph, reason = terrain.build(terrain_scene.navigation)
        if not graph then return nil, nil, reason or "safe_model_unavailable" end
        runtime.graph = graph
    end
    return runtime.graph, terrain_scene.monster_spawns
end

local function safe_platforms(graph, static_spawns, world)
    local sources = {}
    local function add_spawn(spawn)
        if type(spawn) ~= "table" or not finite_number(spawn.x) or not finite_number(spawn.y) then return false end
        local platform = terrain.platform_at(graph, spawn.x, spawn.y, graph.model.stand_height)
        if not platform then return false end
        sources[platform] = true
        return true
    end
    for _, spawn in ipairs(static_spawns) do if not add_spawn(spawn) then return nil end end
    for _, mob in ipairs(world.mobs or {}) do
        if mob.active ~= false and not add_spawn(mob) then return nil end
    end
    local adjacency = {}
    for from, source in ipairs(graph.platforms) do
        adjacency[from] = {}
        for to, target in ipairs(graph.platforms) do
            if from ~= to and drops_to(source, target, graph.model) then adjacency[from][#adjacency[from] + 1] = to end
        end
    end
    local reachable, queue = {}, {}
    for platform in pairs(sources) do reachable[platform], queue[#queue + 1] = true, platform end
    local cursor = 1
    while cursor <= #queue do
        local platform = queue[cursor]
        cursor = cursor + 1
        for _, target in ipairs(adjacency[platform]) do
            if not reachable[target] then reachable[target], queue[#queue + 1] = true, target end
        end
    end
    local safe = {}
    for index in ipairs(graph.platforms) do if not reachable[index] then safe[index] = true end end
    return safe
end

local function equip_map_reason(ctx, world)
    local terrain_scene = ctx.scene and ctx.scene.terrain
    if not terrain_scene or type(terrain_scene.monster_spawns) ~= "table" then
        return "safe_model_unavailable"
    end
    if #terrain_scene.monster_spawns > 0 or #(world.mobs or {}) > 0 then
        local config = ctx.state and ctx.state.bot and ctx.state.bot.config or {}
        local text = tostring(config.resident_equipment_safe_maps or ""):match("^%s*(.-)%s*$")
        local valid = text == "" or not text:find("[^%d,%s]")
            and not text:match("^,") and not text:match(",$") and not text:match(",%s*,")
        local allowed = false
        if valid then
            for token in text:gmatch("[^,]+") do
                token = token:match("^%s*(.-)%s*$")
                local map_id = token:match("^%d+$") and tonumber(token)
                if not map_id or map_id <= 0 then valid = false; break end
                if map_id == world.map_id then allowed = true end
            end
        end
        if not valid or not allowed then return "field_map_unverified" end
    end
end

local function safe_proof(runtime, ctx, world)
    local character = world.character
    local map_reason = equip_map_reason(ctx, world)
    if map_reason then return false, map_reason end
    if character.on_rope == true then
        for _, mob in ipairs(world.mobs or {}) do
            if mob.active ~= false and finite_number(mob.x) and finite_number(mob.y) then
                local dx, dy = mob.x - character.x, mob.y - character.y
                if dx * dx + dy * dy <= 200 * 200 then return false, "rope_monster_nearby" end
            end
        end
        return true, "rope"
    end
    if character.on_ground ~= true then return false, "character_not_grounded" end
    local graph, static_spawns, reason = graph_for(runtime, ctx, world)
    if not graph then return false, reason end
    if #static_spawns == 0 and #(world.mobs or {}) == 0 then return true, "town", graph end
    local safe = safe_platforms(graph, static_spawns, world)
    if not safe then return false, "safe_model_incomplete", graph end
    local platform = terrain.platform_at(graph, character.x, character.y, graph.model.stand_height)
    if not platform then return false, "safe_anchor_unavailable", graph, safe end
    return safe[platform] == true, "platform:" .. tostring(platform), graph, safe, platform
end

local function path_to_safe(graph, safe, from, ctx)
    if not graph or not safe or not from then return nil end
    local movement = ctx.game and ctx.game.character and ctx.game.character.movement
    local model = type(movement) == "table" and (type(movement.model) == "table" and movement.model or movement) or nil
    local speed = model and model.max_speed
    local jump = model and model.max_jump_height
    if not finite_number(speed) or speed <= 0 or not finite_number(jump) or jump <= 0 then return nil end
    local character = ctx.game.character
    local best
    for target in pairs(safe) do
        if target ~= from then
            local edges = terrain.plan(graph, from, target, {speed = speed, max_jump_height = jump})
            if edges then
                local platform = graph.platforms[target]
                local distance = math.abs((platform.left + platform.right) / 2 - character.x)
                if not best or #edges < #best.edges or (#edges == #best.edges and distance < best.distance) then
                    best = {target = target, edges = edges, distance = distance}
                end
            end
        end
    end
    return best
end

local function release_owned_input(ctx, runtime)
    local player = ctx.game and ctx.game.player
    if player then
        if type(player.move) == "function" then player.move(nil) end
        if type(player.skill) == "function" then player.skill(nil) end
    end
    runtime.mover = nil
end

local function stable(runtime, key, character)
    local anchor = runtime.stable
    if not anchor or anchor.key ~= key or math.abs(character.x - anchor.x) > 2 or math.abs(character.y - anchor.y) > 2 then
        runtime.stable = {key = key, x = character.x, y = character.y, count = 1}
        return false
    end
    anchor.count = anchor.count + 1
    anchor.x, anchor.y = character.x, character.y
    return anchor.count >= 2
end

local SAFE_EMPTY_CATEGORIES = {
    [100] = true, [101] = true, [102] = true, [103] = true, [104] = true,
    [106] = true, [107] = true, [108] = true, [110] = true,
}

local function useful_empty_slot_item(item)
    if not SAFE_EMPTY_CATEGORIES[weapon_category(item.item_id)] then return false end
    local better = false
    for _, field in ipairs(STAT_FIELDS) do
        if item.stats[field] < 0 then return false end
        if item.stats[field] > 0 then better = true end
    end
    return better
end

local function select_candidate(snapshot, character, expected_ref)
    local protected, selected = {}, nil
    for _, item in ipairs(snapshot.items) do
        if item.fingerprint then
            local state, reason = requirement_state(item, character, snapshot, item.destination_slot)
            if state ~= "now" then protected[item.fingerprint] = {item_id = item.item_id, reason = reason} end
            if state == "now" and item.object_ref then
                local current = snapshot.equipped_by_slot[item.destination_slot]
                local current_state, current_reason = "now", nil
                if current then
                    current_state, current_reason = requirement_state(current, character, snapshot, current.slot)
                    if current_state ~= "now" and current.fingerprint then
                        protected[current.fingerprint] = {item_id = current.item_id, reason = current_reason}
                    end
                end
                local overall_equipped = snapshot.equipped_by_slot[-5]
                local linked_safe = item.destination_slot ~= -6 or not overall_equipped
                    or weapon_category(overall_equipped.item_id) ~= 105
                local upgrade = linked_safe and (current and current_state == "now" and strictly_dominates(item, current)
                    or not current and useful_empty_slot_item(item))
                if upgrade and (not expected_ref or item.object_ref == expected_ref) then
                    if not selected or strictly_dominates(item, selected.item)
                        or (not strictly_dominates(selected.item, item) and item.fingerprint < selected.item.fingerprint) then
                        selected = {item = item, current = current}
                    end
                end
            end
        end
    end
    for _, item in ipairs(snapshot.equipped) do
        if item.fingerprint then
            local state, reason = requirement_state(item, character, snapshot, item.slot)
            if state ~= "now" then protected[item.fingerprint] = {item_id = item.item_id, reason = reason} end
        end
    end
    return selected, protected
end

-- Read-only admission preview: do not migrate the persistent state or recover a fence here.
function M.wants(ctx, world)
    local runtime = ctx.state.equipment_runtime
    local store = ctx.state.store
    if type(store) ~= "table" or runtime and (runtime.pending or runtime.unknown) then return false end
    local persistent = store.equipment
    if persistent ~= nil and (type(persistent) ~= "table"
        or persistent.schema ~= 2 and persistent.schema ~= 3) then return false end
    if persistent and persistent.fence ~= nil then return false end
    local character = world.character
    if world.monsters_known ~= true or not character or not finite_number(character.x) or not finite_number(character.y)
        or (character.on_ground ~= true and character.on_rope ~= true) or ctx.game.character.attacking == true
        or equip_map_reason(ctx, world) then return false end
    local snapshot = M.normalize_inventory(ctx.game.inventory)
    if not snapshot then return false end
    local selected = select_candidate(snapshot, world.character)
    if not selected then return false end
    local key = table.concat({selected.item.fingerprint,
        selected.current and selected.current.fingerprint or "empty",
        selected.item.destination_slot, tostring(world.scene_generation)}, "|")
    return not runtime or runtime.rejected ~= key
end

local function confirm_pending(ctx, runtime, snapshot, pending)
    local equipped = snapshot.equipped_by_slot[pending.destination_slot]
    local source = snapshot.items_by_slot[pending.source_slot]
    if not equipped or equipped.fingerprint ~= pending.target.fingerprint
        or equipped.reference_scope ~= pending.target.reference_scope
        or source and source.object_ref == pending.target.object_ref then return end
    local store = ctx.state and ctx.state.store
    if type(store) ~= "table" then return disposition("fault", "memory_unavailable") end
    local state = M.state(store)
    queue_old(state, store, pending.current, equipped, pending.destination_slot, snapshot,
        pending.fence and pending.fence.proof_id)
    local fence = state.fence
    state.fence = nil
    store.__dirty = true
    local saved, reason = save_store(ctx)
    if not saved then
        state.fence = fence or pending.fence
        store.__dirty = true
        return disposition("fault", reason or "memory_save_failed")
    end
    runtime.pending, runtime.unknown, runtime.intent, runtime.stable, runtime.rejected = nil, nil, nil, nil, nil
    return disposition("idle", "equipment_confirmed")
end

local function recover_persistent_fence(ctx, snapshot)
    local store = ctx.state and ctx.state.store
    if type(store) ~= "table" then return disposition("fault", "memory_unavailable") end
    local state = M.state(store)
    local fence = state.fence
    if fence == nil then return end
    if type(fence) ~= "table" or type(fence.target_fingerprint) ~= "string"
        or type(fence.target_reference_scope) ~= "string" or type(fence.source_object_ref) ~= "string"
        or not finite_number(fence.source_slot) or fence.source_slot <= 0
        or not finite_number(fence.destination_slot) or fence.destination_slot >= 0
        or fence.current_fingerprint ~= nil and (type(fence.proof_id) ~= "string"
            or not fence.proof_id:match("^[%w_-]+$")) then
        return disposition("unknown", "equip_fence_invalid")
    end
    local equipped = snapshot.equipped_by_slot[fence.destination_slot]
    local source = snapshot.items_by_slot[fence.source_slot]
    if equipped and equipped.fingerprint == fence.target_fingerprint
        and equipped.reference_scope == fence.target_reference_scope
        and (not source or source.object_ref ~= fence.source_object_ref) then
        local old = type(fence.current_fingerprint) == "string" and snapshot.by_fingerprint[fence.current_fingerprint]
            or nil
        queue_old(state, store, old, equipped, fence.destination_slot, snapshot, fence.proof_id)
        state.fence = nil
        store.__dirty = true
        local saved, reason = save_store(ctx)
        if not saved then
            state.fence = fence
            store.__dirty = true
            return disposition("fault", reason or "memory_save_failed")
        end
        return disposition("idle", "equipment_confirmed_after_restart")
    end
    if fence.status ~= "unknown" then
        fence.status = "unknown"
        store.__dirty = true
        local saved, reason = save_store(ctx)
        if not saved then return disposition("fault", reason or "memory_save_failed") end
    end
    return disposition("unknown", "equip_result_unknown")
end

function M.step(ctx, world, observe_only, expected_ref)
    ctx.state.equipment_runtime = ctx.state.equipment_runtime or {}
    local runtime = ctx.state.equipment_runtime
    local now = world.now or 0
    local snapshot, snapshot_error = M.normalize_inventory(ctx.game and ctx.game.inventory)
    if not snapshot then
        if runtime.pending then
            if now - runtime.pending.requested_at >= 2 then
                runtime.unknown, runtime.pending = runtime.pending, nil
                return disposition("unknown", "equip_result_unknown")
            end
            return disposition("waiting", "equip_confirmation_pending", true)
        end
        if runtime.unknown then return disposition("unknown", "equip_result_unknown") end
        if runtime.mover then release_owned_input(ctx, runtime) end
        return disposition("idle", snapshot_error)
    end

    if runtime.pending then
        local confirmed = confirm_pending(ctx, runtime, snapshot, runtime.pending)
        if confirmed then return confirmed end
        if world.scene_generation ~= runtime.pending.scene_generation or now - runtime.pending.requested_at >= 2 then
            runtime.unknown, runtime.pending = runtime.pending, nil
            return disposition("unknown", "equip_result_unknown")
        end
        return disposition("waiting", "equip_confirmation_pending", true)
    end
    if runtime.unknown then
        local confirmed = confirm_pending(ctx, runtime, snapshot, runtime.unknown)
        if confirmed then return confirmed end
        return disposition("unknown", "equip_result_unknown")
    end
    local recovered = recover_persistent_fence(ctx, snapshot)
    if recovered then return recovered end
    if observe_only then return disposition("idle", "admission_unavailable") end
    if world.monsters_known ~= true then
        if runtime.mover then release_owned_input(ctx, runtime) end
        runtime.stable = nil
        return disposition("idle", "monsters_unavailable")
    end

    local character = world.character
    local selected, protected = select_candidate(snapshot, character, expected_ref)
    local _, persistence_error = sync_persistent(ctx, snapshot, protected, character)
    if persistence_error then return disposition("fault", persistence_error) end
    if not selected then
        if runtime.mover then release_owned_input(ctx, runtime) end
        runtime.intent, runtime.stable, runtime.rejected = nil, nil, nil
        return disposition("idle", "no_strict_upgrade")
    end

    local intent_key = table.concat({selected.item.fingerprint,
        selected.current and selected.current.fingerprint or "empty",
        selected.item.destination_slot, tostring(world.scene_generation)}, "|")
    if runtime.intent ~= intent_key then
        if runtime.mover then release_owned_input(ctx, runtime) end
        runtime.intent, runtime.stable, runtime.rejected = intent_key, nil, nil
    end
    if runtime.rejected == intent_key then return disposition("idle", "equip_rejected") end

    local raw_character = ctx.game and ctx.game.character or {}
    local combat_active = ctx.state.hunt_action == "combat" or raw_character.attacking == true
        or character and finite_number(character.hp) and character.hp <= 0
    if combat_active then
        if runtime.mover then release_owned_input(ctx, runtime) end
        runtime.stable = nil
        return disposition("idle", "combat_active")
    end

    if runtime.mover then
        local status, reason = move.step(runtime.mover, ctx, world)
        if status == "running" then
            return disposition("claiming", "seeking_safe_platform", true, true, true)
        end
        runtime.mover = nil
        runtime.stable = nil
        if status == "failed" then return disposition("fault", reason or "safe_move_failed") end
        return disposition("claiming", "safe_arrival_pending", true)
    end

    if not character or not finite_number(character.x) or not finite_number(character.y) then
        return disposition("idle", "character_unavailable")
    end
    local safe, anchor, graph, safe_set, current = safe_proof(runtime, ctx, world)
    if not safe then
        if raw_character.action_idle ~= true then return disposition("idle", "action_busy") end
        local plan = path_to_safe(graph, safe_set, current, ctx)
        if not plan then return disposition("idle", anchor or "safe_anchor_unavailable") end
        local mover = move.new(graph)
        local ok, reason = mover and move.set_path(mover, plan.edges)
        if not ok then return disposition("fault", reason or "safe_move_failed") end
        runtime.mover = mover
        return disposition("claiming", "seeking_safe_platform", true)
    end

    if raw_character.action_idle ~= true then
        runtime.stable = nil
        return disposition("idle", "action_busy")
    end
    if not stable(runtime, anchor, character) then return disposition("claiming", "safe_stabilizing", true) end

    local equip = ctx.game and ctx.game.player and ctx.game.player.equip
    if type(equip) ~= "function" then return disposition("idle", "equip_unsupported") end
    local store = ctx.state and ctx.state.store
    if type(store) ~= "table" then return disposition("fault", "memory_unavailable") end
    local state = M.state(store)
    local proof_id = selected.current and allocate_proof_id(state, store) or nil
    local fence = {
        status = "admitting",
        target_fingerprint = selected.item.fingerprint,
        target_reference_scope = selected.item.reference_scope,
        source_slot = selected.item.slot,
        source_object_ref = selected.item.object_ref,
        current_fingerprint = selected.current and selected.current.fingerprint or nil,
        proof_id = proof_id,
        destination_slot = selected.item.destination_slot,
        scene_generation = world.scene_generation,
        rule_version = RULE_VERSION,
    }
    state.fence = fence
    store.__dirty = true
    local saved, save_reason = save_store(ctx)
    if not saved then return disposition("fault", save_reason or "memory_save_failed") end

    local accepted, reason = growth_action.submit(ctx, "equipment", "equip", "equip", {
        object_ref = selected.item.object_ref,
        destination_slot = selected.item.destination_slot,
    }, function()
        return equip(selected.item.object_ref, selected.item.destination_slot)
    end)
    if not accepted then
        state.fence = nil
        store.__dirty = true
        local cleared, clear_reason = save_store(ctx)
        if not cleared then
            state.fence = fence
            store.__dirty = true
            return disposition("fault", clear_reason or "memory_save_failed")
        end
        if reason == "lease_unavailable" then
            -- 仲裁已启用但没有可用租约：事务未派发，撤掉 fence 后保持等待。
            return disposition("waiting", reason, true)
        end
        runtime.rejected = intent_key
        return disposition("fault", reason or "equip_rejected")
    end
    fence.status = "pending"
    runtime.pending = {
        target = selected.item,
        current = selected.current,
        source_slot = selected.item.slot,
        destination_slot = selected.item.destination_slot,
        scene_generation = world.scene_generation,
        requested_at = now,
        fence = fence,
    }
    return disposition("claiming", reason or "equip_requested", true, true)
end

return M
