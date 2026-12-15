-- 只读交战图。运动是相对角色的，不把接近当仇恨，也不把窗口的收支分摊到对象上。
local M = {}

function M.rank(graph, now_ms, recent)
    local at, width = graph.last_sample_ms, graph.bin_ms
    local fresh = now_ms >= at and now_ms - at < width
    local result = {
        at_ms = at, attribution = "encounter", pressure = "unknown", yield = "unknown",
        potions = "unknown", targets = {}, recent = fresh and recent or nil,
    }
    local down, up, losses, hp_ms, exp, exp_ms = 0, 0, 0, 0, 0, 0
    local first_count, last_count, last_hp, last_exp
    for _, bin in ipairs(graph.encounter) do
        if fresh and at >= bin.at_ms and at - bin.at_ms < 2000 and bin.samples > 0 then
            first_count = first_count or bin.nearby_count
            if at - bin.at_ms < width then last_count = bin.nearby_count end
            if bin.hp_observed_ms and bin.hp_observed_ms > 0 and bin.hp_down_observed and bin.hp_up_observed then
                hp_ms, last_hp = hp_ms + bin.hp_observed_ms, bin.at_ms
                down, up = down + bin.hp_down_observed, up + bin.hp_up_observed
                if bin.hp_down_observed > 0 then losses = losses + 1 end
            end
            if bin.exp_observed_ms and bin.exp_observed_ms > 0 and bin.exp_received then
                exp_ms, last_exp = exp_ms + bin.exp_observed_ms, bin.at_ms
                exp = exp + bin.exp_received
            end
        end
    end
    -- 下降代理达到生命上限一成，或反复损失、每秒消耗一成以上（即使同时回升），
    -- 才提高紧迫度。短时没有掉血不证明安全，至少两桶覆盖才描述为有限压力。
    if last_hp and at - last_hp < width and graph.max_hp and graph.max_hp > 0 then
        result.hp_down_observed, result.hp_up_observed, result.loss_bins = down, up, losses
        result.hp_observed_ms = hp_ms
        local tenth = graph.max_hp / 10
        if down - up >= tenth or (losses >= 2 and down * 1000 >= tenth * hp_ms) then
            result.pressure = "high"
        elseif hp_ms >= 2 * width then
            result.pressure = "limited"
        end
    end
    if last_exp and at - last_exp < width then
        result.exp_received, result.exp_observed_ms = exp, exp_ms
        if exp > 0 then result.yield = "observed"
        elseif exp_ms >= 2 * width then result.yield = "none_observed" end
    end
    local growing = first_count and last_count and last_count > first_count
    for _, track in ipairs(graph.targets) do
        local point = track.points[#track.points]
        local motion = "unknown"
        if fresh and point and point.samples > 0 and point.distance and at >= point.at_ms and at - point.at_ms < width then
            motion = track.direction
        end
        local tier, reason, basis = 0, motion, "live"
        local speed = track.closing_speed
        if motion == "approaching" and speed and speed > 0 then
            -- 一秒相对位移即可覆盖当前间距：用于比较迫近程度，不预测接触或命中。
            reason = "closing"
            if speed >= point.distance then
                if result.pressure == "high" then tier, reason = 3, "closing_under_pressure"
                elseif growing then tier, reason = 2, "closing_in_crowd"
                elseif recent and recent.pressure == "high" then
                    tier, reason, basis = 2, "closing_under_pressure", "recent"
                end
            end
        elseif motion == "receding" and speed and speed < 0 then
            reason = "opportunity"
            if result.yield == "observed" then tier, reason = 2, "opportunity_with_exp"
            elseif recent and recent.yield == "observed" then
                tier, reason, basis = 1, "opportunity_with_exp", "recent"
            elseif -speed * 2 >= point.distance then tier = 1 end
        elseif motion ~= "stationary" then
            motion, reason = "unknown", "unknown"
        end
        result.targets[#result.targets + 1] = {
            object_id = track.object_id, tier = tier, reason = reason, motion = motion, basis = basis,
        }
    end
    -- 同档只为复盘稳定展示；执行体仍保留原有选怪规则。
    table.sort(result.targets, function(a, b)
        if a.tier ~= b.tier then return a.tier > b.tier end
        return a.object_id < b.object_id
    end)
    return result
end

return M
