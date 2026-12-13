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
