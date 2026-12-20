-- 主控把本拍已通过 B1/B2 核验的同伴交给本角色调度；不转交怪物、动作或分区许可。
local band = require("lib.hunt.band")
local cells = require("lib.hunt.cells")
local geometry = require("lib.hunt.geometry")
local M = {TOPIC = "agent.hunt.field"}

local function withdraw(ctx)
    if ctx.state.field_live and ctx.shared.publish(M.TOPIC, {withdrawn = true}, 500, "scene") then
        ctx.state.field_live = nil
    end
end

-- 秒间不补读文件、不续期。行动前已读到不同的来源，或主控已看到离场，就撤下旧快照。
function M.recheck(ctx)
    local state, sample = ctx.state, ctx.state.coordination
    if not sample or not sample.eligible or state.support_activity ~= "hunt" then return withdraw(ctx) end
    local visible = {}
    for _, id in ipairs(sample.visible_ids or {}) do visible[id] = (visible[id] or 0) + 1 end
    local changed = state.field_live ~= state.support_sources
    for id, peer in pairs(state.field_peers) do
        if peer.deadline > ctx.tick.time and (not sample.players_complete or visible[id] ~= 1) then
            peer.deadline, changed = ctx.tick.time, true
        end
    end
    if changed then withdraw(ctx) end
end

function M.publish(ctx, world, sample, battle)
    if not ctx.shared or not ctx.shared.publish then return end
    local state = ctx.state
    if not battle or not sample.eligible or not sample.goal_id or state.support_activity ~= "hunt"
        or not state.support_sources then return withdraw(ctx) end
    local wall, now = battle.checked_ms, ctx.tick.time
    local fact = {request_id = sample.request_id, goal_id = sample.goal_id, character_id = sample.character_id,
        map_id = world.map_id, scene_generation = world.scene_generation, terrain = battle.terrain,
        party_id = sample.party_id, party_generation = sample.party_generation, sequence = sample.sample_seq,
        at = now, wall = wall}
    local previous = state.field_peers
    local peers, ttl = {}, 0
    for key, source in pairs(battle.sources) do
        local id = math.tointeger(key)
        if id ~= sample.character_id and source.activity == "hunt" then
            -- 1 KiB 内以首次见到该身份的本端序号代替冗长的会话、场景、队伍和任务标识。
            local plan = source.intent
            local old = previous and previous[id]
            local same = old and old.session == source.session_id and old.scene == source.scene_generation
                and old.party == source.party_generation
            local round = plan and plan.request_id .. "\n" .. plan.goal_id or same and old.round
            local tag = same and (not old.round or old.round == round) and old.tag or sample.sample_seq
            local deadline = math.min(state.support_deadline, now + (source.expires_ms - wall) / 1000)
            if same and old.sequence == source.sequence then
                deadline = math.min(deadline, old.deadline)
            end
            peers[id] = {tag = tag, round = round, deadline = deadline, session = source.session_id,
                scene = source.scene_generation, party = source.party_generation, sequence = source.sequence}
            local left = math.floor((deadline - now) * 1000)
            if left > 0 then
                local row = ("%d,%d,%d,%d,%d"):format(tag, source.sequence, source.observed_ms, left, source.platform)
                if plan then
                    row = row .. (",%d,%d,%d,%d,%s,%d,%d,%d"):format(plan.version, plan.platform, plan.left,
                        plan.right, plan.phase, plan.eta_ms, plan.damage, plan.heal)
                end
                fact[tostring(id)], ttl = row, math.max(ttl, left)
            end
        end
    end
    state.field_peers = peers
    if ttl > 0 and ctx.shared.publish(M.TOPIC, fact, ttl, "scene") then
        state.field_live = state.support_sources
    else
        withdraw(ctx)
    end
end

local function decode(row, wall)
    if type(row) ~= "string" then return end
    local tag, seq, stamp, ttl, layer, tail = row:match("^(%d+),(%d+),(%d+),(%d+),(%d+)(.*)$")
    if not tag then return end
    local peer = {session_id = tag, sequence = tonumber(seq), observed_ms = tonumber(stamp),
        expires_ms = wall + tonumber(ttl), platform = tonumber(layer)}
    if tail ~= "" then
        local version, target, left, right, phase, eta, damage, heal =
            tail:match("^,(%d+),(%d+),(%-?%d+),(%-?%d+),(%a+),(%d+),(%d+),(%d+)$")
        if phase == "travel" or phase == "arrived" then
            peer.intent = {version = tonumber(version), platform = tonumber(target), left = tonumber(left),
                right = tonumber(right), phase = phase, eta_ms = tonumber(eta), damage = tonumber(damage),
                heal = tonumber(heal)}
        end
    end
    return peer, tag .. ":" .. seq
end

function M.read(goal, env, world)
    if not env.controller or not env.players or not env.real_now or not world.ready or not world.character then return end
    local fact = env.read(M.TOPIC)
    if not fact or fact.session_id ~= env.controller or fact.scope ~= "scene" then return end
    local f, spec, graph = fact.value, goal.spec, goal.runtime.graph
    local party = band.party(env.character)
    if type(f) ~= "table" or f.withdrawn or f.request_id ~= spec.request_id or f.goal_id ~= goal.id
        or f.character_id ~= spec.character_id or f.character_id ~= party.character_id
        or f.character_id ~= world.character.id
        or f.map_id ~= world.map_id or f.map_id ~= spec.map_id or f.scene_generation ~= world.scene_generation
        or f.scene_generation ~= spec.scene_generation or party.party_status ~= "joined" or f.party_id ~= party.party_id
        or f.party_generation ~= party.party_generation or type(f.sequence) ~= "number" or type(f.wall) ~= "number"
        or type(f.at) ~= "number" or env.real_now < f.at or not graph or not f.terrain
        or f.terrain ~= geometry.version(graph.navigation) then return end
    local wall = math.max(f.wall + math.ceil((env.real_now - f.at) * 1000), os.time() * 1000)
    local scene, visible = env.players(), {}
    local complete = scene and scene.players_complete and scene.players
    if complete then
        for _, p in ipairs(scene.players) do
            if not p.character_id or visible[p.character_id] then complete = false; break end
            visible[p.character_id] = p
        end
    end
    -- 同一对端样本被本端再次发布也不恢复离场前的证据。
    local previous, lost, peers = goal.runtime.field_lost or {}, {}, {}
    for _, id in ipairs(party.party_member_ids) do
        local key = tostring(id)
        local peer, token = decode(f[key], f.wall)
        if peer and id ~= party.character_id then
            local p = visible[id]
            if not complete or not p or not p.x or not p.y or previous[id] == token then
                lost[id] = token
            elseif peer.expires_ms > wall then
                peer.x, peer.y = p.x, p.y
                if peer.platform > 0 and cells.platform_at(graph, p.x, p.y, graph.model.stand_height) ~= peer.platform then
                    peer.platform = 0
                end
                if peer.intent and peer.intent.phase == "arrived" and peer.platform ~= peer.intent.platform then
                    peer.intent = nil
                    lost[id] = token
                end
                peers[key] = peer
            end
        end
    end
    goal.runtime.field_lost = lost
    if next(peers) then return {sequence = f.sequence, peers = peers, wall = wall} end
end

return M
