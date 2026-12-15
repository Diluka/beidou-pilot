-- 战斗会话的短期背景。每个已关趋势桶只结算一次，按秒、角色站位格压缩，
-- 不留对象或逐拍位置；只比较实时图之前的部分，不给两秒内的同一笔收支两次权重。
local M = {}

local function same_context(a, b)
    return a.other_players == b.other_players and a.party_relation == b.party_relation
        and a.exp_sharing == b.exp_sharing and a.party_status == b.party_status
        and a.party_id == b.party_id and a.party_generation == b.party_generation
end

local function add(total, part)
    if part.hp_observed_ms and part.hp_observed_ms > 0 then
        total.hp_observed_ms = (total.hp_observed_ms or 0) + part.hp_observed_ms
        total.hp_down_observed = (total.hp_down_observed or 0) + part.hp_down_observed
        total.hp_up_observed = (total.hp_up_observed or 0) + part.hp_up_observed
        total.loss_bins = (total.loss_bins or 0) + (part.loss_bins or (part.hp_down_observed > 0 and 1 or 0))
    end
    if part.exp_observed_ms and part.exp_observed_ms > 0 then
        total.exp_observed_ms = (total.exp_observed_ms or 0) + part.exp_observed_ms
        total.exp_received = (total.exp_received or 0) + part.exp_received
    end
end

function M.observe(state, graph)
    local window, context = state.trend_window, graph.player_context
    if not context or context.other_players == "incomplete" then
        state.recent = nil
        return
    end
    local scene, now, history = window.scene, graph.last_sample_ms, state.recent
    -- task 生命周期由执行体隔离。即使同图重进、同名队伍或不同轮次复用对象号，也不拼接。
    if not history or history.scene.run_id ~= scene.run_id or history.scene.request_id ~= scene.request_id
        or history.scene.map_id ~= scene.map_id
        or history.scene.generation ~= scene.generation or history.scene.terrain_version ~= scene.terrain_version
        or history.scene.character_id ~= scene.character_id or history.scope ~= window.scope
        or history.max_hp ~= graph.max_hp or history.now > now or not same_context(history.context, context) then
        history = {scene = scene, scope = window.scope, context = context, max_hp = graph.max_hp, seconds = {}}
        state.recent = history
    end
    history.now = now
    local bins = graph.encounter
    for i = 1, #bins - 1 do
        local bin = bins[i]
        if not history.last or bin.at_ms > history.last then
            history.last = bin.at_ms
            local id = bin.actor_cell_id
            if id then
                local second = bin.at_ms // 1000
                local slot = second % 30
                local row = history.seconds[slot]
                if not row or row.second ~= second then
                    row = {second = second, cells = {}}
                    history.seconds[slot] = row
                end
                local cell = row.cells[id] or {from_ms = bin.from_ms or bin.first_ms}
                cell.to_ms = bin.last_ms
                add(cell, bin)
                row.cells[id] = cell
            end
        end
    end
    local id = bins[#bins].actor_cell_id
    if not id then return end
    local result = {cell_id = id, pressure = "unknown", yield = "unknown"}
    for _, row in pairs(history.seconds) do
        local cell = row.cells[id]
        if cell and now - cell.from_ms <= 30000 and cell.to_ms <= graph.from_ms then
            result.from_ms = math.min(result.from_ms or cell.from_ms, cell.from_ms)
            result.to_ms = math.max(result.to_ms or cell.to_ms, cell.to_ms)
            add(result, cell)
        end
    end
    if not result.to_ms then return end
    -- 背景至少覆盖一个完整趋势窗，且反复出现损失（每秒净降 5% 或总降 10%）；
    -- 不把一次波动延长成持续高压，也不把恢复等同于使用药品。
    if result.hp_observed_ms and result.hp_observed_ms >= 2000 and graph.max_hp and graph.max_hp > 0 then
        local scale = graph.max_hp * result.hp_observed_ms / 1000
        local high = result.loss_bins >= 2 and (result.hp_down_observed - result.hp_up_observed >= scale * 0.05
            or result.hp_down_observed >= scale * 0.1)
        result.pressure = high and "high" or "limited"
    end
    if result.exp_observed_ms and result.exp_observed_ms >= 2000 then
        result.yield = result.exp_received > 0 and "observed" or "none_observed"
    end
    return result
end

return M
