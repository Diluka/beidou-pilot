-- 新主控的角色状态管理。只读当前拍的角色和背包，不用来源编号推断效果强度。
local catalog = require("lib.agent.condition_catalog")
local skills = require("lib.agent.condition_skills")
local items = require("lib.agent.condition_items")
local receiver = require("lib.agent.receiver")
local arbitration = require("lib.agent.arbitration")
local pool = require("lib.agent.goal_pool")
local hunt_order = require("lib.agent.hunt_order")
local supply_catalog = require("lib.agent.supply_catalog")
local supply = require("lib.supply.plan")
local config = require("lib.config")
local defaults = require("defaults")
local handoff = require("lib.agent.handoff")
local protocol = require("lib.agent.protocol")
local revive = require("lib.care.revive")
local maintenance = require("lib.agent.maintenance")
local io_module = require("lib.io")
local M = {}

function M.new(ctx, worker, character_id)
    local report = { status = "watching" }
    ctx.state.condition_report = report
    local self = { actor = character_id, report = report, cooldown = {}, unknown = {}, next_scan = 0 }
    self.item_pool = pool.new()
    self.catalog, report.catalog_error = catalog.read(ctx.condition_catalog)
    if worker then
        self.items = worker.catalog and worker.catalog.by_id
    elseif ctx.supply_catalog then
        local data = supply_catalog.read(ctx.supply_catalog)
        if data then self.items = supply.compile(data).by_id end
    end
    return self
end

local function record(self, ctx, action, status, reason)
    local actor = ctx.game.character
    local event = {
        kind = action.kind,
        id = action.id,
        priority = action.priority,
        status = status,
        reason = reason,
        hp = actor and actor.hp,
        mp = actor and actor.mp,
        character_id = self.actor,
        dispatched = action.dispatched,
        compared_id = action.compared_id,
        basis = action.basis,
        quantity_before = action.quantity,
        disease = action.cleanses and next(action.cleanses),
    }
    self.report.status, self.report.last = status, event
    io_module.event(ctx, "agent/condition", event)
end

-- 技能与攻击共用同一槽。先让调度和两个执行体暂停一拍，再核对原生放键。
local function exclusive(self, ctx, sessions)
    local ok = ctx.shared.publish(protocol.CONDITION_TOPIC, true, protocol.STATE_TTL_MS, "role")
    local started = self.exclusive
    if not ok then
        self.exclusive, self.interrupted = nil, nil
        return false
    end
    self.exclusive = started or ctx.tick.time
    return started and handoff.release(ctx, sessions)
end

local function release(self, ctx)
    self.interrupted = nil
    if self.exclusive then
        ctx.shared.publish(protocol.CONDITION_TOPIC, false, protocol.STATE_TTL_MS, "role")
        self.exclusive = nil
    end
end

-- 物品槽准入失败会清空意图，但回报为 unknown。只认原生入口明确拒绝的原因。
local item_denied = {
    transaction_input_busy = true,
    state_unavailable_or_dead = true,
    inventory_unavailable = true,
    item_not_in_inventory = true,
    native_context_unavailable = true,
}

function M.withdraw(self, ctx)
    local pending = self.pending
    if pending and pending.held then
        if pending.kind == "skill" then
            ctx.game.player.skill(nil)
        else
            -- 未认领对话也会提前撤槽；只在撤槽前读取本次反馈，不能用后来的回执解锁。
            local slot = ctx.game.player.status().slots.item
            if slot.feedback_session_id == ctx.tick.script_id and ctx.game.character
                and ctx.game.character.id == self.actor then
                pending.dispatched = slot.dispatched
                local denied = not slot.input_action and slot.effect == "unknown" and item_denied[slot.reason]
                if slot.dispatched == false and (slot.effect == "rejected" or denied) then
                    pending.rejected = slot.reason
                end
            end
            ctx.game.player.use_item(nil)
        end
        pending.held = nil
    end
    release(self, ctx)
end

function M.recover(self, ctx, sessions, world)
    local death = self.death
    if not death.started_at then
        M.withdraw(self, ctx)
        self.pending = nil
        -- 同图死亡不会清空旧加点槽。只撤本会话的输入，未决加点仍由成长模块核对。
        local slot = ctx.game.player.status().slots.transaction
        if slot.session_id == ctx.tick.script_id and (slot.input_action == "auto_ap" or slot.input_action == "skill_up") then
            ctx.game.player.stop("owned")
        end
        death.started_at = world.now
        record(self, ctx, death, "reviving")
    end
    local allowed = config.enabled(ctx.state.bot_root, "revive")
    local ready = allowed and exclusive(self, ctx, sessions)
    local ok, reason
    if not allowed and not death.submitted then
        ok, reason = false, "revive_disabled"
    elseif ready or death.submitted or (world.character and world.character.hp and world.character.hp > 0) then
        ok, reason = revive.step(ctx, world, death, allowed)
    elseif world.now - death.started_at >= 3 then
        death.retryable = true -- 仍在等待放键，尚未提交复活。
        ok, reason = false, "release_pending"
    end
    if ok ~= nil then
        release(self, ctx)
        self.death = nil
        self.failed = not ok and reason or nil
        self.revive_retryable = death.retryable
        record(self, ctx, death, ok and "revived" or "revive_failed", reason)
    end
    return ok, reason
end

-- 结果为负数表示任一分量下降，0 为等效。火眼晶晶两项不得相互抵消。
local function compare(stat, value, previous)
    if stat == "COMBO" then return 0 end
    if stat == "BOOSTER" then return previous - value end
    if stat == "SHARP_EYES" then
        if (value >> 8) < (previous >> 8) or (value & 255) < (previous & 255) then return -1 end
    end
    return value - previous
end

local function meets(active, effects)
    for stat, value in pairs(effects) do
        local entry = active[stat]
        if not entry or compare(stat, entry.value, value) < 0 then return false end
    end
    return true
end

-- 必须至少提升一项，且不降低任何已有属性。先排除已有更好效果的候选，
-- 再比较本轮可用来源，避免先用弱药再用强技能。相同效果优先技能。
function M.choose(candidates, active, allow_skill, frame, choices)
    frame = frame or {active = true, actor_id = "self"}
    choices = choices or {}
    -- 一次技能同时影响本人和队友，保留带接收者的完整预测，不能再加一个自用副本。
    local shared = {}
    for _, choice in ipairs(choices) do shared[choice.action.id] = true end
    local eligible = {}
    for _, action in ipairs(candidates) do
        local effects = {}
        for stat, value in pairs(action.effects) do
            local old = active[stat]
            local delta = old and compare(stat, value, old.value) or 1
            if delta < 0 then
                effects = nil
                break
            end
            if delta > 0 then
                effects[#effects + 1] = {kind = "attribute", stat = stat, targets = {
                    {id = frame.actor_id, kind = "self", status = "inside", improves = true},
                }}
            end
        end
        if effects and #effects > 0 then
            action.gain = #effects
            eligible[action] = effects
        end
    end
    for action, effects in pairs(eligible) do
        local weaker = false
        for other in pairs(eligible) do
            if action ~= other then
                local covers, stronger = true, false
                for stat, value in pairs(action.effects) do
                    local alternative = other.effects[stat]
                    if not alternative or compare(stat, alternative, value) < 0 then
                        covers = false
                        break
                    end
                    if compare(stat, alternative, value) > 0 then stronger = true end
                end
                if
                    covers
                    and (
                        stronger
                        or other.gain > action.gain
                        or (other.gain == action.gain and action.kind == "item" and other.kind == "skill")
                    )
                then
                    weaker = true
                    break
                end
            end
        end
        -- 已承诺的移动只挡技能出手。技能仍参与同属性择强，避免为了短暂冲突先吃弱药。
        if not weaker and not shared[action.id] and not (allow_skill == false and action.kind == "skill") then
            local cost = {travel_ms = 0, mp = action.mp_cost, hp = action.hp_cost}
            if action.kind == "item" then cost.item, cost.quantity = action.id, 1 end
            -- 现有 pending 一次只核对一笔。临时比较槽不占执行器的移动或攻击输入。
            choices[#choices + 1] = {id = tostring(action.id), frame = frame, slots = {"condition", action.kind},
                safe = true, feasible = true, permitted = true, prediction = {effects = effects, cost = cost},
                upkeep = action, action = action}
        end
    end
    local plan = arbitration.choose(frame, choices)
    local winner = plan.selected[1]
    if not winner then return nil, plan.deferred and plan.deferred.action end
    -- 日志只列一名不同来源的落选者（按编号稳定取样），不把未提交的候选写成实收。
    local selected = winner.action
    selected.compared_id, selected.basis = nil, nil
    for _, row in pairs(plan.rows) do
        local other = row.action
        if (other.upkeep == nil) ~= (winner.upkeep == nil) and row.winner == winner.id
            and (not selected.compared_id or other.action.id < selected.compared_id) then
            selected.compared_id, selected.basis = other.action.id, row.basis
        end
    end
    return selected
end

local function counts(inv)
    if not inv or inv.status ~= "ok" or not inv.checksums_valid or (inv.unavailable and #inv.unavailable > 0) then
        return
    end
    local result = {}
    for _, row in ipairs(inv.items) do
        if row.inventory_type == 2 then
            if not row.quantity or row.quantity < 0 or not row.slot or row.slot <= 0 then return end
            result[row.item_id] = (result[row.item_id] or 0) + row.quantity
        end
    end
    return result
end

-- 原生技能和物品 ID 都是正数，且可能同号。技能保留支援和狩猎共用的正键，物品用负键。
local function cooldown_key(kind, id)
    return kind == "item" and -id or id
end

local function potion(self, actor, stock, name, priority)
    local maximum, current = actor["max_" .. name], actor[name]
    if not maximum or maximum <= 0 or not current or current >= maximum then return end
    local best, amount
    local reward = supply.reward_potions[name]
    local other = self.unknown[name == "hp" and "mp" or "hp"]
    for id, n in pairs(stock) do
        local item = self.items[id]
        local r = item and item.recovery
        if r and not item.mixed and n > 0 and item.req_level <= actor.level and not (other and other.id == id) then
            local value = r[name] + maximum * r[name .. "R"] // 100
            local missing = maximum - current
            if
                value > 0
                and (self.cooldown[cooldown_key("item", id)] or 0) <= self.now
                and (
                    not amount
                    or (amount < missing and value > amount)
                    or (value >= missing and value < amount)
                    or (value == amount and (id == reward or (best.id ~= reward and id < best.id)))
                )
            then
                best = { kind = "item", id = id, priority = priority, resource = name, before = current, quantity = n }
                amount = value
            end
        end
    end
    return best
end

local function observe_buffs(actor)
    if not actor or actor.buffs_status ~= "ok" or not actor.buffs then return end
    local active, disease = {}, false
    for _, entry in ipairs(actor.buffs) do
        if entry.disease or not active[entry.stat] then active[entry.stat] = entry end
        if entry.disease and items.curable[entry.stat] then disease = true end
    end
    return active, disease
end

local function cleared(active, action)
    if not active then return false end
    for stat in pairs(action.cleanses) do
        if active[stat] and active[stat].disease then return false end
    end
    return true
end

-- 用药后先保留核销窗口。即便数值已经恢复，也要等消耗量和实际效果都确认。
local function offer(queue, id, needed, priority, blocked, running)
    local goal = pool.update(queue, id, needed or running == id, priority, blocked)
    if goal then goal.running = running == id end
end

-- 只排恢复需求。轮到时再按当拍缺口选药，缺药或冷却中的目标让位，不占用物品槽。
local function recovery(self, actor, active, stock)
    local queue = self.item_pool
    local goal = pool.first(queue)
    while goal do
        local action
        if goal.id == "cleanse" then
            action = items.cleanse(stock, active)
        else
            action = potion(self, actor, stock, goal.id, goal.id == "hp" and 1 or 2)
        end
        if action then return action, goal end
        goal.blocked = "no_usable_item"
        goal = pool.first(queue)
    end
end

local function confirm(self, ctx, actor, pending, active, stock, urgent)
    local now = ctx.tick.time
    local confirmed, rejected
    local consumed = pending.quantity and stock and (stock[pending.id] or 0) == pending.quantity - 1
    if pending.receivers then
        -- 下一拍撤回技能输入；另行跟踪接收者，不占用原自救和解药确认窗口。
        local slot = ctx.game.player.status().slots.attack
        if slot.feedback_session_id == ctx.tick.script_id and slot.input_skill_id == pending.id then
            pending.dispatched = slot.dispatched
            rejected = slot.effect == "rejected" and slot.reason
        end
        M.withdraw(self, ctx)
        self.pending = nil
        if rejected then
            pending.assist_rejection = rejected
            self.receiving = nil
            self.cooldown[pending.id] = now + 3
            record(self, ctx, pending, "rejected", rejected)
            return false
        end
        if pending.effects and (not active or not meets(active, pending.effects)) then
            self.unknown[pending.id] = pending
        end
        -- 长帧后接收端回读可能已在本拍结算，撤输入不能缩短它设下的保护期。
        self.cooldown[pending.id] = math.max(self.cooldown[pending.id] or 0, now + (pending.cooltime or 0))
        self.report.status = "watching"
        return false
    elseif pending.resource then
        confirmed = consumed and actor[pending.resource] and actor[pending.resource] > pending.before
    elseif pending.cleanses then
        confirmed = consumed and cleared(active, pending)
    elseif active and meets(active, pending.effects) then
        -- 初始值之后可能还有同属性的有效值重发，不能按第一拍的临时峰值结算。
        confirmed = pending.observed and (pending.kind == "skill" or consumed)
        pending.observed = true
    else
        pending.observed = nil
    end
    if pending.held then
        if pending.kind == "skill" then
            local slot = ctx.game.player.status().slots.attack
            if slot.feedback_session_id == ctx.tick.script_id then
                pending.dispatched = slot.dispatched
                rejected = slot.effect == "rejected" and slot.reason
            end
        end
        M.withdraw(self, ctx)
    end
    rejected = rejected or pending.rejected
    if not confirmed and not rejected and not urgent and now - pending.sent < 2 then return true end
    self.pending = nil
    local key = cooldown_key(pending.kind, pending.id)
    if confirmed then
        self.cooldown[key] = pending.sent + (pending.cooltime or 0)
        record(self, ctx, pending, "confirmed", pending.resource)
    elseif rejected then
        self.cooldown[key] = now + 3
        record(self, ctx, pending, "rejected", rejected)
    else
        self.unknown[pending.resource or pending.id] = pending
        record(self, ctx, pending, "unknown", urgent and "hp_preempted" or "effect_unconfirmed")
    end
    return false
end

-- 返回 true 时只推迟其它主控事务。物品槽不暂停移动和攻击；技能只在放键和提交窗口独占。
function M.step(self, ctx, state, world)
    local c, now, game = world.character, ctx.tick.time, ctx.game
    if not world.ready or not c or c.id ~= self.actor or not c.hp or c.hp <= 0 then
        M.withdraw(self, ctx)
        return false
    end
    local potions = config.enabled(ctx.state.bot_root, "potions")
    local buffs = config.enabled(ctx.state.bot_root, "buffs")
    local buff_items = config.enabled(ctx.state.bot_root, "buff_items")
    if not potions and not self.pending and #self.item_pool.goal_order > 0 then self.item_pool = pool.new() end
    receiver.check(self, ctx, state, world)
    if not potions and not buffs and not buff_items and not self.pending then
        release(self, ctx)
        self.report.status = "disabled"
        return false
    end
    if self.report.status == "disabled" then self.report.status = "watching" end
    self.now = now
    local hp_low = c.max_hp and c.hp < c.max_hp * defaults.pot_hp / 100
    local mp_low = c.mp and c.max_mp and c.mp < c.max_mp * defaults.pot_mp / 100
    if c.max_hp and c.max_hp > 0 and not hp_low then self.unknown.hp = nil end
    if c.mp and c.max_mp and c.max_mp > 0 and not mp_low then self.unknown.mp = nil end
    if not self.pending and not self.exclusive and not hp_low and not mp_low and now < self.next_scan then
        return false
    end
    local active, disease = observe_buffs(game.character)
    local stock = counts(game.inventory)
    local cure = self.unknown[2050004]
    if cure and stock and (stock[cure.id] or 0) == cure.quantity - 1 and cleared(active, cure) then
        self.unknown[cure.id] = nil
        record(self, ctx, cure, "confirmed", "late_observation")
    end
    local worker = state.maintenance
    local pending = self.pending
    local feeding = worker and worker.feeding
    local urgent = (pending or feeding)
        and potions
        and hp_low
        and stock
        and self.items
        and not self.unknown.hp
        and (not pending or pending.resource ~= "hp")
        and potion(self, c, stock, "hp", 1)
    -- 已提交的操作先核销；急救打断可能新增未确认药品，分配物品槽时必须重选。
    local waiting = not feeding and pending and confirm(self, ctx, c, pending, active, stock, urgent)
    local settling = pending and not hp_low
    local window = (game.dialog and game.dialog.dialog_open) or (game.shop and game.shop.open)
    local interval = now < (self.next_item or 0)
    local blocked = feeding and "feeding"
        or waiting and "awaiting_effect"
        or settling and "settling"
        or window and "window_open"
        or not stock and "inventory_unavailable"
        or interval and "item_interval"
        or worker and worker.scroll and "scroll_in_use"
    if (potions or buff_items) and not blocked then
        local slot = game.player.status().slots.item
        if slot.input_action or slot.protected or slot.protection_releasing then blocked = "item_busy" end
    end
    if potions or pending then
        local queue = self.item_pool
        local running = self.pending and (self.pending.resource or self.pending.cleanses and "cleanse")
        local unavailable = blocked or not self.items and "catalog_unavailable"
        offer(queue, "hp", potions and hp_low, pool.URGENT, unavailable or self.unknown.hp and "unconfirmed", running)
        offer(queue, "cleanse", potions and disease, 20, blocked or self.unknown[2050004] and "unconfirmed"
            or now < (self.cooldown[cooldown_key("item", 2050004)] or 0) and "cooldown", running)
        offer(queue, "mp", potions and mp_low, pool.NORMAL, unavailable or self.unknown.mp and "unconfirmed", running)
    end
    if feeding then
        if not urgent then return false end
        -- 先撤下食品；可能已经派发时沿用宠物模块的未确认保护与原生物品间隔。
        maintenance.cancel_feed(worker, ctx)
        self.next_item = now + 0.1
        return true
    end
    if waiting then return true end
    if settling then return false end
    if window then
        release(self, ctx)
        return false
    end
    if potions and hp_low and stock and self.items and interval then return true end
    local action, item_goal
    local usable = not blocked
    if usable and potions then action, item_goal = recovery(self, c, active, stock) end
    -- 机关等待时要持续看队长检查结果；窗口与交证也不能被非必要的施法打断。
    local pq = state.kpq and ctx.state.kpq
    local fighting = state.lpq and ctx.state.lpq and ctx.state.lpq.fighting or not state.lpq
        and (not state.kpq or pq and (pq.phase == "collect" or pq.phase == "assist" or pq.phase == "final_sweep"))
    if fighting and (buffs or buff_items) and not action and (self.exclusive or now >= self.next_scan) then
        self.next_scan = now + 0.5
        if
            active
            and c.on_ground
            and not c.on_rope
            and not state.profession.refuge
            and not state.profession.allocating
            and not (worker and worker.job)
            and not state.suspended
            and c.action_idle
        then
            local continuing, order, target = hunt_order.continuation(ctx, state, world)
            -- 地面空闲不代表执行体已交还起跳。移速药会改变助跑条件，不能只看输入槽。
            local skill_ready = buffs and c.skills_complete and self.catalog
            local allow_skill = skill_ready and continuing ~= "committed"
            local candidates = skill_ready and skills.candidates(c, self.catalog, active, game.inventory) or {}
            local ready, blocked = {}, {}
            if usable and buff_items then
                items.add_buffs(candidates, stock)
                -- 技能资料缺读时只为已学的同属性技能留药，不阻塞其它增益。
                if buffs and not skill_ready then
                    for id, learned in pairs(c.skills or {}) do
                        local rule = skills.rule(tonumber(id))
                        if rule and learned.level > 0 then
                            for stat in pairs(rule.effects) do blocked[stat] = true end
                        end
                    end
                end
            end
            if self.receiving and self.receiving.effects then
                -- 一次施放同时影响本人和队友。对端报告尚在路上时，自用候选也不能重放。
                for stat in pairs(self.receiving.effects) do blocked[stat] = true end
            end
            -- 上一笔可能已生效但尚未观测到，不能换一个来源覆盖同一属性。
            for id, unknown in pairs(self.unknown) do
                if unknown.effects then
                    -- 重启主控不会清除游戏冷却。跨过整个技能周期后按新需求选取，不永久锁死该属性。
                    local cycle_ended = unknown.kind == "skill"
                        and now - unknown.sent >= math.max(unknown.duration, unknown.cooltime)
                    if
                        cycle_ended
                        or (
                            meets(active, unknown.effects)
                            and (unknown.kind == "skill" or stock and (stock[id] or 0) == unknown.quantity - 1)
                        )
                    then
                        self.unknown[id] = nil
                        self.cooldown[cooldown_key(unknown.kind, id)] = unknown.sent + (unknown.cooltime or 0)
                    else
                        for stat in pairs(unknown.effects) do
                            blocked[stat] = true
                        end
                    end
                end
            end
            for _, option in ipairs(candidates) do
                local conflict = continuing == "committed" and option.kind == "item" and option.effects.SPEED ~= nil
                for stat in pairs(option.effects) do
                    if blocked[stat] then
                        conflict = true
                        break
                    end
                end
                if not conflict and now >= (self.cooldown[cooldown_key(option.kind, option.id)] or 0) then
                    ready[#ready + 1] = option
                end
            end
            -- 等待由本轮指令确认。没读到反馈时，只认完整空场，不把临时停顿当成空档。
            local live = state.coord and state.coord.live
            local spare = world.monsters_complete and not (live and live.phase == "hold")
                and (order and order.phase == "wait" and order.scope_seq == (live and state.coord.scope_seq)
                    or not order and not live and #world.mobs == 0)
            local frame = {now = now, active = true, actor_id = self.actor, spare = spare}
            local choices, deferred = {}
            if allow_skill then receiver.collect(self, ctx, state, world, ready, defaults.pot_hp / 100, frame, choices) end
            action, deferred = M.choose(ready, active, allow_skill, frame, choices)
            if deferred and not action and order then
                io_module.event(ctx, "agent/hunt/continue", {phase = continuing or order.phase, request_id = order.request_id,
                    version = order.version, target_id = target, skill_id = deferred.id,
                    reason = continuing and "no_pressure" or "no_spare_window", missing_hp = deferred.missing,
                    mp_cost = deferred.mp_cost, max_mp = c.max_mp})
            end
            -- 交接时执行体会暂停。不能把这次暂停当成新的空档，沿用已撤销的求助。
            if action and action.kind == "skill" and (continuing or action.protection) then self.interrupted = true end
        end
    end
    if not action then
        release(self, ctx)
        return false
    end
    local ok, reason
    if action.kind == "skill" then
        if not exclusive(self, ctx, state.sessions) then
            if self.exclusive and now - self.exclusive >= 1 then
                release(self, ctx)
                return false
            end
            return self.exclusive ~= nil
        end
        ok, reason = game.player.skill(action.id)
    else
        release(self, ctx)
        ok, reason = game.player.use_item(action.id)
        self.next_item = now + 0.2
    end
    if not ok then
        release(self, ctx)
        if item_goal then item_goal.blocked = "rejected" end
        self.cooldown[cooldown_key(action.kind, action.id)] = now + 3
        record(self, ctx, action, "rejected", reason)
        return false
    end
    action.sent, action.held, self.pending = now, true, action
    if item_goal then item_goal.running = true end
    if action.receivers then receiver.sent(self, ctx, action) end
    record(self, ctx, action, "submitted", action.resource)
    return true
end

return M
