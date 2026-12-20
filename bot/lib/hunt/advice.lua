-- 同队互见只是选场参考。建议没有区域、目标、动作和授权字段，不进入分配回执。
local band = require("lib.hunt.band")
local mailbox = require("lib.io")
local M = { TOPIC = "agent.coord.advice" }

local function read(root, controller, sample, world)
    local file = io.open(root .. "/advice.conf", "rb")
    if not file then return end
    local line = file:read(513)
    file:close()
    if not line or #line > 512 then return end
    local session, cid, request, goal, map, scene, party, generation, seq, peer, stamp, expires = line:match(
        "^shared (%S+) (%d+) (%S+) (%S+) (%d+) (%d+) (%d+) (%d+) (%d+) (%d+) (%d+) (%d+)\n$")
    if session ~= controller or request ~= sample.request_id or goal ~= sample.goal_id
        or math.tointeger(cid) ~= sample.character_id or math.tointeger(map) ~= world.map_id
        or math.tointeger(scene) ~= world.scene_generation or math.tointeger(party) ~= sample.party_id
        or math.tointeger(generation) ~= sample.party_generation then return end
    seq, peer, stamp, expires = math.tointeger(seq), math.tointeger(peer), math.tointeger(stamp), math.tointeger(expires)
    if not seq or seq <= 0 or seq > sample.sample_seq or not peer or peer == sample.character_id
        or not stamp or not expires or expires <= stamp or expires - stamp > 2500 then return end
    for _, member in ipairs(sample.party_member_ids or {}) do
        if member == peer then
            return { peer = peer, seq = seq, observed_ms = stamp, expires_ms = expires,
                character_id = sample.character_id, request_id = request, goal_id = goal, map_id = world.map_id,
                scene_generation = world.scene_generation, party_id = sample.party_id, party_generation = sample.party_generation }
        end
    end
end

-- 与主控的半秒读盘周期一致。撤旧期间记下本地样本水位，旧建议不能在解除分区后重新生效。
function M.update(ctx, state, sample, world, now, wall, available)
    if available and now < (state.next_advice or 0) then return end
    if not available then
        state.advice_seq = sample.sample_seq
    else
        state.next_advice = now + 0.5
        local hint = read(ctx.state.bot_root, ctx.tick.script_id, sample, world)
        if hint and wall >= state.wall and hint.observed_ms <= wall and hint.expires_ms > wall then
            if hint.seq > (state.advice_seq or 0) then
                local ttl = hint.expires_ms - wall
                hint.deadline = now + ttl / 1000
                if ctx.shared.publish(M.TOPIC, hint, ttl, "scene") then
                    if state.advice_live ~= hint.peer then mailbox.event(ctx, "hunt.advice", hint) end
                    state.advice_seq, state.advice_live = hint.seq, hint.peer
                    return
                end
            elseif hint.seq == state.advice_seq then
                return -- 再读相同文件不能延长原单调时钟截止。
            end
        end
    end
    if state.advice_live and ctx.shared.publish(M.TOPIC, { withdrawn = true }, 500, "scene") then
        mailbox.event(ctx, "hunt.advice", { withdrawn = true, peer = state.advice_live })
        state.advice_live = nil
    end
end

function M.current(goal, env)
    if goal.runtime.band or not env.controller or not env.players then return end
    local fact = env.read(M.TOPIC)
    local hint = fact and fact.value
    local spec = goal.spec
    if not hint or hint.withdrawn or fact.session_id ~= env.controller or fact.scope ~= "scene"
        or hint.request_id ~= spec.request_id or hint.goal_id ~= goal.id or hint.character_id ~= spec.character_id
        or hint.map_id ~= spec.map_id or hint.scene_generation ~= spec.scene_generation
        or env.real_now >= hint.deadline or (os.time() + 1) * 1000 >= hint.expires_ms then return end
    local party = band.party(env.character)
    if party.party_id ~= hint.party_id or party.party_generation ~= hint.party_generation then return end
    local scene = env.players()
    if not scene or not scene.players_complete then return end
    for _, peer in ipairs(scene.players or {}) do
        if peer.character_id == hint.peer and peer.x and peer.y then return peer end
    end
end

return M
