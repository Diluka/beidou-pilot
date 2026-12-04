-- The coordinator must supply a fresh, worker-specific admission decision.
-- Absence is not permission. This runner never clears another session's input.
local scheduler = require("legacy.lib.scheduler")
local character_state = require("legacy.lib.state")
local memory_store = require("legacy.lib.memory")
local receipt = require("legacy.lib.growth_receipt")
local growth_arbiter = require("legacy.lib.growth_arbiter")
local world_module = require("lib.world")
local modules = {
    equipment = require("legacy.lib.equipment"),
    ap = require("legacy.lib.ap_guard"),
    sp = require("legacy.lib.skill_allocator"),
}
local M = {}
local memory_keys = {equipment = "equipment_runtime", ap = "ap_guard", sp = "skill_allocator"}

local function has_receipt(state, worker)
    local memory = state[memory_keys[worker]]
    local equipment = worker == "equipment" and state.store and state.store.equipment
    return not not (memory and (memory.pending or memory.unknown)
        or type(equipment) == "table" and equipment.fence ~= nil)
end

function M.step(ctx, world, worker, admission, equipment_ref)
    local state = ctx.state
    state.growth_scheduler = state.growth_scheduler or scheduler.new()
    -- Pending/unknown states must be observed even after admission is withdrawn;
    -- the original state machines never dispatch while resolving those states.
    local resolving = has_receipt(state, worker)
    if not resolving then
        if admission == nil then return "waiting", "admission_unavailable" end
        if admission ~= worker then return "waiting", "admission_denied" end
        local character = world.character
        if world.ready ~= true or not character or character.hp == nil or character.hp <= 0
            or character.max_hp == nil or character.max_hp <= 0 or character.mp == nil
            or character.max_mp == nil or character.max_mp <= 0 or not world.inventory then
            return "waiting", "observation_unavailable"
        end
        local status = ctx.game.player.status()
        if not status or not status.slots or not status.slots.item or type(status.held) ~= "table" then
            return "waiting", "item_slot_unknown"
        end
        if status.slots.item.input_action ~= nil or status.slots.item.protection_releasing then
            return "waiting", "item_slot_busy"
        end
        for _, key in ipairs(status.held) do
            if key == "use_item" then return "waiting", "item_slot_busy" end
        end
    end
    local result, ran = scheduler.run(state.growth_scheduler, worker, world.now or 0, 1, 0.2, function()
        return assert(modules[worker], "unknown growth worker").step(ctx, world, resolving or admission ~= worker, equipment_ref)
    end)
    return result.status, result.reason, result.block_dynamic == true, ran
end

local active_primary = {idle = true, hunt = true, follow = true}

-- T4.3 R2：admission 依据主控直接发布的 bot.controller_context；窗口串唯一，
-- 不再依赖 coordinator goal 代际。
local function admission(ctx, world, worker)
    local fact = ctx.shared.read("bot.growth_admission")
    local control_fact = ctx.shared.read("bot.controller_context")
    if not fact or not control_fact then return nil, "admission_unavailable" end
    local control, grant = control_fact.value, fact.value
    if type(control) ~= "table" or type(grant) ~= "table"
        or control.status ~= "ready" or control.controller_session_id ~= grant.controller_session_id
        or not world.character or world.character.id ~= control.character_id
        or grant.worker ~= worker or grant.session_id ~= ctx.tick.script_id
        or control.scene_generation ~= ctx.tick.scene_generation
        or grant.scene_generation ~= ctx.tick.scene_generation
        or type(grant.window) ~= "string" or grant.window ~= control.growth_window then
        return nil, "admission_denied"
    end
    local controller = ctx.tick.session_status(control.controller_session_id)
    if not controller or controller.status ~= "running" or controller.control_released ~= true then
        return nil, "controller_release_pending"
    end
    -- supply 收货许可由主控 controller_context 直接投影：本窗口 token 必须与主控
    -- 当前 supply 窗口一致且窗口未过期，不再中转 coordinator goal。
    local supply_scope = false
    if control.phase == "supply_hold" and worker == "equipment" and type(grant.equipment_ref) == "string" then
        supply_scope = control.kind == "supply" and control.status == "ready"
            and type(control.growth_supply_token) == "string"
            and control.growth_supply_token == grant.workflow_token
            and type(grant.workflow_deadline) == "number" and os.time() < grant.workflow_deadline
    end
    if not (control.phase == nil and active_primary[control.kind] and grant.equipment_ref == nil or supply_scope) then
        return nil, "admission_denied"
    end
    return grant.window, nil, grant.equipment_ref
end

local config_keys = {equipment = "resident_equipment_enabled", ap = "resident_ap_enabled", sp = "resident_sp_enabled"}

function M.main(ctx, worker)
    local state = ctx.state
    if not state.bot then
        local root = state.bot_root or "/work/bot"
        character_state.bot_root = root
        state.bot = character_state.new()
        if worker == "equipment" then state.store_path = root .. "/memory.lua" end
    end
    local world = world_module.observe(ctx)
    if worker ~= "equipment" and not state.growth_receipt_path then
        if not world.character or not world.character.id or world.character.id == 0 then
            return {worker = worker, status = "waiting", reason = "character_unavailable"}
        end
        local path = (state.bot_root or "/work/bot") .. "/growth-" .. worker .. ".receipt.lua"
        local pending, reason = receipt.load(path)
        if reason then return {worker = worker, status = "fault", reason = reason} end
        state.growth_receipt_path = path
        if pending then state[memory_keys[worker]] = {unknown = pending} end
    end
    local window, reason, equipment_ref = admission(ctx, world, worker)
    local retire = ctx.shared.read("bot.growth_retire")
    local control_fact = retire and ctx.shared.read("bot.controller_context")
    local control = control_fact and control_fact.value
    local retiring = retire and type(control) == "table" and control.controller_session_id == retire.session_id
        and control.kind == "supply" and retire.value[worker] == ctx.tick.script_id
    if retiring or state.bot.config[config_keys[worker]] == 0 then
        window, reason = nil, retiring and "supply_handoff" or "disabled"
    end
    local enabled = not retiring and state.bot.config[config_keys[worker]] ~= 0
    -- T4.2b：有效 admission 窗口还要先持有主控 normal 排他租约，收到 grant 的下一
    -- tick 才提交事务；窗口结束/撤销/禁用时 want=false，由 growth_arbiter 交回租约。
    -- admission 值（worker 名）与窗口字符串是两回事：M.step 比较前者，租约 key 用后者。
    local admitted = window ~= nil and window ~= state.finished_growth_window
    growth_arbiter.window(ctx, worker, admitted and window or nil)
    -- Pending/unknown receipt 继续只观察原状态机，不受租约门禁阻塞。
    local claiming = admitted and not has_receipt(state, worker) and growth_arbiter.pending(ctx)
    if worker == "equipment" then
        local equipment = state.equipment_runtime
        if (not window or claiming) and equipment and equipment.mover then
            ctx.game.player.stop("owned")
            modules.equipment.interrupt(ctx)
        end
        if enabled and world.ready and not state.store then state.store = memory_store.load(state.store_path, world.now) end
    end
    local result, detail, blocking, ran
    if claiming then
        -- 未授权不提交事务；报告 blocking 让控制器 growth_admission 保留 claim。
        result, detail, blocking, ran = "claiming", "arbiter_pending", true, false
    else
        result, detail, blocking, ran = M.step(ctx, world, worker, admitted and worker or nil, equipment_ref)
    end
    if window and ran and not blocking then state.finished_growth_window = window end
    if detail == "admission_unavailable" then detail = reason or detail end
    if retiring then
        local self = ctx.tick.session_status(ctx.tick.script_id)
        if not has_receipt(state, worker) and self and self.control_released then
            return "done", "supply_handoff"
        end
        detail = "supply_release_pending"
    end
    local character = world.character
    local character_id = character and character.id
    local scene_generation = ctx.tick.scene_generation
    local demand
    if enabled and not window and world.ready and character_id and character_id > 0
        and character.hp and character.hp > 0 and world.inventory then
        local cached = state.growth_demand
        if not cached or cached.character_id ~= character_id or cached.scene_generation ~= scene_generation
            or world.now >= cached.next_at then
            local wanted, waiting = modules[worker].wants(ctx, world)
            cached = {character_id = character_id, scene_generation = scene_generation, next_at = world.now + 0.5,
                wanted = wanted == true, waiting = waiting}
            state.growth_demand = cached
        end
        demand = cached.wanted
        if not demand and not has_receipt(state, worker) then detail = cached.waiting or detail end
    else state.growth_demand = nil end
    local report = {worker = worker, status = result, reason = detail, window = window, blocking = blocking == true,
        demand = demand, character_id = character_id, scene_generation = scene_generation}
    ctx.shared.publish("bot.growth." .. worker, report, 1500, "role")
    return report
end

return M
