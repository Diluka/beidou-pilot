-- 只旁听主控已有的支援动作与队友回读；净变化不证明来源，资源成本也只是提交时的估计。
local mailbox = require("lib.io")
local M = {}

local function enqueue(run, action, before, after, status)
    local rows = run.assists or {}
    if #rows >= 16 then
        run.assist_dropped = (run.assist_dropped or 0) + 1
        return false
    end
    -- 支援投影允许的会话串可能长于样本协议；不能截成另一个有效身份。
    local session = before.session_id
    local rejected = action.assist_rejection
    rows[#rows + 1] = {
        cast = run.assist_cast, elapsed_ms = math.floor((action.sent - run.start) * 1000 + 0.5),
        skill = action.id, kind = action.assist_kind, target = before.id, status = status,
        dispatched = action.dispatched, mp_cost = action.mp_cost,
        rejected = type(rejected) == "string" and rejected:match("^[%w_:.%-]+$") and #rejected <= 96 and rejected or nil,
        hunting_before = before.activity == "hunt", hunting_after = after and after.activity == "hunt",
        hp_before = before.hp, missing_hp = before.missing_hp, hp_after = after and after.hp,
        before_seq = before.sequence, after_seq = after and after.sequence,
        before_ms = before.observed_ms, after_ms = after and after.observed_ms,
        target_scene = before.scene_generation, target_session = session and #session <= 96 and session or nil,
        target_party_generation = before.party_generation,
    }
    run.assists = rows
    return true
end

function M.result(run, action, before, after, status)
    if not run or run.assist_action ~= action or not run.assist_targets[before.id] then return end
    enqueue(run, action, before, after, status)
    run.assist_targets[before.id] = nil
end

-- 主控先行动后采样。只在提交当拍认领动作，不能从仍在等回读的动作重建丢失或跨轮的提交。
function M.track(run, condition, now)
    local action = condition and condition.receiving
    local previous = run.assist_action
    if previous == action then return end
    if previous then
        -- 原生拒绝时状态管理器直接撤下动作，没有队友回读。
        for _, before in pairs(run.assist_targets) do enqueue(run, previous, before, nil, "unknown") end
        run.assist_action, run.assist_targets = nil, nil
    end
    if not action or action.sent ~= now or action.request_id ~= run.request or action.scene_generation ~= run.scene then
        return
    end
    run.assist_cast = (run.assist_cast or 0) + 1
    run.assist_action, run.assist_targets = action, {}
    for id, before in pairs(action.receivers) do
        if enqueue(run, action, before, nil, "submitted") then run.assist_targets[id] = before end
    end
end

function M.drop(run)
    if run.assists then run.assist_dropped = (run.assist_dropped or 0) + #run.assists end
    run.assists, run.assist_action, run.assist_targets = nil, nil, nil
end

function M.capture(character, run, point)
    point.assists, point.assist_dropped = run.assists, run.assist_dropped
    point.max_hp, point.max_mp = character.max_hp, character.max_mp
    if character.buffs_status ~= "ok" or not character.buffs then return end
    local stats, seen = {}, {}
    for _, row in ipairs(character.buffs) do
        if not row.disease then
            local stat = row.stat
            if type(stat) ~= "string" or #stat > 48 or not stat:match("^[A-Za-z][A-Za-z0-9_]*$")
                or seen[stat] or #stats == 64 then return end
            seen[stat], stats[#stats + 1] = true, stat
        end
    end
    table.sort(stats)
    point.buff_stats = mailbox.array(stats)
end

return M
