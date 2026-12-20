-- 一次调用只看同一拍。选择结果不是授权；不改调度器的槽、当前指令或原版输入。
local slots = require("lib.agent.slots")
local M = {}

-- frame 是本次本地观察的身份，不以同地图、上一次 Goal 或同名候选代替。
-- safe / feasible / permitted 来自各动作原有的现场、可行性和硬约束检查，缺一不放行。
local function reject(frame, action)
    if not frame.active then return "inactive" end
    if action.frame ~= frame then return "stale_frame" end
    if action.deadline and frame.now >= action.deadline then return "expired" end
    if action.safe ~= true then return "unsafe" end
    if action.prediction.reason then return action.prediction.reason end
    if action.feasible ~= true then return "infeasible" end
    if action.permitted ~= true then return "not_permitted" end
    if not action.slots[1] then return "no_slot" end
    for _, slot in ipairs(action.slots) do
        local held = frame.committed and frame.committed[slot]
        if held and held ~= action.id then return "committed:" .. slot end
    end
end

-- 只比较有现场依据的作用机会，不把损血上界当作恢复量，也不把 HP、经验、伤害相加。
-- 同一对象的同一效果只计一次；同一增益的多项属性不按属性条数放大受益人数。
local function opportunities(row, used, groups)
    local seen, counted, own, extra = {}, {}, 0, 0
    row.damage = nil
    local targets, limit = {}, 0
    for _, effect in ipairs(row.action.prediction.effects) do
        row.uncertain = row.uncertain or effect.uncertain
        -- A4 的伤害分支只给人数上限，不能按返回次序认定前几个对象已被命中。
        if effect.kind == "damage" then limit = math.max(limit, effect.max_targets or 0) end
        for _, target in ipairs(effect.targets) do
            if target.status == "inside" then
                if effect.kind == "damage" then
                    if effect.max_targets then targets[target.object_id] = true end
                elseif (target.improves or (target.max_gain or 0) > 0) and target.unknown ~= "coverage_at_arrival" then
                    local recipient = effect.kind .. ":" .. target.id
                    local key = effect.stat and recipient .. ":" .. effect.stat or recipient
                    if not used[key] then
                        seen[key] = true
                        if not counted[recipient] then
                            counted[recipient] = true
                            if target.kind == "party" then extra = extra + 1 else own = own + 1 end
                        end
                    end
                else
                    row.uncertain = row.uncertain or target.unknown
                end
            end
        end
    end
    -- 兼容动作可能打到同一批怪：按交集与各自上限扣除最多可能重复的部分。
    for _, group in ipairs(groups) do
        local overlap = 0
        for id in pairs(targets) do if group.targets[id] then overlap = overlap + 1 end end
        if overlap > 0 then row.overlap = true end
        limit = math.max(0, limit - math.min(overlap, group.limit))
    end
    if limit > 0 then row.damage = {targets = targets, limit = limit} end
    own = own + limit
    row.keys, row.own, row.extra, row.total = seen, own, extra, own + extra
    local frame = row.action.frame
    local recovery = "restore_hp:" .. frame.actor_id
    row.urgent = frame.emergency == true and seen[recovery] == true and not row.action.prediction.recheck
end

-- 同等覆盖下不为微小代价变化打断当前行为。未知耗时/资源不当作零消耗。
local function before(a, b)
    if a.urgent ~= b.urgent then return a.urgent, "self_preservation" end
    if a.urgent and a.delay ~= b.delay then return a.delay < b.delay, "sooner" end
    if (a.action.rescue == true) ~= (b.action.rescue == true) then return a.action.rescue == true, "health_floor" end
    if a.total ~= b.total then return a.total > b.total, "coverage" end
    if a.current ~= b.current then return a.current, "continuity" end
    if a.own ~= b.own then return a.own > b.own, "personal" end
    -- 纯自用属性候选等覆盖时沿用维护顺序。提升项数不计入受益人数。
    local x, y = a.action.upkeep, b.action.upkeep
    if x and y then
        if x.priority ~= y.priority then return x.priority < y.priority, "maintenance_priority" end
        if x.gain ~= y.gain then return x.gain > y.gain, "improved_stats" end
        return x.id < y.id, "stable_id"
    end
    if a.delay ~= b.delay then return a.delay < b.delay, "sooner" end
    local ac, bc = a.action.prediction.cost, b.action.prediction.cost
    for _, field in ipairs({"travel_ms", "interrupt_ms", "action_ms", "hp", "mp", "quantity", "ammo"}) do
        local left, right = ac[field], bc[field]
        if field == "quantity" then
            if not ac.item then left = 0 end
            if not bc.item then right = 0 end
        elseif field == "ammo" then left, right = left or 0, right or 0 end
        if left ~= right then return (left or math.huge) < (right or math.huge), field end
    end
    if a.preferred ~= b.preferred then return a.preferred, "preference" end
    return a.action.id < b.action.id, "stable_id"
end

-- 每次定下一个动作再算其余动作的边际覆盖。使用临时槽表；复合动作一次拿齐，
-- 关键移动只冻结已承诺的槽，兼容的自保等动作仍可参与。选择顺序不依赖候选遍历顺序。
function M.choose(frame, actions)
    local plan, claimed, used, groups = { selected = {}, rows = {} }, slots.new(), {}, {}
    local hint, moving = frame.preference, false
    for _, action in ipairs(actions) do
        local row = {action = action, reason = reject(frame, action)}
        assert(not plan.rows[action.id], "duplicate action")
        plan.rows[action.id] = row
        if not row.reason then
            local cost = action.prediction.cost
            row.current = frame.current ~= nil and frame.current[action.id] == true
            row.delay = cost.travel_ms and cost.interrupt_ms and cost.action_ms
                and cost.travel_ms + cost.interrupt_ms + cost.action_ms or math.huge
            row.preferred = hint ~= nil and hint.id == action.id and hint.observed <= frame.now and frame.now < hint.deadline
            opportunities(row, used, groups)
            if row.total == 0 then row.reason = row.uncertain or "no_effect"
            elseif frame.continuing and action.room and not row.urgent and not row.damage
                and (action.missing == 1 or frame.max_mp and frame.max_mp > 0 and cost.mp
                    and action.room <= cost.mp / frame.max_mp) then
                -- 免蓝仍要付出打断代价，不为总共一个最小生命单位停手。其余比较恢复空间与消耗比例。
                row.reason = "continue_hunt"
                plan.deferred = action
            elseif row.current then
                for _, slot in ipairs(action.slots) do if slot == "move" then moving = true end end
            end
        end
    end
    while true do
        local best
        for _, row in pairs(plan.rows) do
            if not row.reason then
                if #plan.selected > 0 then opportunities(row, used, groups) end
                -- 用药等动作可能已覆盖自救需要；再判断新路线能否越过普通改道冷却。
                if row.total == 0 then row.reason = row.overlap and "possible_overlap" or "already_covered"
                elseif moving and not row.current and row.action.prediction.recheck
                    and not row.action.redirect_ready and not row.urgent then row.reason = "redirect_pending"
                elseif not best or before(row, best) then best = row end
            end
        end
        if not best then return plan end
        local action = best.action
        assert(slots.try_acquire(claimed, action.id, action.slots))
        best.reason = best.urgent and "self_preservation" or best.current and "continue" or "selected"
        for _, row in pairs(plan.rows) do
            if not row.reason then
                for _, slot in ipairs(row.action.slots) do
                    if slots.owner(claimed, slot) then
                        row.reason, row.winner = "slot_busy:" .. slot, action.id
                        local _, basis = before(best, row)
                        row.basis = basis
                        break
                    end
                end
            end
        end
        for key in pairs(best.keys) do used[key] = true end
        if best.damage then groups[#groups + 1] = best.damage end
        plan.selected[#plan.selected + 1] = action
    end
end

return M
