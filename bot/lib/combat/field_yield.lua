-- 本角色、本次任务的接战记录。调用者区分战场和打法，所有时间均为秒。
-- 一趟从选场到离场；意外掉层只计到重新可以选场为止，下一次赶路另算。
local M = {}

-- 与普通狩猎热力的近期窗口一致。频繁重试也不能让一场旧战斗长期左右选场。
local WINDOW = 60

local function weight(row, now)
    if not row or now < row.at then return 0 end
    return math.max(0, 1 - (now - row.at) / WINDOW)
end

function M.record(book, key, now, sample)
    local row = book[key]
    local w = weight(row, now)
    if w == 0 then
        row = { visits = 0, travel = 0, fight = 0, progress = 0, observed = 0, recovery = 0, missed = 0, loss = 0 }
        book[key] = row
    end
    local fight, travel, recovery = sample.fight, sample.travel, sample.recovery
    local progress = sample.progress
    -- 目标进展只在有证据的区间内估计。掉台时即使血条缺样，时间和中断仍是事实。
    local interrupted = sample.lost or sample.failed or progress == 0
    local miss = interrupted and math.max(0, 1 - (progress or 0)) or 0
    row.at = now
    row.visits = row.visits * w + 1
    row.travel = row.travel * w + travel
    row.fight = row.fight * w + fight
    row.observed = row.observed * w + (progress and fight or 0)
    row.progress = row.progress * w + (progress or 0)
    row.recovery = row.recovery * w + recovery
    row.missed = row.missed * w + miss
    row.loss = row.loss * w + (sample.loss or 0)
    -- 先让出相当于重试同一趟的时间。重复低产会延长，能在失台前打完一只则不强制让位。
    row.retry = now + math.min(WINDOW, (travel + fight + recovery) * miss * row.missed)
end

-- 未知下一次会暴露多久时，按近期整趟平均损血，不能用别处的快打记录缩短风险窗口。
function M.safety(book, key, now, reserve, horizon)
    local row = book[key]
    local w = weight(row, now)
    if w == 0 then return false, 0 end
    local unsafe = false
    if reserve and row.loss > 0 then
        local exposure = row.travel + row.fight + row.recovery
        local duration = math.min(exposure / row.visits, horizon or math.huge)
        unsafe = exposure > 0 and row.loss * w / exposure * duration >= reserve
    end
    return unsafe, math.max(0, row.retry - now)
end

function M.estimate(book, key, now, options)
    local travel, work, seconds = options.travel, options.work, options.seconds
    local row = book[key]
    local w = weight(row, now)
    local rate = work > 0 and work / (travel + seconds * work) or 0
    local result = { rate = rate, factor = 1, visits = 0, unsafe = false, delay = 0 }
    if w == 0 then return result end

    -- 带一趟冷启动估计，样本少时不过度外推。用每趟平均恢复耗时，已包含掉台概率。
    local visits = 1 + row.visits * w
    local out = (travel + row.travel * w) / visits
    local recovery = row.recovery * w / visits
    local per_target = (seconds + row.observed * w) / (1 + row.progress * w)
    local expected = work * (1 - row.missed * w / visits)
    if expected > 0 then
        result.rate = expected / (out + per_target * expected + recovery)
        result.factor = result.rate / rate
    end
    -- 至少要有打一次和脱身的余量。不用整场累计损血冒充一次伤害，也不预支未来的治疗。
    result.unsafe, result.delay = M.safety(book, key, now, options.reserve, out + per_target + recovery)
    result.visits = row.visits
    return result
end

return M
