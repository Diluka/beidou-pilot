-- 每次回图只保留未发出的操作，不把上次交接的安全判定带进新会话。
local idle = require("lib.agent.idle_refuge")
local protocol = require("lib.agent.protocol")
local scroll = require("lib.navigation.scroll")
local io_module = require("lib.io")
local M = {}

local function blocked(window, game)
    local kind = window.operation.kind
    local guide = (kind == "pet_login" or kind == "pet_set_login") and game.dialog and game.dialog.npc_id == 9010000
    return game.shop and game.shop.open or game.dialog and game.dialog.dialog_open and not guide
end

function M.confirm(window, ctx)
    return not blocked(window, ctx.game) and idle.confirm_ground(ctx, window.landing)
end

-- 仅考虑本图资源所指的直达普通出口，目的地是否安全仍按实际落点复核。
-- 不让角色为找高台反复穿越刷怪层，也绝不把脚本门、付费传送当作回城。
function M.return_portal(worker, ctx)
    local window, game, scene = worker.pet_window, ctx.game, ctx.scene
    local world, c = game.world, game.character
    if window.checked_exit or not worker.job.purchase or window.character_id ~= c.id or not c.on_ground
        or not scene or scene.map_id ~= world.map_id or scene.scene_generation ~= world.scene_generation
        or scene.character_id ~= c.id or blocked(window, game) or game.dialog and game.dialog.dialog_open then return end
    local data = scene.terrain
    local target = data and data.return_map
    if not target or target == world.map_id or data.status ~= "available" or not data.monster_spawns
        or #data.monster_spawns == 0 or not game.scene.monsters_complete then return end
    window.checked_exit = true
    if idle.confirm_ground(ctx, {x=c.x, y=c.y, hp=c.hp, check_here=true}) then return end
    local found
    for _, portal in ipairs(data.portals or {}) do
        if portal.target_map_id == target and portal.type == 2 and not portal.malformed
            and (not portal.script or portal.script == "") and portal.name and portal.name ~= "" and portal.x and portal.y then
            if found then return end
            found = portal
        end
    end
    if found then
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
    if window.scroll then
        if not window.scroll.sent and (blocked(window, game) or game.dialog and game.dialog.dialog_open) then
            window.scroll = nil
            return
        end
        local phase, result = scroll.step(window.scroll, ctx)
        if window.scroll.sent then worker.scroll_used = true end
        if phase == "failed" then return nil, result end
        if phase ~= "confirmed" then return end
        io_module.event(ctx, "agent/scroll", {before = window.scroll.before, after = result, map_id = world.map_id})
        worker.report.scrolls, worker.next_check, window.scroll = result, 0, nil
    end
    if blocked(window, game) then
        window.request, worker.report.pet_refuge = nil, "window_blocked"
        return
    end
    if idle.confirm_ground(ctx) then
        window.request, worker.report.pet_refuge = nil, nil
        return true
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
    elseif sample.reason == "no_refuge" and worker.job.purchase and not worker.scroll_used
        and c.on_ground and c.x == sample.x and c.y == sample.y and not (game.dialog and game.dialog.dialog_open)
        and (worker.report.scrolls or 0) > 10 then
        -- 只在首购流程没有安全地面时借用已验证的直达回城卷。执行时仍由卷模块复核余量与扣卷。
        for _, edge in ipairs(scroll.edges) do
            if edge.verified and edge.from == world.map_id then
                window.scroll = scroll.begin(ctx, edge)
                window.request, worker.report.pet_refuge = nil, "returning"
                return
            end
        end
    end
end

return M
