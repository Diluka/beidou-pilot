-- 本人攻击环只在狩猎采样时读取。对象级结果留在本机；遥测只发送新出手的定长行。
local mailbox = require("lib.io")
local M = {}
local TOPIC, WINDOW, LIMIT = "agent.hunt.combat", 10000, 32

local function attack(event, aim_id)
    local targets = event.parsed and event.targets
    local record = {seq = event.seq, at_ms = event.at_ms, skill_id = event.skill_id or -1,
        x = event.x, y = event.y, aim_id = aim_id, by_target = {}}
    local damage, hits, misses, unknown = 0, 0, 0, 0
    if targets then
        for _, target in ipairs(targets) do
            local id, segments = target.object_id, target.hits
            if not id or not segments or #segments == 0 then
                targets, record.by_target, record.first_id = nil, {}, nil
                damage, hits, misses, unknown = 0, 0, 0, 0
                break
            end
            record.first_id = record.first_id or id
            local d, h, m, u = damage, hits, misses, unknown
            for _, n in ipairs(segments) do
                if n > 0 then damage, hits = damage + n, hits + 1
                elseif n == 0 then misses = misses + 1
                else unknown = unknown + 1 end
            end
            record.by_target[id] = {damage = damage - d, hits = hits - h, misses = misses - m, unknown = unknown - u}
        end
    end
    local count = targets and #targets or -1
    record.damage, record.hits, record.misses, record.unknown_segments = damage, hits, misses, unknown
    if hits > 0 then record.result = "effective"
    elseif count < 0 or unknown > 0 then record.result = "unknown"
    elseif count == 0 then record.result = "empty"
    else record.result = "all_miss" end
    return record, {event.seq, event.at_ms, record.skill_id, damage, hits, misses, count, unknown}
end

-- 公开全窗计数与最近一击附近（同技能、横纵各 32 像素）的单对象计数。
-- focus_empty 只表示连续瞄准该对象时打空；群攻命中旁人也不能算在这个对象上。
local function summary(run, w)
    local last = w.events[#w.events]
    local v = {run_id = run.id, request_id = run.request, character_id = run.actor, map_id = run.map,
        scene_generation = run.scene, observed_at = w.time, at_ms = w.at, from_ms = w.from,
        last_seq = w.seq, gap = w.gap, samples = #w.events, effective = 0, all_miss = 0, empty = 0,
        unknown = 0, damage = 0, hits = 0, misses = 0, unknown_segments = 0}
    if not last then return v end
    v.last_at_ms, v.skill_id, v.x, v.y = last.at_ms, last.skill_id, last.x, last.y
    v.aim_id, v.object_id = last.aim_id, last.aim_id or last.first_id
    if v.object_id and v.skill_id >= 0 and v.x and v.y then
        v.focus_samples, v.focus_empty, v.focus_all_miss, v.focus_hits, v.focus_misses = 0, 0, 0, 0, 0
    end
    for _, e in ipairs(w.events) do
        v[e.result] = v[e.result] + 1
        v.damage, v.hits = v.damage + e.damage, v.hits + e.hits
        v.misses, v.unknown_segments = v.misses + e.misses, v.unknown_segments + e.unknown_segments
        if v.focus_samples and e.skill_id == v.skill_id and e.x and e.y
            and math.abs(e.x - v.x) <= 32 and math.abs(e.y - v.y) <= 32 then
            local target = e.by_target[v.object_id]
            if target then
                v.focus_samples = v.focus_samples + 1
                v.focus_hits, v.focus_misses = v.focus_hits + target.hits, v.focus_misses + target.misses
                if target.hits == 0 and target.unknown == 0 then v.focus_all_miss = v.focus_all_miss + 1 end
            elseif e.result == "empty" and e.aim_id == v.object_id then
                v.focus_samples, v.focus_empty = v.focus_samples + 1, v.focus_empty + 1
            end
        end
    end
    return v
end

function M.clear(ctx, run)
    if run.combat then ctx.shared.publish(TOPIC, {inactive = true}, 1, "scene") end
    run.combat = nil
end

function M.capture(ctx, run, point, aim)
    if point.phase == "paused" then return M.clear(ctx, run) end
    local source = ctx.game.local_attacks
    if not source or source.status ~= "ok" or source.character_id ~= run.actor or source.map_id ~= run.map
        or source.scene_generation ~= run.scene or not source.observed_at_ms or not source.events
        or not source.first_seq or not source.last_seq or #source.events ~= source.last_seq - source.first_seq + 1 then
        return M.clear(ctx, run)
    end
    local w, at, now = run.combat, source.observed_at_ms, ctx.tick.time
    local rows, seq = {}, source.last_seq
    local contiguous = w and not run.gap and now > w.time and now - w.time <= 2.5 and at > w.at and at - w.at <= 2500
        and w.party_id == point.party_id and w.generation == point.party_generation and w.roster == point.roster
        and w.seq >= source.first_seq - 1 and w.seq <= seq
    local after = seq
    if contiguous then
        after = w.seq
        local stable = aim and aim.aim_since and aim.aim_since == w.aim_since and aim.target_id == w.aim_id
            and w.task == point.combat_task and aim.skill_id == w.skill_id
        local previous = w.at
        for i = after - source.first_seq + 2, #source.events do
            local event = source.events[i]
            if event.seq ~= after + #rows + 1 or not event.at_ms or event.at_ms < previous or event.at_ms > at then
                return M.clear(ctx, run)
            end
            previous = event.at_ms
            local aimed = stable and event.skill_id == aim.skill_id and aim.target_id or nil
            local record, row = attack(event, aimed)
            w.events[#w.events + 1], rows[#rows + 1] = record, row
        end
        w.from = math.max(w.from, at - WINDOW)
        while w.events[1] and (w.events[1].at_ms < w.from or #w.events > LIMIT) do
            local removed = table.remove(w.events, 1)
            if removed.at_ms >= w.from then w.from, w.gap = removed.at_ms, true end
        end
        if at - w.from >= WINDOW then w.gap = false end
    else
        w = {events = {}, from = at, gap = run.seq > 0, party_id = point.party_id,
            generation = point.party_generation, roster = point.roster}
        run.combat = w
    end
    w.at, w.time, w.seq, w.task = at, now, seq, point.combat_task
    w.aim_since, w.aim_id, w.skill_id = aim and aim.aim_since, aim and aim.target_id, aim and aim.skill_id
    point.combat = {at_ms = at, after_seq = after, last_seq = seq, events = mailbox.array(rows)}
    ctx.shared.publish(TOPIC, summary(run, w), 2500, "scene")
end

return M
