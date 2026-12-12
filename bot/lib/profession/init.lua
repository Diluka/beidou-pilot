-- 新主控只接受一个确定的四转目标；职业链和 SP 目标都来自同一份模板。
local defaults = require("defaults")
local routes = require("lib.profession.skill_templates")
local receipt = require("lib.profession.growth_receipt")
local ap = require("lib.profession.ap_guard")
local sp = require("lib.profession.skill_allocator")
local M = {}

local function stage_of(template, character)
    if not character or type(character.job) ~= "number" then return nil, "character_unavailable" end
    if character.job == 0 then return 0 end
    local stage = routes.job_stage(template, character.job)
    if not stage then return nil, "job_route_mismatch" end
    return stage
end

function M.new(root, character)
    -- 通用配置读取会覆盖重复键；职业目标不能按最后一行猜测。
    local file = io.open(root .. "/config.conf", "r")
    if not file then return nil, "target_job_required" end
    local target
    local ap_enabled, sp_enabled = defaults.resident_ap_enabled, defaults.resident_sp_enabled
    for line in file:lines() do
        local key, value = line:match("^([%w_]+)=(.-)\r?$")
        if key == "target_job" then
            if target ~= nil then
                file:close()
                return nil, "target_job_duplicate"
            end
            target = value
        elseif key == "resident_ap_enabled" then
            ap_enabled = tonumber(value) or defaults.resident_ap_enabled
        elseif key == "resident_sp_enabled" then
            sp_enabled = tonumber(value) or defaults.resident_sp_enabled
        end
    end
    file:close()
    if not target or target == "" then return nil, "target_job_required" end
    local target_job = target:match("^%d%d%d$") and tonumber(target)
    local template = routes.templates[routes.by_job[target_job]]
    if not template or template.jobs[4] ~= target_job then return nil, "target_job_invalid" end
    local stage, reason = stage_of(template, character)
    if not stage then return nil, reason end

    -- 沿用每个角色的原收据，切换版本或关掉开关也必须先确认已派发的动作。
    local ap_path, sp_path = root .. "/growth-ap.receipt.lua", root .. "/growth-sp.receipt.lua"
    local previous_ap, ap_error = receipt.load(ap_path)
    if ap_error then return nil, ap_error end
    local previous_sp, sp_error = receipt.load(sp_path)
    if sp_error then return nil, sp_error end
    return {
        target_job = target_job,
        character_id = character.id,
        template = template,
        ap_enabled = ap_enabled ~= 0,
        sp_enabled = sp_enabled ~= 0,
        ap = {growth_receipt_path = ap_path, ap_guard = {unknown = previous_ap}},
        sp = {growth_receipt_path = sp_path, skill_allocator = {unknown = previous_sp}, profession_template = template},
    }
end

-- 只看当前职业与等级，不把预计转职当作已经成功，跨多级也只返回紧邻一阶。
function M.due(memory, character)
    local stage, reason = stage_of(memory.template, character)
    if not stage then return nil, reason end
    if character.id ~= memory.character_id then return nil, "character_changed" end
    if type(character.level) ~= "number" then return nil, "character_unavailable" end
    local level = routes.advance_level(memory.template, stage)
    if level and character.level >= level then return memory.template.jobs[stage + 1] end
end

local function unresolved(worker)
    return worker.pending or worker.unknown
end

local function observable(world)
    local character = world.character
    return world.ready == true and character and character.id and character.id > 0 and character.job ~= nil
end

-- 只读探测，未决收据由 step 持续观察，不为超时、缺书、预算用尽等情况抢占动态目标。
function M.wants(ctx, memory, world)
    if unresolved(memory.ap.ap_guard) or unresolved(memory.sp.skill_allocator) then return false end
    local character = world.character
    if not observable(world) or character.hp == 0 then return false end
    local job, reason = M.due(memory, character)
    if reason then return false end
    if job then return true end
    if character.job == 0 then return false end
    if memory.ap_enabled and ap.wants({state = memory.ap, game = ctx.game}, world) then return true end
    return memory.sp_enabled and sp.wants({state = memory.sp, game = ctx.game}, world) == true
end

function M.step(ctx, memory, world, can_submit)
    -- 独立状态避免覆盖主控 ctx.state；确认所在 tick 不启动下一笔事务。
    -- 暂失角色事实仍让原状态机处理超时和换图，但不能用不完整的快照确认。
    local observing_ap = unresolved(memory.ap.ap_guard)
    if observing_ap or unresolved(memory.sp.skill_allocator) then
        if not observable(world) then
            world = {ready = false, now = world.now, scene_generation = world.scene_generation}
        end
        if observing_ap then return ap.step({state = memory.ap, game = ctx.game}, world, true) end
        return sp.step({state = memory.sp, game = ctx.game}, world, true)
    end
    if not observable(world) then
        return {status = "waiting", reason = "observation_unavailable"}
    end
    local character = world.character
    local job, reason = M.due(memory, character)
    if reason then return {status = "fault", reason = reason} end
    if not can_submit then return {status = "idle", reason = "admission_unavailable"} end
    if character.hp == 0 then return {status = "waiting", reason = "character_dead"} end
    if job then return {status = "advance", job = job, reason = "job_advancement_due"} end
    if character.job == 0 then return {status = "idle", reason = "awaiting_first_job"} end
    local result
    if memory.ap_enabled then
        result = ap.step({state = memory.ap, game = ctx.game}, world, false)
        if result.status ~= "idle" then return result end
    end
    if memory.sp_enabled then return sp.step({state = memory.sp, game = ctx.game}, world, false) end
    return result or {status = "idle", reason = "disabled"}
end

return M
