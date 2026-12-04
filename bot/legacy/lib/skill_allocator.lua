local template_data = require("legacy.skill_templates")
local receipt = require("legacy.lib.growth_receipt")
local growth_action = require("legacy.lib.growth_action")
local M = {}

local function disposition(status, reason, block, action_owned)
    return {status = status, reason = reason, block_dynamic = block == true,
        action_owned = action_owned == true}
end

local function skill_facts(skills, skill_id)
    local entry = skills[tostring(skill_id)] or skills[skill_id]
    if type(entry) == "number" then return entry, nil, true end
    if type(entry) ~= "table" then return 0, nil, false end
    local level = entry.level
    if type(level) ~= "number" then return 0, entry.master_level, false end
    return level, entry.master_level, true
end

local function job_stage(template, job)
    for stage, expected in ipairs(template.jobs) do
        if expected == job then return stage end
    end
end

local function select_template(configured, job)
    local template_id = configured
    if template_id == nil or template_id == "" or template_id == "auto" then
        template_id = template_data.by_job[job] or template_data.first_job_defaults[job]
        if not template_id then return nil, "skill_route_required" end
    end
    local template = template_data.templates[template_id]
    if not template then return nil, "skill_template_unknown" end
    if not job_stage(template, job) then return nil, "job_route_mismatch" end
    return template
end

local function native_stage(skill_id)
    local group = math.floor(skill_id / 10000)
    if group < 100 then return nil end
    local last = group % 10
    if last == 1 then return 3 end
    if last == 2 then return 4 end
    if group % 100 == 0 then return 1 end
    return 2
end

local function stage_cap(template, stage, level)
    local budget = template.stages[stage].budget
    local cap
    if stage == 1 then
        local start = template.first_job == 200 and 8 or 10
        cap = level >= start and 1 + (level - start) * 3 or 0
    elseif stage == 2 then
        cap = math.max(0, level * 3 - 89)
    elseif stage == 3 then
        cap = math.max(0, level * 3 - 209)
    else
        cap = math.max(0, level * 3 - 357)
    end
    return math.min(budget, cap)
end

local function stage_invested(template, skills, current_stage)
    local targets = {}
    for funding_stage, stage in ipairs(template.stages) do
        for _, goal in ipairs(stage.goals) do
            local skill_id, target = goal[1], goal[2]
            targets[skill_id] = targets[skill_id] or {}
            targets[skill_id][funding_stage] = math.max(targets[skill_id][funding_stage] or 0, target)
        end
    end

    local invested = {0, 0, 0, 0}
    for key, entry in pairs(skills) do
        local skill_id = tonumber(key)
        local level = type(entry) == "table" and entry.level or entry
        if skill_id and type(level) == "number" and level > 0 then
            local remaining = level
            local planned = targets[skill_id]
            local previous_target = 0
            if planned then
                for funding_stage = 1, current_stage do
                    local target = planned[funding_stage] or previous_target
                    local increment = math.max(0, target - previous_target)
                    local allocated = math.min(remaining, increment)
                    invested[funding_stage] = invested[funding_stage] + allocated
                    remaining = remaining - allocated
                    previous_target = math.max(previous_target, target)
                end
            end
            local stage = native_stage(skill_id)
            if stage and remaining > 0 then invested[stage] = invested[stage] + remaining end
        end
    end
    return invested
end

local function current_target_before(template, funding_stage, skill_id)
    local target = 0
    for stage = 1, funding_stage - 1 do
        for _, goal in ipairs(template.stages[stage].goals) do
            if goal[1] == skill_id then target = math.max(target, goal[2]) end
        end
    end
    return target
end

local function facts_key(world, template)
    local character = world.character
    local parts = {
        tostring(character.id), tostring(character.job), tostring(character.level), tostring(character.sp),
        tostring(character.skills_complete), tostring(world.scene_generation), template.id, tostring(template.revision),
    }
    local seen = {}
    for _, stage in ipairs(template.stages) do
        for _, goal in ipairs(stage.goals) do
            local skill_id = goal[1]
            if not seen[skill_id] then
                seen[skill_id] = true
                local level, master, present = skill_facts(character.skills, skill_id)
                parts[#parts + 1] = table.concat({skill_id, level, tostring(master), tostring(present)}, ":")
            end
        end
    end
    return table.concat(parts, "|")
end

local function select_candidate(ctx, world, memory, update_template)
    local character = world.character
    if world.ready ~= true then return nil, disposition("idle", "world_unavailable") end
    if not character or type(character.job) ~= "number" or type(character.level) ~= "number" then
        return nil, disposition("idle", "character_unavailable")
    end
    if character.skills_complete ~= true or type(character.skills) ~= "table" then
        return nil, disposition("idle", "skills_incomplete")
    end
    if type(character.sp) ~= "number" then return nil, disposition("idle", "sp_unavailable") end

    local config = ctx.state.bot and ctx.state.bot.config or {}
    local template, select_error = select_template(config.skill_template, character.job)
    if not template then return nil, disposition("idle", select_error) end
    local current_stage = job_stage(template, character.job)
    if update_template and memory.template_id ~= template.id then
        memory.template_id, memory.deferred = template.id, {}
    end
    local deferred = memory.template_id == template.id and (memory.deferred or {}) or {}
    local skills = character.skills

    local advance_level = ({30, 70, 120})[current_stage]
    if advance_level and character.level >= advance_level then
        return nil, disposition("idle", "awaiting_job_advancement")
    end
    if character.sp <= 0 then return nil, disposition("idle", "sp_empty") end

    local invested = stage_invested(template, skills, current_stage)
    local key = facts_key(world, template)
    local route_budget_exhausted = false
    for funding_stage = 1, current_stage do
        local cap = stage_cap(template, funding_stage, character.level)
        if invested[funding_stage] >= cap then
            route_budget_exhausted = true
        else
            for _, goal in ipairs(template.stages[funding_stage].goals) do
                local skill_id, target = goal[1], goal[2]
                local level, master, present = skill_facts(skills, skill_id)
                if level < target then
                    if not present and funding_stage == 4 then
                        -- 四转技能缺失表示尚未获取或任务未解锁；继续扫描后续目标。
                    elseif funding_stage == 4 and (type(master) ~= "number" or master <= level) then
                        -- 四转未学会或被当前 master/task 上限卡住：继续扫描后续目标。
                    elseif funding_stage < 4 and type(master) == "number" and master <= level then
                        return nil, disposition("fault", "skill_cap_mismatch:" .. tostring(skill_id))
                    elseif deferred[skill_id] ~= key then
                        local prior_target = current_target_before(template, funding_stage, skill_id)
                        local stage_room = cap - invested[funding_stage]
                        if level >= prior_target and stage_room > 0 then
                            local skill_up = ctx.game.player and ctx.game.player.skill_up
                            if type(skill_up) ~= "function" then
                                return nil, disposition("idle", "skill_up_unsupported")
                            end
                            return {skill_id = skill_id, level = level, key = key, skill_up = skill_up}
                        end
                    end
                end
            end
        end
    end
    if route_budget_exhausted then return nil, disposition("idle", "route_budget_exhausted") end
    return nil, disposition("idle", "skill_plan_complete_or_deferred")
end

function M.wants(ctx, world)
    local memory = ctx.state.skill_allocator or {}
    if memory.pending or memory.unknown then return false end
    if ctx.state.bot and ctx.state.bot.config.resident_sp_enabled == 0 then return false end
    local selected, failure = select_candidate(ctx, world, memory)
    if not selected then return false, failure.reason end
    if ctx.state.growth_receipt_path then
        local pending, reason = receipt.load(ctx.state.growth_receipt_path)
        if pending or reason then return false, reason or "growth_receipt_pending" end
    end
    return true
end

function M.step(ctx, world, observe_only)
    ctx.state.skill_allocator = ctx.state.skill_allocator or {}
    local memory = ctx.state.skill_allocator
    local character = world.character
    local now = world.now or 0
    local path = ctx.state.growth_receipt_path
    local function confirm(candidate)
        if not path then return true end
        local spent = type(candidate.sp) == "number" and type(character.sp) == "number" and character.sp < candidate.sp
        local levelled = type(candidate.character_level) == "number" and type(character.level) == "number"
            and character.level > candidate.character_level
        if not spent and not levelled then return false end
        return receipt.clear(path)
    end

    if memory.pending then
        local pending = memory.pending
        local identity_changed = character and (
            (character.id ~= nil and character.id ~= pending.character_id)
            or (character.job ~= nil and character.job ~= pending.job))
        local scene_changed = world.scene_generation ~= nil
            and world.scene_generation ~= pending.scene_generation
        if identity_changed or scene_changed then
            ctx.game.player.stop("owned")
            memory.unknown, memory.pending = pending, nil
            return disposition("unknown", "skill_context_changed")
        end
        local skills_complete = character and character.skills_complete == true
            and type(character.skills) == "table"
        if skills_complete then
            local level = skill_facts(character.skills, pending.skill_id)
            if level == pending.level + 1 then
                ctx.game.player.stop("owned")
                memory.pending = nil
                if not confirm(pending) then
                    memory.unknown = pending
                    return disposition("unknown", "skill_up_unknown")
                end
                return disposition("idle", "skill_confirmed")
            end
            if level ~= pending.level then
                ctx.game.player.stop("owned")
                memory.unknown, memory.pending = pending, nil
                return disposition("unknown", "skill_confirmation_mismatch")
            end
        end
        if now - pending.requested_at >= 2 then
            ctx.game.player.stop("owned")
            memory.unknown, memory.pending = pending, nil
            return disposition("unknown", "skill_up_unknown")
        end
        return disposition("waiting", "skill_confirmation_pending", true)
    end

    if memory.unknown then
        local unknown = memory.unknown
        if character and character.id == unknown.character_id and (not path or character.job == unknown.job)
            and character.skills_complete == true and type(character.skills) == "table"
            and type(unknown.level) == "number" and type(unknown.skill_id) == "number"
            and skill_facts(character.skills, unknown.skill_id) == unknown.level + 1 and confirm(unknown) then
            memory.unknown = nil
        else
            return disposition("unknown", "skill_up_unknown")
        end
    end

    if observe_only then return disposition("idle", "admission_unavailable") end
    local selected, failure = select_candidate(ctx, world, memory, true)
    if not selected then return failure end
    memory.deferred = memory.deferred or {}
    local skill_id, level, key, skill_up = selected.skill_id, selected.level, selected.key, selected.skill_up
    local pending = {
        skill_id = skill_id,
        level = level,
        sp = character.sp,
        character_level = character.level,
        job = character.job,
        character_id = character.id,
        scene_generation = world.scene_generation,
        requested_at = world.now or 0,
    }
    if path then
        local saved, reason = receipt.record(path, pending)
        if not saved then return disposition("fault", reason) end
    end
    ctx.game.player.stop("owned")
    local ok, reason = growth_action.submit(ctx, "sp", "skill_up", "skill_up", {skill_id = skill_id},
        function()
            return skill_up(skill_id)
        end)
    if ok then
        memory.pending = pending
        return disposition("claiming", reason or "skill_up_requested", true, true)
    end
    if reason == "lease_unavailable" then
        -- 仲裁已启用但没有可用租约：不提交事务，撤掉本 tick 的 receipt 后保持等待。
        if path and not receipt.clear(path) then
            memory.unknown = pending
            return disposition("unknown", "receipt_clear_failed")
        end
        return disposition("waiting", reason, true)
    end
    if path and (not receipt.rejected(reason) or not receipt.clear(path))
        or tostring(reason):find("unknown", 1, true)
        or tostring(reason):find("confirmation_pending", 1, true) then
        memory.unknown = pending
        return disposition("unknown", reason or "skill_up_unknown")
    end
    memory.deferred[skill_id] = key
    return disposition("fault", reason or "skill_up_rejected")
end

return M
