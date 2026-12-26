-- 支援与 1 Hz 采样不同步；回放真实的投影收件、候选、回读和 JSON 写出。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local sampling = require("lib.hunt.sampling")
local receiver = require("lib.agent.receiver")
local observations = require("lib.hunt.observations")
local actor = {id = 29, level = 80, job = 231, hp = 900, max_hp = 900, mp = 500, max_mp = 550,
    x = 750, y = -200, on_ground = true, on_rope = false, action_idle = true,
    skills_complete = true, skills = {["2301002"] = {level = 30, resource = {mpCon = 24, mobCount = 6}}},
    buffs_status = "ok", buffs = {}, party = {status = "joined", id = 80, generation = 1, member_ids = {29, 30, 31, 34}}}
local world = {ready = true, map_id = 101, scene_generation = 4, character = actor}
local plan = {actor = 29, unknown = {}, cooldown = {}, report = {}, catalog = {skills = {[2301002] = {[30] = {mpCon = 24}}}}}
local manager = {condition = plan, sessions = {}, active_request = {
    kind = "hunt", request_id = "hunt-a", character_id = 29, map_id = 101, scene_generation = 4}}
local ctx = {
    tick = {script_id = "me", time = 10}, state = {bot_root = "memory", coordination = {sample_seq = 8}},
    game = {character = actor, world = world, scene = {players_complete = true, players = {
        {character_id = 30, x = 800, y = -200}, {character_id = 31, x = 810, y = -200},
        {character_id = 34, x = 820, y = -200}}},
        inventory = {status = "ok", checksums_valid = true, items = {}, equipped = {{slot = -11, item_id = 1372016}}}},
    shared = {read = function() end},
}
local log, fail = {}, false
os.time = function() return math.floor(ctx.tick.time) end
io.open = function(path)
    if path == "memory/config.conf" then return nil, "not found", 2 end
    if path == "memory/support.conf" then
        local ms = os.time() * 1000
        local seq = ctx.state.coordination.sample_seq
        local report = ("v1 me 29 101 4 80 1 %d %d\n"):format(seq, ms + 2400)
        for id = 30, 31 do
            local hp = id == 30 and seq > 8 and 700 or 350
            report = report .. ("peer %d peer-%d 9 3 %d %d %d 800 -200 hunt %d 1000 5 50 0\n")
                :format(id, id, seq, ms - 100, ms + 2400, hp)
        end
        -- 废矿第一笔：龙骑生命增加 22 的同时，上限变为原来的 1.6 倍。
        report = report .. ("peer 34 peer-34 9 3 %d %d %d 820 -200 hunt %s 5 50 0\n")
            :format(seq, ms - 100, ms + 2400, seq == 8 and "5528 5550" or "5550 8880")
        return {read = function() return report end, close = function() end}
    end
    assert(path == "memory/hunt.jsonl" or path == "memory/events.jsonl")
    return {seek = function() return 0 end, close = function() return true end, write = function(_, line)
        if path == "memory/hunt.jsonl" then
            if fail then return nil end
            log[#log + 1] = line
        end
        return true
    end}
end
local function sample(t)
    ctx.tick.time = t
    sampling.step(ctx, manager, world)
    return log[#log]
end
local function has(line, text) return line:find(text, 1, true) ~= nil end
local function count(line, pattern) return select(2, line:gsub(pattern, "")) end

local line = sample(10)
assert(has(line, '"max_hp":900') and has(line, '"max_mp":550') and has(line, '"buff_stats":[]'))
ctx.tick.time = 10.2
local frame, choices = {now = ctx.tick.time, actor_id = actor.id, active = true, spare = true}, {}
receiver.collect(plan, ctx, manager, world, {}, 0.3, frame, choices)
local action = assert(require("lib.agent.condition").choose({}, {}, true, frame, choices))
action.sent = ctx.tick.time
receiver.sent(plan, ctx, action)
sample(10.2)
sample(10.3)
actor.buffs = {{stat = "WDEF"}, {stat = "SEAL", disease = true}, {stat = "BOOSTER", value = -2}}
line = sample(11)
assert(has(line, '"buff_stats":["BOOSTER","WDEF"]'))
assert(count(line, '"status":"submitted"') == 3 and not has(line, '"hp_after"'))
assert(has(line, '"target_session":"peer-30"') and has(line, '"target_session":"peer-31"'))
for _, field in ipairs({'"cast":1', '"elapsed_ms":200,', '"skill":2301002', '"kind":"restore_hp"', '"mp_cost":24',
    '"target_scene":9', '"target_party_generation":3', '"before_ms":9900', '"before_seq":8'}) do
    assert(count(line, field) == 3, field)
end
assert(count(line, '"missing_hp":650') == 2 and has(line, '"missing_hp":22'))
ctx.state.coordination.sample_seq = 9
ctx.tick.time, action.dispatched = 12, true
receiver.check(plan, ctx, manager, world)
actor.buffs_status = "unavailable"
line = sample(12)
assert(not has(line, "buff_stats") and not has(line, "submitted"))
assert(count(line, '"cast":1') == 3 and count(line, '"elapsed_ms":200,') == 3)
assert(count(line, '"after_ms":11900') == 3 and count(line, '"after_seq":9') == 3)
assert(count(line, '"dispatched":true') == 3 and plan.report.support.attribution == "unknown")
assert(has(line, '"status":"observed","target":30') and has(line, '"hp_after":700'))
assert(has(line, '"status":"unchanged","target":31') and has(line, '"hp_after":350'))
assert(has(line, '"status":"unknown","target":34') and has(line, '"hp_after":5550'), "上限变化不能判为恢复或无改善")
assert(not has(sample(13), "assists"))

local function submit(t, session)
    ctx.tick.time = t
    local cast = {id = 2311001, assist_kind = "cleanse", sent = t, scene_generation = 4,
        request_id = manager.active_request.request_id, receivers = {[30] = {id = 30, session_id = session}}}
    receiver.sent(plan, ctx, cast)
    sample(t)
    return cast
end
local rejected = submit(13.1, ("a"):rep(97))
rejected.dispatched, plan.receiving = false, nil
line = sample(14)
assert(count(line, '"cast":2') == 2 and has(line, '"dispatched":false') and has(line, '"status":"unknown"'))
assert(not has(line, '"after_ms"') and not has(line, '"target_session"'))

-- 观察异常或写入失败后，未落盘的动作和在途回读都不能在下一拍复活。
for _, cause in ipairs({"write", "capture", "overrun"}) do
    local t = ctx.tick.time
    submit(t + 0.1)
    local capture = observations.capture
    if cause == "capture" then observations.capture = function() error("unavailable") end end
    fail, ctx.tick.overrun = cause == "write", cause == "overrun"
    sample(t + 1)
    fail, ctx.tick.overrun, observations.capture = false, false, capture
    if cause ~= "overrun" then sample(t + 2) end
    line = log[#log]
    assert(has(line, '"gap":true') and has(line, '"assist_dropped":1') and not has(line, "assists"))
    assert(not has(sample(t + 3), "assist"))
    ctx.tick.time = t + 4.2
    receiver.check(plan, ctx, manager, world)
    assert(not plan.receiving and plan.report.support.status == "unknown")
    assert(not has(sample(t + 4.2), "assist"))
end

local t = ctx.tick.time
submit(t + 0.1)
manager.active_request.request_id = "hunt-b"
line = sample(t + 0.2)
assert(has(line, '"run":"me:2"') and not has(line, "assist") and not has(log[#log - 1], "assist"))
plan.receiving = nil
for i = 1, 9 do
    submit(t + 0.2 + i / 20)
    plan.receiving = nil
end
line = sample(t + 1.3)
-- 第九次提交被舍弃，不生成没有对应提交的 unknown。
assert(count(line, '"cast":') == 16 and has(line, '"assist_dropped":1') and has(line, '"cast":1,'), line)
actor.buffs, actor.buffs_status = {}, "ok"
for i = 1, 65 do actor.buffs[i] = {stat = "STAT_" .. i} end
assert(not has(sample(t + 2.4), '"buff_stats"'))
actor.buffs[65] = nil
assert(count(sample(t + 3.5), "STAT_") == 64)
actor.buffs[1].stat = "!!!"
assert(not has(sample(t + 4.6), '"buff_stats"'))

local capture = observations.capture
observations.capture = function(...)
    local point = capture(...)
    point.heat, point.padding = {sentinel = true}, ("a"):rep(32000)
    return point
end
for i = 1, 4 do submit(t + 4.6 + i / 20); plan.receiving = nil end
line = sample(t + 5.7)
assert(#line <= 32768 and has(line, '"heat":{"sentinel":true}') and has(line, '"assist_dropped":8'))
assert(not has(line, '"assists"'))
observations.capture = capture
assert(not has(sample(t + 6.8), "assist"))
print("outcome: ok")
