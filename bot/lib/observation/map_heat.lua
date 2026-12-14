-- Passive standing-platform observations and a separate selected-target view.
local storage = require("lib.observation.map_heat_storage")
local M = {}
local PROFILE_VERSION, FLUSH_S, MIN_EXP_S = 2, 10, 60 -- v2 samples awarded combat EXP only
local geometry = setmetatable({}, {__mode = "k"})

function M.context(ctx, config, graph)
    local character, inventory = ctx.game.character, ctx.game.inventory
    if not character or not graph or not inventory or inventory.status ~= "ok"
        or inventory.checksums_valid ~= true or type(inventory.equipped) ~= "table" then return nil end
    local id = math.tointeger(character.id)
    local level, job = math.tointeger(character.level), math.tointeger(character.job)
    if not id or id <= 0 or not level or level < 1 or not job then return nil end
    local weapon = 0 -- A readable equipment list without the weapon slot means unarmed.
    for _, item in ipairs(inventory.equipped) do
        if item.slot == -11 then
            weapon = math.tointeger(item.item_id)
            if not weapon or weapon <= 0 then return nil end
            break
        end
    end
    -- The v2 key includes these fixed profile defaults for matching existing snapshots.
    -- Only an action's explicit annotation may specify a different attack profile.
    config = config or {}
    local mode = config.attack_mode or "unclassified"
    if mode ~= "melee" and mode ~= "ranged" and mode ~= "skill" and mode ~= "unclassified" then return nil end
    local skill = mode == "skill" and math.tointeger(config.attack_skill_id) or 0
    if mode == "skill" and skill <= 0 then return nil end
    local skills = character.skills
    local skill_level = 0
    if skill ~= 0 then
        if character.skills_complete ~= true or type(skills) ~= "table" then return nil end
        local record = skills[tostring(skill)]
        if record then
            skill_level = math.tointeger(record.level)
            if not skill_level or skill_level < 0 then return nil end
        end
    end
    local ranged_id = math.tointeger(config.ranged_skill_id or 3000002) or 0
    local ranged = type(skills) == "table" and skills[tostring(ranged_id)]
    local range_level = type(skills) == "table" and character.skills_complete ~= false
        and (ranged and ranged.level or 0) or (config.ranged_skill_level or 0)
    local parts = {PROFILE_VERSION, id, (level - 1) // 10, job, mode, weapon, skill, skill_level,
        config.attack_range or 110, config.min_range or 60, ranged_id, range_level,
        config.ranged_skill_bonus_per_level or 15, config.skill_mp_cost or 10, config.ammo_item_id or 2060000}
    for i, value in ipairs(parts) do
        if i ~= 5 then
            if type(value) ~= "number" or value ~= value or math.abs(value) == math.huge then return nil end
            parts[i] = ("%.14g"):format(value):gsub("%+", "")
        end
    end
    if not geometry[graph] then
        local hash = 2166136261
        for _, platform in ipairs(graph.platforms) do
            for i = 0, #platform.segments do
                -- A delimiter preserves the boundaries between ordered platform segments.
                local token = i == 0 and "|" or ("%.14g,"):format(platform.segments[i])
                for j = 1, #token do hash = ((hash ~ token:byte(j)) * 16777619) & 0xffffffff end
            end
        end
        geometry[graph] = ("%08x"):format(hash)
    end
    parts[#parts + 1] = geometry[graph]
    return table.concat(parts, ":")
end

function M.new(root)
    return {root = root}
end

-- Copy just the selected target. Missing or untrusted HP breaks the sequence baseline.
function M.target(mob, platform)
    local target = {object_id = mob.object_id, template_id = mob.template_id, platform = platform}
    local seq, hp = mob.hp_sequence, mob.hp_percent
    if mob.hp_source == "server_mob_hp" and type(seq) == "number" and seq > 0 and seq % 1 == 0
        and type(hp) == "number" and hp >= 1 and hp <= 100 and hp % 1 == 0 then
        target.sequence, target.hp = seq, hp
    end
    return target
end

local function flush(s, time, wall)
    if not s.dirty then return true end
    s.next_write = time + FLUSH_S
    s.doc.updated_at_ms = wall * 1000
    local ok, err = storage.save(s.root, s.doc, wall // 86400, s.preferred_context)
    if ok then s.dirty = false end
    return ok, err
end

-- The caller supplies only projected, grounded samples. `visit` is the
-- confirmed hunt visit object; a first sample without it may establish a baseline.
function M.observe(s, sample)
    local time, wall = sample.time, sample.wall
    if s.time and time <= s.time then return true end
    s.time = time
    local prev = s.previous
    local current = sample.active and sample.platform and sample.key and sample or nil
    s.previous = current
    local result, reason = true, nil
    if s.doc and sample.map_id and s.doc.map_id ~= sample.map_id then
        result, reason = flush(s, time, wall)
        s.doc, s.dirty, s.next_write, s.preferred_context = nil, false, nil, nil
    end
    local day = wall // 86400
    if current and sample.visit and prev and not sample.overrun and time - prev.time <= 2
        and prev.map_id == sample.map_id and prev.scene == sample.scene and prev.platform == sample.platform
        and prev.key == sample.key and prev.wall // 86400 == day then
        if not s.doc then
            if s.load_map == sample.map_id and time < s.load_after then return result, reason end
            local doc, load_reason = storage.load(s.root, sample.map_id)
            if not doc then
                s.load_map, s.load_after = sample.map_id, time + FLUSH_S
                return false, load_reason
            end
            s.doc, s.next_write = doc, time + FLUSH_S
            if load_reason then result, reason = false, load_reason end
        end
        if s.counted_visit ~= sample.visit then s.counted_visit, s.counted_contexts = sample.visit, {} end
        local count_visit = not s.counted_contexts[sample.key]
        local ctx = s.doc.contexts[sample.key]
        if not ctx then ctx = {platforms = {}}; s.doc.contexts[sample.key] = ctx end
        local platform = ("%d"):format(sample.platform)
        local row = ctx.platforms[platform]
        if not row then row = {days = {}}; ctx.platforms[platform] = row end
        local day_key = tostring(day)
        local d = row.days[day_key]
        if not d then
            d = {dwell_s = 0, exp_s = 0, visits = 0, exp_samples = 0, unknown_exp_samples = 0, targets = {}}
            row.days[day_key] = d
        end
        if count_visit then
            d.visits = d.visits + 1
            s.counted_contexts[sample.key] = true
        end
        local elapsed = time - prev.time
        d.dwell_s = d.dwell_s + elapsed
        local exp = sample.exp
        if sample.level == prev.level and type(exp) == "number" and type(prev.exp) == "number"
            and prev.exp >= 0 and exp >= prev.exp and exp < math.huge then
            d.exp_delta_observed = (d.exp_delta_observed or 0) + exp - prev.exp
            d.exp_s = d.exp_s + elapsed
            d.exp_samples = d.exp_samples + 1
        else
            d.unknown_exp_samples = d.unknown_exp_samples + 1
        end
        local target, before = sample.target, prev.target
        if target then
            local target_key, template = ("%d"):format(target.platform), ("%d"):format(target.template_id)
            local t = d.targets[target_key]
            if not t then t = {samples = 0, mob_templates = {}}; d.targets[target_key] = t end
            t.samples = t.samples + 1
            t.mob_templates[template] = (t.mob_templates[template] or 0) + 1
            if before and target.object_id == before.object_id and target.template_id == before.template_id
                and target.platform == before.platform and before.sequence and target.sequence == before.sequence + 1
                and target.hp < before.hp then
                t.hp_drop_percent = (t.hp_drop_percent or 0) + before.hp - target.hp
                t.hp_drop_samples = (t.hp_drop_samples or 0) + 1
            end
        end
        s.dirty, s.preferred_context = true, sample.key
    end
    if s.dirty and (sample.ended or time >= s.next_write) then
        local ok, err = flush(s, time, wall)
        if not ok then result, reason = false, err end
    end
    return result, reason
end

function M.read(root, map_id, key, wall)
    local platforms = {}
    if not key then return platforms end
    local doc, reason = storage.load(root, map_id)
    if reason then return nil, reason end
    storage.expire(doc, (wall or os.time()) // 86400)
    local ctx = doc.contexts[key]
    if not ctx then return platforms end
    for platform, row in pairs(ctx.platforms) do
        local r = {dwell_s = 0, exp_s = 0, visits = 0, exp_samples = 0,
            unknown_exp_samples = 0, targets = {}, attribution = "standing_platform_observed"}
        for day, d in pairs(row.days) do
            r.last_sample_day = math.max(r.last_sample_day or 0, tonumber(day))
            for _, f in ipairs({"dwell_s", "exp_s", "visits", "exp_samples", "unknown_exp_samples", "exp_delta_observed"}) do
                if d[f] ~= nil then r[f] = (r[f] or 0) + d[f] end
            end
            for id, target in pairs(d.targets) do
                local t = r.targets[id]
                if not t then t = {samples = 0, mob_templates = {}}; r.targets[id] = t end
                t.samples = t.samples + target.samples
                for _, f in ipairs({"hp_drop_percent", "hp_drop_samples"}) do
                    if target[f] ~= nil then t[f] = (t[f] or 0) + target[f] end
                end
                for template, n in pairs(target.mob_templates) do
                    t.mob_templates[template] = (t.mob_templates[template] or 0) + n
                end
            end
        end
        if r.dwell_s > 0 then r.exp_coverage = r.exp_s / r.dwell_s end
        if r.exp_s >= MIN_EXP_S and r.exp_delta_observed ~= nil then
            r.exp_per_minute = r.exp_delta_observed * 60 / r.exp_s
        end
        platforms[platform] = r
    end
    return platforms
end

return M
