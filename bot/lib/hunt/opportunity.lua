-- 主控只向本角色的狩猎调度分享本拍的机会。没有施法承诺，真正行动仍由状态管理器重查。
local band = require("lib.hunt.band")
local cells = require("lib.hunt.cells")
local config = require("lib.config")
local defaults = require("defaults")
local effects = require("lib.skill_effects")
local states = require("lib.observation.effects").states
local capabilities = require("lib.combat.capabilities")
local skills = require("lib.agent.condition_skills")
local M = {TOPIC = "agent.hunt.opportunity"}
local HEAL, BLESS = 2301002, 2301004

local function discount(active)
    if active["buff:INFINITY"] then return "INFINITY" end
    local concentrate = active["buff:CONCENTRATE"]
    return concentrate and concentrate.value
end

-- 与 receiver.choose 一致，只认有实学、成本和已核验队伍选框的能力。未确认的同属性也不能覆盖。
local function outgoing(ctx, plan, request)
    local c, now = ctx.game.character, ctx.tick.time
    if not config.enabled(ctx.state.bot_root, "buffs") or not c.skills_complete or not plan.catalog
        or plan.pending or plan.receiving or plan.exclusive or not states(c) then return end
    local floor = math.max(request.hp_floor, defaults.pot_hp / 100)
    local function ready(id)
        if plan.unknown[id] or now < (plan.cooldown[id] or 0) then return end
        local cap = capabilities.inspect(ctx.game, id, plan.catalog, nil, floor)
        local first = cap.dispatchable and cap.action.effects[1]
        if first and first.target == "self_and_party" and first.geometry then return cap end
    end
    local heal, bless = ready(HEAL), ready(BLESS)
    if bless then
        local active = {}
        for _, buff in ipairs(c.buffs) do active[buff.stat] = buff end
        for _, option in ipairs(skills.candidates(c, plan.catalog, active, ctx.game.inventory, floor)) do
            if option.id == BLESS then
                for stat in pairs(option.effects) do
                    for _, unknown in pairs(plan.unknown) do
                        if unknown.effects and unknown.effects[stat] then return heal end
                    end
                end
                return heal, bless
            end
        end
    end
    return heal
end

-- 祝福是一次群体动作。任意可见成员强度不明或会被降档，整份快照不据此引导靠近。
local function improvement(cap, current)
    if not current then return end
    local gain = false
    for _, effect in ipairs(cap.action.effects) do
        local old, value = current["buff:" .. effect.stat], effect.strength.value
        if old and (not old.value or old.value > value) then return end
        if not old or old.value < value then gain = true end
    end
    return gain
end

-- 只沿用 potion_support 已配对的近期实收和扣蓝，不把队友职业、活动或缺血当作施法证据。
local function incoming(ctx, world, sample, trace, peer)
    local c = world.character
    if not trace or not trace.last or not trace.period or trace.period <= 0 or trace.period > 2.5
        or trace.index ~= ctx.tick.index or trace.request ~= sample.request_id or trace.map ~= world.map_id
        or trace.scene ~= world.scene_generation or trace.party ~= sample.party_id or trace.generation ~= sample.party_generation
        or trace.max_hp ~= c.max_hp or c.hp >= c.max_hp or peer.activity ~= "hunt" or peer.character_id ~= trace.peer
        or peer.session_id ~= trace.session or peer.scene_generation ~= trace.peer_scene or peer.party_generation ~= trace.peer_party
        or peer.sequence < trace.sequence or peer.observed_ms < trace.stamp or not peer.mp or peer.mp < trace.last.cost
        or peer.mp < peer.max_mp * defaults.pot_mp / 100 or not config.enabled(ctx.state.bot_root, "potions") then return end
    for _, row in pairs(peer.states) do if row.disease then return end end
    return math.floor((trace.last.at + 2.5 - ctx.tick.time) * 1000)
end

local function snapshot(ctx, world, sample, report, battle, wall)
    local state, now = ctx.state, ctx.tick.time
    local manager = state.agent_manager
    local request, plan = manager.active_request, manager.condition
    if not report.peers or not sample.eligible or not sample.goal_id or state.support_activity ~= "hunt"
        or not request or request.kind ~= "hunt" or request.request_id ~= sample.request_id
        or request.character_id ~= sample.character_id or plan.actor ~= sample.character_id
        or request.map_id ~= world.map_id or request.scene_generation ~= world.scene_generation then return end
    local ttl = math.floor((state.support_deadline - now) * 1000)
    local fact = {request_id = sample.request_id, goal_id = sample.goal_id, character_id = sample.character_id,
        map_id = world.map_id, scene_generation = world.scene_generation, party_id = sample.party_id,
        party_generation = sample.party_generation, at = now, wall = wall}
    local heal, bless = outgoing(ctx, plan, request)
    if bless and improvement(bless, states(ctx.game.character)) == nil then bless = nil end
    local count, lifetime, trace = 0, 0
    -- shared 只支持 1 KiB 的浅表；一份事实原子替换全部队友，技能成本和等级只传一次。
    for key, peer in pairs(report.peers) do
        local source = battle and battle.sources[key]
        local previous = state.field_water and state.field_water[key]
        -- B1 可单独提供支援；B2 已因回退或撤销而淘汰的来源不能再借 B1 恢复。
        local stale = peer.sequence and not source and previous and (peer.observed_ms < previous.stamp
            or previous.session ~= peer.session_id and peer.observed_ms == previous.stamp
            or previous.session == peer.session_id and (previous.seq >= peer.sequence
                or previous.scene > peer.scene_generation or previous.party > peer.party_generation))
        if not peer.sequence or stale then
            if peer.reason ~= "not_visible" then bless = nil end
        else
            count = count + 1
            local i, id = count, peer.character_id
            local left = math.min(ttl, (source or peer).expires_ms - wall)
            lifetime = math.max(lifetime, left)
            fact["id" .. i], fact["x" .. i], fact["y" .. i], fact["ttl" .. i] = id, peer.x, peer.y, left
            if source and source.platform > 0 then
                fact["layer" .. i] = source.platform
                if source.activity == "hunt" and source.counts[tostring(source.platform)] then fact["active" .. i] = true end
            end
            local target = {kind = "party", present = true, hp = peer.hp, observed_ms = peer.observed_ms}
            if heal and peer.states and (peer.missing_hp or 0) > 0 and capabilities.matches(heal.action.effects[1], target) then
                fact["heal" .. i] = true
            end
            if bless then
                local gain = improvement(bless, peer.states)
                if gain == nil then bless = nil
                elseif gain and capabilities.matches(bless.action.effects[1], target) then fact["bless" .. i] = true end
            end
            if peer.states then fact["incoming" .. i] = incoming(ctx, world, sample, plan.assistance, peer) end
            if fact["incoming" .. i] then trace = plan.assistance end
        end
    end
    if lifetime <= 0 then return end
    if heal then fact.heal, fact.heal_mp, fact.heal_ms = heal.level, heal.mp, heal.mp_discount_ms end
    if bless then
        fact.bless, fact.bless_mp, fact.bless_ms = bless.level, bless.mp, bless.mp_discount_ms
        for _, effect in ipairs(bless.action.effects) do fact[effect.stat] = effect.strength.value end
    end
    if fact.heal_ms or fact.bless_ms then fact.discount = discount(states(ctx.game.character)) end
    return fact, lifetime, trace
end

local function withdraw(ctx)
    if ctx.state.opportunity_live and ctx.shared.publish(M.TOPIC, {withdrawn = true}, 500, "scene") then
        ctx.state.opportunity_live = nil
    end
end

-- 秒间只撤销，不重读投影、不替新报告补作 B2，也不为原快照续期。
function M.recheck(ctx)
    local state, live = ctx.state, ctx.state.opportunity_live
    if live.sources ~= state.support_sources or state.support_activity ~= "hunt"
        or live.trace and live.trace ~= state.agent_manager.condition.assistance then withdraw(ctx) end
end

function M.publish(ctx, world, sample, report, battle, wall)
    local fact, ttl, trace = snapshot(ctx, world, sample, report, battle, wall)
    local state = ctx.state
    if fact and ctx.shared.publish(M.TOPIC, fact, ttl, "scene") then
        state.opportunity_live = {sources = state.support_sources, management = state.management, trace = trace}
    else
        withdraw(ctx)
    end
end

-- 两端点分别推回施法者的绝对位置，再取开区间交集。实收方向相反，远端等级未知，只用共同内框。
local function add(row, x, y, kind, id, level, remaining, mp)
    if remaining <= 0 then return end
    local box = effects.describe({action = "skill", skill_id = id, level = level}).effects[1].geometry
    local min_x, max_x, min_y, max_y = -box.max_x, -box.min_x, -box.max_y, -box.min_y
    if kind == "incoming" then min_x, max_x, min_y, max_y = box.min_x, box.max_x, box.min_y, box.max_y end
    min_x, max_x = math.max(x, row.x) + min_x, math.min(x, row.x) + max_x
    min_y, max_y = math.max(y, row.y) + min_y, math.min(y, row.y) + max_y
    if min_x < max_x and min_y < max_y then
        row.offers[#row.offers + 1] = {kind = kind, skill_id = id, min_x = min_x, max_x = max_x,
            min_y = min_y, max_y = max_y, remaining_ms = remaining, mp = mp}
    end
end

function M.read(goal, env, world)
    if not env.controller or not env.players or not env.real_now or not world.ready or not world.character then return end
    local fact = env.read(M.TOPIC)
    if not fact or fact.session_id ~= env.controller or fact.scope ~= "scene" then return end
    local f, spec, c = fact.value, goal.spec, env.character
    local party = band.party(c)
    if f.withdrawn or f.request_id ~= spec.request_id or f.goal_id ~= goal.id or f.character_id ~= spec.character_id
        or f.character_id ~= party.character_id or f.character_id ~= world.character.id
        or f.map_id ~= world.map_id or f.map_id ~= spec.map_id or f.scene_generation ~= world.scene_generation
        or f.scene_generation ~= spec.scene_generation or party.party_status ~= "joined" or f.party_id ~= party.party_id
        or f.party_generation ~= party.party_generation or env.real_now < f.at then return end
    local elapsed = math.max(math.ceil((env.real_now - f.at) * 1000), os.time() * 1000 - f.wall)
    -- 投影间隔内见过离场，重入也须等下一份快照，不能在同一份旧坐标上重新起步。
    local lost = goal.runtime.opportunity_lost
    if not lost or lost.at ~= f.at then
        lost = {at = f.at}
        goal.runtime.opportunity_lost = lost
    end
    local scene = env.players()
    if not scene or not scene.players_complete or not scene.players then lost.all = true end
    if lost.all then return end
    local visible, rows = {}, {}
    for _, p in ipairs(scene.players) do
        if not p.character_id or visible[p.character_id] then lost.all = true; return end
        visible[p.character_id] = p
    end
    -- 主控的技能成本和强度来自实学目录；读取时另查本拍的限制、实学、减免及本人覆盖。
    local active = states(c)
    local allowed = active and c.skills_complete and c.skills and c.mp and c.on_ground and c.on_rope == false and c.action_idle
    local receiving = active and c.hp and c.max_hp and c.hp < c.max_hp
    for _, buff in ipairs(c.buffs or {}) do
        if buff.stat == "SEAL" or buff.stat == "STUN" or buff.stat == "MONSTER_RIDING" then allowed = false end
        if buff.disease then receiving = false end
    end
    if allowed and f.discount and discount(active) ~= f.discount then allowed = false end
    local function learned(id, level, mp)
        local entry = allowed and level and (c.skills[tostring(id)] or c.skills[id])
        return entry and entry.level == level and c.mp >= mp
    end
    local heal = learned(HEAL, f.heal, f.heal_mp) and not active["disease:ZOMBIFY"]
    local bless = learned(BLESS, f.bless, f.bless_mp)
    if bless then
        for stat in pairs(skills.rule(BLESS).effects) do
            local old = active["buff:" .. stat]
            if old and (not old.value or old.value > f[stat]) then bless = false end
        end
    end
    for i = 1, 5 do
        local id = f["id" .. i]
        if not id then break end
        local p, ttl = visible[id], f["ttl" .. i]
        if not p or not p.x or not p.y or cells.relation(party, id) ~= "teammate" then lost[id] = true end
        if not lost[id] and ttl > elapsed then
            local x, y, platform = f["x" .. i], f["y" .. i], f["layer" .. i]
            local graph = goal.runtime.graph
            if platform and (not graph or cells.platform_at(graph, p.x, p.y, graph.model.stand_height) ~= platform) then
                platform = nil
            end
            local row = {id = id, x = p.x, y = p.y, platform = platform, active = platform ~= nil and f["active" .. i] == true,
                offers = {}}
            if heal and f["heal" .. i] then
                add(row, x, y, "restore_hp", HEAL, f.heal, math.min(ttl, f.heal_ms or ttl) - elapsed, f.heal_mp)
            end
            if bless and f["bless" .. i] then
                add(row, x, y, "attribute", BLESS, f.bless, math.min(ttl, f.bless_ms or ttl) - elapsed, f.bless_mp)
            end
            if receiving and f["incoming" .. i] then
                add(row, x, y, "incoming", HEAL, 1, math.min(ttl, f["incoming" .. i]) - elapsed)
            end
            if row.active or #row.offers > 0 then rows[#rows + 1] = row end
        end
    end
    table.sort(rows, function(a, b) return a.id < b.id end)
    if #rows > 0 then return rows end
end

return M
