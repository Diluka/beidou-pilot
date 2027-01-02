-- 转职和 SP 共用四转目标；原版自动 AP 只依赖实际职业。
local config = require("lib.config")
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

local function route(root)
    if not config.enabled(root, "sp") and not config.enabled(root, "advance") then return end
    local settings = config.read_values(root) or {}
    if settings.target_job_duplicate then return nil, "target_job_duplicate" end
    local target = settings.target_job
    if not target or target == "" then return nil, "target_job_required" end
    local target_job = target:match("^%d%d%d$") and tonumber(target)
    local template = routes.templates[routes.by_job[target_job]]
    if not template or template.jobs[4] ~= target_job then return nil, "target_job_invalid" end
    return template
end

-- 切换路线时只替换计划；保留所有已派发事务及原角色身份，直到实际点数核实。
function M.refresh(memory)
    local root = memory.root
    local revision = config.revision(root)
    if memory.revision == revision then return end
    memory.revision = revision
    memory.template, memory.route_error = route(root)
    memory.target_job = memory.template and memory.template.jobs[4]
    memory.sp.profession_template = memory.template
    memory.refuge, memory.landing = nil, nil
end

function M.new(root, character)
    -- 沿用每个角色的原收据，切换版本或关掉开关也必须先确认已派发的动作。
    local ap_path, sp_path = root .. "/growth-ap.receipt.lua", root .. "/growth-sp.receipt.lua"
    local previous_ap, ap_error = receipt.load(ap_path)
    local previous_sp, sp_error = receipt.load(sp_path)
    local memory = {
        root = root,
        character_id = character.id,
        receipt_error = ap_error or sp_error,
        ap = {growth_receipt_path = ap_path, ap_guard = {unknown = previous_ap}},
        sp = {growth_receipt_path = sp_path, skill_allocator = {unknown = previous_sp}},
    }
    M.refresh(memory)
    return memory
end

-- 只看当前职业与等级，不把预计转职当作已经成功，跨多级也只返回紧邻一阶。
function M.due(memory, character)
    if memory.receipt_error then return nil, memory.receipt_error end
    if not character or character.id ~= memory.character_id then return nil, "character_changed" end
    if memory.route_error then return nil, memory.route_error end
    if not memory.template then return end
    local stage, reason = stage_of(memory.template, character)
    if not stage then return nil, reason end
    if not config.enabled(memory.root, "advance") then return end
    if type(character.level) ~= "number" then return nil, "character_unavailable" end
    local level = routes.advance_level(memory.template, stage)
    if level and character.level >= level then return memory.template.jobs[stage + 1] end
end

local function observable(world)
    local character = world.character
    return world.ready == true and character and character.id and character.id > 0 and character.job ~= nil
end

-- pending 可能需要撤槽，交给获选后的 step；unknown 只核对迟到的事实，不长期占用独占窗口。
function M.inspect(ctx, memory, world)
    for _, kind in ipairs({"ap", "sp"}) do
        local state = memory[kind]
        local worker = state.ap_guard or state.skill_allocator
        if worker.pending then return {status = "waiting", pending = kind} end
        if worker.unknown then
            local allocator = kind == "ap" and ap or sp
            return allocator.observe({state = state, game = ctx.game}, observable(world) and world or {})
        end
    end
    if not observable(world) then return {status = "waiting", reason = "observation_unavailable"} end
    local character = world.character
    local job, reason = M.due(memory, character)
    -- 路线错误只停转职和 SP。AP 仍须按原角色的实际职业和独立授权判断。
    if reason and reason ~= memory.route_error and reason ~= "job_route_mismatch" then
        return {status = "fault", reason = reason}
    end
    if character.hp == 0 then return {status = "waiting", reason = "character_dead"} end
    if job then return {status = "waiting", job = job, reason = "job_advancement_due"} end
    local ap_enabled = config.enabled(memory.root, "ap")
    if character.job ~= 0 and (not memory.retry_at or world.now >= memory.retry_at) then
        local can_ap = ap_enabled and ap.wants({state = memory.ap, game = ctx.game}, world)
        local can_sp = not reason and config.enabled(memory.root, "sp")
            and sp.wants({state = memory.sp, game = ctx.game}, world)
        if can_ap or can_sp then return {status = "waiting", ap = can_ap, sp = can_sp} end
    end
    if reason then return {status = "fault", reason = reason} end
    if not memory.template and not ap_enabled then return {status = "disabled"} end
    return {status = "idle", reason = character.job == memory.target_job and "at_target_job" or "awaiting_level"}
end

-- 只处理本会话仍在等待的加点。旧凭证或超时后的 unknown 不能借新事务的拒绝解锁。
local function rejection_reason(ctx, world, pending)
    local slot = ctx.game.player.status().slots.transaction
    if slot.feedback_session_id ~= ctx.tick.script_id then return end
    if slot.dispatched then pending.dispatched = true end
    if pending.dispatched or slot.dispatched ~= false or slot.effect ~= "rejected" then return end
    if world.scene_generation ~= pending.scene_generation or not world.character
        or world.character.id ~= pending.character_id or world.character.job ~= pending.job then return end
    -- 入口拒绝会清空意图；原生受理后的拒绝必须仍对应同一动作、同一目标技能。
    if slot.input_action then
        local action = pending.skill_id and "skill_up" or "auto_ap"
        if slot.session_id ~= ctx.tick.script_id or slot.input_action ~= action
            or slot.input_skill_id ~= pending.skill_id then return end
    end
    return slot.reason
end

function M.step(ctx, memory, world, kind)
    -- 独立状态避免覆盖主控 ctx.state；确认所在 tick 不启动下一笔事务。
    -- 暂失角色事实仍让原状态机处理超时和换图，但不能用不完整的快照确认。
    local state = memory[kind]
    local worker = state.ap_guard or state.skill_allocator
    local allocator = kind == "ap" and ap or sp
    local pending = worker.pending
    if pending then
        if not observable(world) then
            world = {ready = false, now = world.now, scene_generation = world.scene_generation}
        end
        local reason = rejection_reason(ctx, world, pending)
        if reason then
            ctx.game.player.stop("owned")
            worker.pending = nil
            local cleared, err = receipt.clear(state.growth_receipt_path)
            if not cleared then
                worker.unknown = pending
                return {status = "unknown", reason = err}
            end
            -- 沿用两秒确认窗口，持续拒绝时让回动态控制，不推迟到级转职。
            memory.retry_at = pending.requested_at + 2
            return {status = "rejected", reason = reason}
        end
        return allocator.observe({state = state, game = ctx.game}, world)
    end
    return allocator.step({state = state, game = ctx.game}, world)
end

return M
