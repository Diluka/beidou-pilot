-- 每次回图只保留未发出的操作，不把上次交接的安全判定带进新会话。
local idle = require("lib.agent.idle_refuge")
local protocol = require("lib.agent.protocol")
local scroll = require("lib.navigation.scroll")
local config = require("lib.config")
local pet = require("lib.care.pet")
local io_module = require("lib.io")
local M = {}

local function blocked(window, game)
    local kind = window.operation.kind
    local guide = (kind == "pet_login" or kind == "pet_set_login") and game.dialog and game.dialog.npc_id == 9010000
    return game.shop and game.shop.open or game.dialog and game.dialog.dialog_open and not guide
end

function M.confirm(window, ctx)
    if blocked(window, ctx.game) then return false end
    -- 已经在穿的装备不因进副本而改走回城路线。是否真的受击由当前穿戴操作报告。
    if window.operation.kind == "pet_wear_set" and ctx.state.agent_manager.pq_guard then return true end
    return idle.confirm_ground(ctx, window.landing)
end

-- 只决定是否暂停跟随。野图高台仍须交回调度器连续两次核实，不能拿候选点直接开窗。
function M.can_resume(worker, ctx, world, window)
    if blocked(window, ctx.game) then return false end
    local risk = idle.map_risk(ctx)
    if not risk then return risk == false end
    if not config.enabled(worker.root, "refuge") or ctx.tick.time < (worker.next_platform or 0) then return false end
    worker.next_platform = ctx.tick.time + 1
    return idle.safe_here(ctx, world)
end

local function needs_return(window, ctx)
    local kind, game = window.operation.kind, ctx.game
    return (kind == "pet_set" or kind == "pet_set_login" or kind == "pet_fill" or kind == "pet_wear_set")
        and window.character_id == game.character.id and not (game.shop and game.shop.open)
        and not (game.dialog and game.dialog.dialog_open) and idle.map_risk(ctx) == true
end

-- 仅考虑本图资源所指的直达普通出口，目的地是否安全仍按实际落点复核。
-- 不让角色为找高台反复穿越刷怪层，也绝不把脚本门、付费传送当作回城。
function M.return_portal(worker, ctx)
    local window, world = worker.pet_window, ctx.game.world
    if ctx.state.agent_manager.pq_guard or window.checked_exit or window.scroll or not config.enabled(worker.root, "refuge")
        or not needs_return(window, ctx) then return end
    local data = ctx.scene.terrain
    local target = data and data.return_map
    if not target or target == world.map_id then return end
    local found
    for _, portal in ipairs(data.portals or {}) do
        if portal.target_map_id == target and portal.type == 2 and not portal.malformed
            and (not portal.script or portal.script == "") and portal.name and portal.name ~= "" and portal.x and portal.y then
            if found then return end
            found = portal
        end
    end
    if found then
        -- 同一待发操作至多换图一次，目的地仍有怪时回到地面避险，不能来回穿门。
        window.checked_exit = true
        window.request, worker.report.pet_refuge = nil, "return_portal"
        return {target_kind="crossing", map_id=world.map_id, target_map_id=target,
            portal=found.name, x=found.x, y=found.y}
    end
end

function M.step(worker, ctx, scheduler)
    local window, game = worker.pet_window, ctx.game
    local world, c = game.world, game.character
    if c.id ~= window.character_id then return nil, "pet_target_changed" end
    if world.dead or c.hp == 0 then return nil, "character_dead" end
    local refuge = config.enabled(worker.root, "refuge")
    local use_scroll = refuge and config.enabled(worker.root, "scroll")
    if window.scroll then
        if not window.scroll.sent and (not use_scroll or not needs_return(window, ctx)) then
            window.scroll = nil
            return
        end
        local phase, result = scroll.step(window.scroll, ctx)
        if window.scroll.sent then worker.scroll_used, window.checked_exit = true, true end
        if phase == "failed" then return nil, result end
        if phase ~= "confirmed" then return end
        io_module.event(ctx, "agent/scroll", {before = window.scroll.before, after = result, map_id = world.map_id})
        worker.report.scrolls, worker.next_check, window.scroll = result, 0, nil
    end
    if not pet.allowed(worker.root, window.operation.kind) then return nil, "management_disabled" end
    if blocked(window, game) then
        window.request, worker.report.pet_refuge = nil, "window_blocked"
        return
    end
    if ctx.state.agent_manager.pq_guard or idle.confirm_ground(ctx) then
        window.request, worker.report.pet_refuge = nil, nil
        return true
    end
    if not refuge then return nil, "management_disabled" end
    -- 没有可信直达门再用已实测的回城卷，执行前重查风险，卷模块复核余量和实际扣卷。
    if use_scroll and not window.checked_exit and not worker.scroll_used and (worker.report.scrolls or 0) > 10
        and needs_return(window, ctx) then
        for _, edge in ipairs(scroll.edges) do
            if edge.verified and edge.from == world.map_id then
                window.scroll = scroll.begin(ctx, edge)
                window.request, worker.report.pet_refuge = nil, "returning"
                return
            end
        end
    end
    local request = window.request
    if not request or request.map_id ~= world.map_id or request.scene_generation ~= world.scene_generation then
        window.request = {kind = "advance_refuge", ground_only = true, character_id = c.id,
            map_id = world.map_id, scene_generation = world.scene_generation,
            epoch = ctx.tick.script_id .. ":pet:" .. ctx.tick.index}
        worker.report.pet_refuge = "waiting"
        return
    end
    local fact = ctx.shared.read(protocol.REFUGE_TOPIC)
    if not fact or not scheduler or not scheduler.session_id or fact.session_id ~= scheduler.session_id
        or fact.value.epoch ~= request.epoch then return end
    local sample = fact.value
    worker.report.pet_refuge = sample.reason
    if sample.ready then
        if idle.confirm_ground(ctx, sample) then
            window.landing, window.request = sample, nil
            return true
        end
        window.request = nil
    end
end

return M
