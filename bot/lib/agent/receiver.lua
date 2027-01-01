-- 支援借用原状态管理器的独占窗口。每次重选都读现场；不写请求，不持有移动或攻击输入。
local support = require("lib.agent.support")
local band = require("lib.hunt.band")
local capabilities = require("lib.combat.capabilities")
local prediction = require("lib.combat.prediction")
local effects = require("lib.observation.effects")
local outcome = require("lib.hunt.outcome")
local config = require("lib.config")
local io_module = require("lib.io")
local M = {}

function M.observe(ctx, world, request)
    local game, state, now = ctx.game, ctx.state, ctx.tick.time
    local c, scene = game.character, game.scene
    if not request or request.kind ~= "hunt" or request.character_id ~= c.id or request.map_id ~= world.map_id
        or request.scene_generation ~= world.scene_generation or not state.coordination
        or not config.enabled(state.bot_root, "coordination") or not scene or not scene.players then return end
    local sample = band.party(c)
    if sample.party_status ~= "joined" then return end
    sample.policy, sample.sample_seq = "auto", state.coordination.sample_seq + 1
    sample.visible_ids, sample.players_complete = {}, scene.players_complete
    local visible = {}
    for _, p in ipairs(scene.players) do
        if not p.character_id then return end
        sample.visible_ids[#sample.visible_ids + 1] = p.character_id
        visible[p.character_id] = p
    end
    local wall = support.wall(state, now, os.time())
    local report = support.receive(ctx, world, sample, state.bot_root, now, wall, true)
    if not report.peers then return end
    local party, by_id = {}, {}
    for _, p in pairs(report.peers) do
        local player = visible[p.character_id]
        if player and player.x and player.y and p.states then
            p.id, p.kind, p.present = p.character_id, "party", true
            p.report_x, p.report_y, p.x, p.y = p.x, p.y, player.x, player.y
            party[#party + 1], by_id[p.id] = p, p
        end
    end
    if #party == 0 then return end
    local actor = {kind = "self", id = c.id, x = c.x, y = c.y, hp = c.hp, max_hp = c.max_hp, states = effects.states(c)}
    if not actor.states then return end
    by_id[c.id] = actor
    return {actor = actor, party = party, by_id = by_id, wall = wall, party_generation = sample.party_generation,
        party_id = sample.party_id, scene_generation = world.scene_generation, request_id = request.request_id}
end

local function result(self, ctx, action, before, after, status)
    local event = {id = action.id, level = action.level, status = status, target_id = before.id,
        session_id = before.session_id, sequence = before.sequence, hp_before = before.hp, missing_hp = before.missing_hp,
        hp_after = after and after.hp, after_sequence = after and after.sequence, chance = action.chance,
        dispatched = action.dispatched, pressure = before.pressure, protection = action.protection,
        disease = before.cleanses and next(before.cleanses), attribution = "unknown"}
    if before.changed_max_hp then
        event.reason, event.max_hp_before, event.changed_max_hp = "max_hp_changed", before.max_hp, before.changed_max_hp
    end
    self.report.support = event
    io_module.event(ctx, "agent/support", event)
end

-- 后续同一接收者的读数不阻塞自救、解药、战斗或继续移动。扣蓝和动作反馈都不能证明对方受益。
function M.check(self, ctx, state, world)
    local action = self.receiving
    if not action or ctx.tick.time < action.check_at then return end
    action.check_at = ctx.tick.time + 0.2
    local scene = M.observe(ctx, world, state.active_request)
    local same = scene and scene.request_id == action.request_id and scene.scene_generation == action.scene_generation
        and scene.party_generation == action.party_generation and scene.party_id == action.party_id
    for id, before in pairs(action.receivers) do
        local p = same and scene.by_id[id]
        local status
        if p and p.hp and p.session_id == before.session_id and p.scene_generation == before.scene_generation
            and p.party_generation == before.party_generation and p.sequence > before.sequence and p.observed_ms > action.sent_ms then
            local improved
            if action.chance then
                improved = true
                for stat in pairs(before.cleanses) do
                    if p.states["disease:" .. stat] then improved = false end
                end
            elseif action.effects then
                improved = true
                for stat, value in pairs(action.effects) do
                    local row = p.states["buff:" .. stat]
                    if not row or not row.value or row.value < value then improved = false end
                end
            else
                -- 同一笔恢复期间见过上限变化，即使随后回落也不能拿旧缺口计算净恢复。
                if p.max_hp ~= before.max_hp then before.changed_max_hp = before.changed_max_hp or p.max_hp end
                improved = not before.changed_max_hp and p.hp > before.hp
            end
            if improved then status = "observed"
            elseif ctx.tick.time - action.sent >= 1 then status = before.changed_max_hp and "unknown" or "unchanged" end
        else
            p = nil
        end
        if not status and (ctx.tick.time - action.sent >= 4 or not state.active_request) then status = "unknown" end
        if status then
            result(self, ctx, action, before, p, status)
            outcome.result(state.sampling, action, before, p, status)
            -- 同一笔未证实的需求不能立刻再提交。随机失败可依据后续新样本重新评估。
            if status == "unchanged" and action.assist_kind == "restore_hp" and p.hp == before.hp then
                -- 没有可见净变化，不推断技能失败。只记本轮该人的同一个缺口，不给别的对象降权。
                self.flat_recovery = self.flat_recovery or {}
                self.flat_recovery[id] = p
            end
            if status ~= "observed" then
                self.cooldown[action.id] = math.max(self.cooldown[action.id] or 0, ctx.tick.time + 2.5)
            end
            action.receivers[id] = nil
        end
    end
    if not next(action.receivers) then self.receiving = nil end
end

local function offer(scene, cap, option, flat)
    local predicted = prediction.predict(scene, {kind = "cast", capability = cap})
    local recipients = {}
    for i, branch in ipairs(predicted.effects) do
        local effect = cap.action.effects[i]
        if branch.kind ~= "damage" then
            for _, row in ipairs(branch.targets) do
                local p = scene.by_id[row.id]
                if branch.kind == "attribute" then
                    local old = p.states["buff:" .. branch.stat]
                    local box = effect.geometry
                    local x, y = (p.report_x or p.x) - scene.actor.x, (p.report_y or p.y) - scene.actor.y
                    local possible = row.status ~= "outside" or x >= box.min_x and x <= box.max_x
                        and y >= box.min_y and y <= box.max_y
                    if possible and old and (not old.value or old.value > effect.strength.value) then return nil, "conflict" end
                end
                if row.status == "inside" then
                    if row.kind == "party" and (row.max_gain or 0) > 0 then
                        -- 本端当前点和队友自报点都须在已核验的原框内。不能把在途坐标当作已到位。
                        local box = effect.geometry
                        local dx, dy = p.report_x - scene.actor.x, p.report_y - scene.actor.y
                        if dx <= box.min_x or dx >= box.max_x or dy <= box.min_y or dy >= box.max_y then
                            row.status = "unknown"
                        else
                            -- 仍列入同次施法的回读名单，但不拿未变的普通缺口抬高本次收益。
                            if branch.kind == "restore_hp" and flat and flat[p.id] and not p.pressure then
                                row.unchanged = true
                            end
                            recipients[p.id] = {id = p.id, session_id = p.session_id, scene_generation = p.scene_generation,
                                party_generation = p.party_generation, sequence = p.sequence, observed_ms = p.observed_ms,
                                hp = p.hp, max_hp = p.max_hp, missing_hp = p.missing_hp, activity = p.activity,
                                pressure = p.pressure, cleanses = row.cleanses}
                        end
                    end
                end
            end
        end
    end
    if not next(recipients) then return end
    local first = cap.action.effects[1]
    local action = {kind = "skill", id = cap.id, priority = 2}
    action.assist_kind, action.mp_cost = first.kind, cap.mp
    if option then action.effects, action.cooltime, action.duration = option.effects, option.cooltime, option.duration end
    action.receivers, action.level, action.sent_ms = recipients, cap.level, scene.wall
    action.request_id, action.scene_generation = scene.request_id, scene.scene_generation
    action.party_id, action.party_generation = scene.party_id, scene.party_generation
    action.chance = first.kind == "cleanse" and first.strength.value or nil
    return action, predicted
end

-- 只产生候选，不在这里决定是否抢占本人的维护窗口。属性冲突对自用路径同样有效。
function M.collect(self, ctx, state, world, ready, potion_ratio, frame, choices)
    local scene = M.observe(ctx, world, state.active_request)
    -- 冷却期间也用新报告核对，遇间断、换人、换轮或生命变化就丢弃，不能靠本机重读续期。
    for id, last in pairs(self.flat_recovery or {}) do
        local p = scene and scene.by_id[id]
        if p and p.session_id == last.session_id and p.party_generation == last.party_generation
            and p.scene_generation == last.scene_generation and p.hp == last.hp and p.max_hp == last.max_hp
            and p.sequence >= last.sequence and p.observed_ms >= last.observed_ms and p.observed_ms < last.expires_ms
            and self.recovery_request == scene.request_id and self.recovery_party == scene.party_generation then
            self.flat_recovery[id] = p
        else
            self.flat_recovery[id] = nil
        end
    end
    if not scene then return end
    self.recovery_request, self.recovery_party = scene.request_id, scene.party_generation
    local options = {}
    for i, option in ipairs(ready) do if option.kind == "skill" then options[option.id] = i end end
    for key, entry in pairs(ctx.game.character.skills) do
        local id = tonumber(key)
        if id and entry.level > 0 and not self.unknown[id] and frame.now >= (self.cooldown[id] or 0) then
            local cap = capabilities.inspect(ctx.game, id, self.catalog)
            local first = cap.dispatchable and cap.action.effects[1]
            local at = options[id]
            if first and first.target == "self_and_party" and first.geometry and (first.kind ~= "attribute" or at) then
                local action, projection = offer(scene, cap, ready[at], self.flat_recovery)
                if projection == "conflict" then
                    ready[at] = false
                elseif action and not self.receiving then
                    local recovery = action.assist_kind == "restore_hp"
                    if recovery then
                        -- 只在双方位置都入框之后判断。不能把施法者的用药线套给队友。
                        local actor = scene.actor
                        local own = actor.max_hp and actor.hp <= potion_ratio * actor.max_hp
                        local fresh, missing, pressure = false, 0
                        for target, p in pairs(action.receivers) do
                            pressure = pressure or p.pressure
                            fresh = fresh or not (self.flat_recovery and self.flat_recovery[target])
                            missing = missing + p.missing_hp
                        end
                        action.protection = own and "health_floor" or pressure and "recovery_pressure" or nil
                        action.missing = missing
                        if not action.protection and (not fresh or self.interrupted) then goto next_skill end
                    end
                    choices[#choices + 1] = {frame = frame, id = tostring(id), slots = {"condition", "skill"}, safe = true,
                        permitted = true, feasible = true, prediction = projection, action = action,
                        protection = action.protection, recovery = recovery}
                end
            end
        end
        ::next_skill::
    end
    for i = #ready, 1, -1 do if not ready[i] then table.remove(ready, i) end end
end

function M.sent(self, ctx, action)
    self.receiving = action
    action.check_at = action.sent + 0.2
    for _, p in pairs(action.receivers) do result(self, ctx, action, p, nil, "submitted") end
end

return M
