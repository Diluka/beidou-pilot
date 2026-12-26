-- 只解释当前主控发布的站位证据。候选、路线和切换时机仍由本端 Hunt 决定。
local band = require("lib.hunt.band")
local cells = require("lib.hunt.cells")
local geometry = require("lib.hunt.geometry")
local heat = require("lib.hunt.heat")
local M = {}

-- 两个发布间隔才比较；离开两桶后不再拿旧站位当近期样本。
local PUBLISH_MS, MIN_MS, MAX_AGE_MS = 5000, heat.MIN_MS, heat.MAX_AGE_MS

function M.read(goal, env)
    if not env.controller then return end
    local s, spec, now = goal.runtime, goal.spec, env.real_now
    -- 同一次 Hunt 关闭再开启采样会换轮。每次使用缓存前都复核主控的短心跳，
    -- 新轮首张图发布前，旧轮仍在 TTL 内的共享值也不能参与选场。
    local fact = env.read("agent.hunt.scene")
    local scene = fact and fact.value
    if not scene or not scene.run_id or fact.session_id ~= env.controller or fact.scope ~= "scene"
        or scene.request_id ~= spec.request_id or scene.character_id ~= spec.character_id
        or scene.map_id ~= spec.map_id or scene.generation ~= spec.scene_generation
        or not scene.terrain_version or scene.terrain_version ~= geometry.version(s.graph.navigation)
        or not scene.start or not scene.observed_at or scene.start > scene.observed_at
        or scene.observed_at > now or now - scene.observed_at >= 2.5 then
        s.heat, s.next_heat = nil, nil
        return
    end
    -- 选场/途中复核共用一次读取；不读磁盘，也不把共享事实的 7 秒租期延长。
    if not s.next_heat or now >= s.next_heat then
        s.heat, s.next_heat = heat.read(env), now + 1
    end
    local snapshot = s.heat
    if not snapshot or snapshot.run_id ~= scene.run_id or snapshot.observed_at < scene.start
        or snapshot.request_id ~= spec.request_id or snapshot.character_id ~= spec.character_id
        or snapshot.map_id ~= spec.map_id or snapshot.generation ~= spec.scene_generation
        or snapshot.scope_seq ~= (s.lease and s.lease.scope_seq) or s.scope_at and snapshot.observed_at < s.scope_at
        or snapshot.terrain_version ~= scene.terrain_version
        or snapshot.observed_at > now or now - snapshot.observed_at >= 7 then return end

    local c, map = env.character, snapshot.heat
    local party = band.party(c)
    if snapshot.level ~= c.level or snapshot.party_id ~= party.party_id
        or snapshot.party_generation ~= party.party_generation then return end
    local current = cells.context(c, env.players())
    if current.other_players == "incomplete" or current.other_players ~= map.other_players
        or current.party_relation ~= map.party_relation or current.exp_sharing ~= map.exp_sharing then return end

    local elapsed = map.to_ms + (now - snapshot.observed_at) * 1000
    local margin = c.hp - spec.hp_floor * c.max_hp
    local view = {}
    for _, row in ipairs(map.cells) do
        -- HP 下降只是代理量。若按过去速率连一个发布间隔的余量都不够，不主动去那里。
        -- 未观测到 HP 不算安全，仍可走原有巡猎，但不因热力优先。
        if row.hp_ms >= MIN_MS and elapsed - row.last_hp_ms <= MAX_AGE_MS then
            local entry = {x_from = row.x_from, x_to = row.x_to,
                unsafe = row.hp_down / row.hp_ms * PUBLISH_MS >= margin}
            if row.exp_ms >= MIN_MS and elapsed - row.last_exp_ms <= MAX_AGE_MS then
                entry.rate = row.exp_received / row.exp_ms
            end
            if row.recent_mob_ms >= PUBLISH_MS and row.previous_mob_ms >= PUBLISH_MS
                and elapsed - row.last_mob_ms <= PUBLISH_MS then
                entry.rising = row.recent_mob_ms_count / row.recent_mob_ms
                    > row.previous_mob_ms_count / row.previous_mob_ms
            end
            local platform = view[row.platform] or {}
            platform[#platform + 1] = entry
            view[row.platform] = platform
        end
    end
    if next(view) then return view end
end

-- 怪物归属台与角色接战台可能不同；同高重叠且无法辨认的平台不借用任何一层的收益。
function M.at(view, graph, point)
    if not view then return end
    local index = cells.platform_at(graph, point.x, point.y, graph.model.stand_height)
    return cells.at(view, index, point.x)
end

-- 以原选场为比较基准。基准未知时不能按零收益淘汰它。仅探路点携带 rising，
-- 用相邻桶的变化打破平局，不凭密度把已知高收益点换成低收益或未知点。
function M.best(candidates)
    local best = candidates[1]
    if not best then return end
    local baseline = best.rate
    for _, other in ipairs(candidates) do
        if baseline and other.rate and other.rate > best.rate then
            best = other
        elseif other.rising and not best.rising and (not baseline or other.rate == best.rate) then
            best = other
        end
    end
    if best ~= candidates[1] then
        best.selection_basis = baseline and best.rate > baseline and "exp_yield" or "density_probe"
    end
    return best
end

return M
