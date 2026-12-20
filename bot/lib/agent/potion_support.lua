-- 用药保护只认本端连续实收。队友的法力变化只作关联线索，不能证明技能或未来施放。
local receiver = require("lib.agent.receiver")
local protocol = require("lib.agent.protocol")
local effects = require("lib.skill_effects")
local io_module = require("lib.io")
local defaults = require("defaults")
local M = {}

-- 现有报告没有远端技能等级。只取群疗各级共同的内框，消耗按本端 IMG 核对，
-- 不按职业推断技能；本人也可能施放同类恢复时无法区分来源，仍独立用药。
local heal = 2301002
local box = effects.describe({action = "skill", skill_id = heal, level = 1}).effects[1].geometry
local function inside(c, x, y)
    local dx, dy = c.x - x, c.y - y
    return dx > box.min_x and dx < box.max_x and dy > box.min_y and dy < box.max_y
end

local function report(self, ctx, trace, status, hp)
    local event = {status = status, hp = hp, peer = trace.peer, gain = trace.gain, period = trace.period,
        elapsed_ms = math.floor(1000 * (ctx.tick.time - trace.waiting)), attribution = "unknown"}
    self.report.potion_support = event
    io_module.event(ctx, "agent/potion_support", event)
end

local function clear(self, ctx, hp, reason)
    local trace = self.assistance
    if trace and trace.waiting then report(self, ctx, trace, reason or "independent", hp) end
    self.assistance = nil
end

-- 先检查本端危险，再读取已有的本地投影。绝不发请求、等待回执或推迟物品槽抢救。
function M.observe(self, ctx, state, world, counts, permitted)
    local c, now, request = world.character, ctx.tick.time, state.active_request
    local trace = self.assistance
    local party = ctx.game.character and ctx.game.character.party
    local scene = ctx.game.scene
    if not permitted or not request or request.kind ~= "hunt" or not request.hp_floor
        or not party or party.status ~= "joined" or not ctx.state.coordination
        or not scene or not scene.players_complete or not scene.players or not party.member_ids
        or not c.max_hp or not c.mp or not c.max_mp or not c.x or not c.y or not c.skills_complete or not c.skills
        or self.pending or self.exclusive or self.unknown.hp or self.unknown.mp then
        return clear(self, ctx, c.hp)
    end
    local learned = c.skills[tostring(heal)] or c.skills[heal]
    local threshold = defaults.pot_hp / 100
    local floor = math.max(request.hp_floor, 0.3)
    local margin = c.hp - c.max_hp * floor
    if learned and learned.level > 0 or margin <= c.max_hp * (threshold - floor) / 2 then
        return clear(self, ctx, c.hp)
    end
    -- 可见的同队成员不唯一时，不能把一人的扣蓝和另一人的治疗凑成连续支援。
    local nearby
    for _, player in ipairs(scene.players) do
        for _, id in ipairs(party.member_ids) do
            if player.character_id == id and id ~= c.id then
                if nearby or not player.x or not player.y or not inside(c, player.x, player.y) then
                    return clear(self, ctx, c.hp)
                end
                nearby = id
            end
        end
    end
    if not nearby then return clear(self, ctx, c.hp) end
    if trace and (trace.request ~= request.request_id or trace.map ~= world.map_id or trace.scene ~= world.scene_generation
        or trace.party ~= party.id or trace.generation ~= party.generation or trace.max_hp ~= c.max_hp
        or trace.index + 1 ~= ctx.tick.index or now - trace.time >= protocol.STATE_TTL_MS / 1000) then
        return clear(self, ctx, c.hp)
    end
    local low = c.hp < threshold * c.max_hp
    if not trace and (low or now < (self.next_baseline or 0)) then return end
    if not trace then
        self.next_baseline = now + 0.2
        trace = {request = request.request_id, map = world.map_id, scene = world.scene_generation,
            party = party.id, generation = party.generation, max_hp = c.max_hp, hp = c.hp, losses = {}}
        self.assistance = trace
    end
    local change = c.hp - trace.hp
    trace.index, trace.time, trace.hp = ctx.tick.index, now, c.hp
    if trace.waiting and (change < 0 or now >= trace.deadline) then return clear(self, ctx, c.hp, "fallback") end
    -- 一秒内的实际掉血再来两轮就会触线时，不给支援留任何等待窗口。
    while trace.losses[1] and now - trace.losses[1].at >= 1 do table.remove(trace.losses, 1) end
    if change < 0 then trace.losses[#trace.losses + 1] = {at = now, value = -change} end
    local loss = 0
    for _, entry in ipairs(trace.losses) do loss = loss + entry.value end
    if 2 * loss >= margin then return clear(self, ctx, c.hp) end
    if low and not trace.last then return clear(self, ctx, c.hp) end
    -- 每拍检查本地成员、异常、药耗和掉血；只在有回升、接近用药或低频更新基线时读磁盘。
    local actor = ctx.game.character
    if actor.buffs_status ~= "ok" or not actor.buffs then return clear(self, ctx, c.hp) end
    for _, buff in ipairs(actor.buffs) do if buff.disease then return clear(self, ctx, c.hp) end end
    local stock = counts(ctx.game.inventory)
    if not stock then return clear(self, ctx, c.hp) end
    for id, n in pairs(trace.stock or {}) do
        if (stock[id] or 0) < n then
            -- 正常射击也会减少消耗栏。仅排除本端目录已证实不恢复的弹药。
            local item, group = self.items[id], id // 10000
            if not item or item.recovery or group ~= 206 and group ~= 207 and group ~= 233 then
                return clear(self, ctx, c.hp)
            end
        end
    end
    trace.stock = stock
    if not low and change <= 0 and now < (trace.next_read or 0) then return end
    trace.next_read = now + 0.2
    local observation = receiver.observe(ctx, world, request)
    local p = observation and observation.by_id[nearby]
    if not p or not p.hp or not p.mp or not p.max_mp or p.mp < p.max_mp * defaults.pot_mp / 100
        or p.activity == "idle" or not inside(c, p.x, p.y) or not inside(c, p.report_x, p.report_y) then
        return clear(self, ctx, c.hp)
    end
    for _, row in pairs(p.states) do if row.disease then return clear(self, ctx, c.hp) end end
    if trace.peer and (trace.peer ~= p.id or trace.session ~= p.session_id or trace.peer_scene ~= p.scene_generation
        or trace.peer_party ~= p.party_generation or trace.sequence > p.sequence or trace.stamp > p.observed_ms) then
        return clear(self, ctx, c.hp)
    end
    trace.peer, trace.session, trace.peer_scene, trace.peer_party = p.id, p.session_id, p.scene_generation, p.party_generation
    if trace.waiting and change > 0 then return clear(self, ctx, c.hp, low and "partial" or "recovered") end
    -- 首次跨秒前只知道秒级下界。利用本地单调时间推进下界，排除过早采集、延迟到达的扣蓝。
    trace.lower = math.max(os.time() * 1000, (trace.lower or 0) + (now - (trace.read_at or now)) * 1000)
    trace.read_at = now
    if change >= c.max_hp * 0.1 then trace.rise = {at = now, amount = change, earliest = trace.lower} end
    if trace.mp and p.sequence > trace.sequence then
        local spent = trace.mp - p.mp
        if spent > 0 then
            for _, level in pairs(self.catalog.skills[heal] or {}) do
                if level.mpCon == spent then trace.debit = {at = now, cost = spent, stamp = p.observed_ms}; break end
            end
        end
    end
    trace.sequence, trace.stamp, trace.mp = p.sequence, p.observed_ms, p.mp
    -- 对端以秒级发布，允许扣蓝晚一份报告到达，但每份扣蓝和回升都只能配对一次。
    local rise, debit = trace.rise, trace.debit
    if rise and debit and debit.stamp >= rise.earliest - 250 and debit.at >= rise.at - 0.25 and debit.at <= rise.at + 1.25 then
        local last = trace.last
        trace.rise, trace.debit, trace.last = nil, nil, rise
        rise.cost = debit.cost
        trace.period = last and last.cost == rise.cost and rise.at - last.at or nil
        trace.gain = last and math.min(last.amount, rise.amount) or nil
    end
    if not low then return end
    if not trace.period or trace.period <= 0 or trace.period > 2.5 or now - trace.last.at > 2.5
        or p.activity ~= "hunt" or p.mp < trace.last.cost or trace.gain < threshold * c.max_hp - c.hp then
        return clear(self, ctx, c.hp)
    end
    local remaining = trace.last.at + trace.period - now
    if remaining > 0.5 or remaining < -0.25 then return clear(self, ctx, c.hp) end
    return trace
end

function M.defer(self, ctx, trace)
    if not trace.waiting then
        trace.waiting, trace.deadline = ctx.tick.time, ctx.tick.time + protocol.STATE_TTL_MS / 1000
        report(self, ctx, trace, "recheck", trace.hp)
    end
end

return M
