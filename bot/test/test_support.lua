package.path = "bot/?.lua;" .. package.path
local support = require("lib.agent.support")
local io_module = require("lib.io")
local root = assert(arg[1])
local c = {id = 29, hp = 112, max_hp = 112, mp = 5, max_mp = 50, buffs_status = "ok", buffs = {}}
local sample = {sample_seq = 8, policy = "auto", character_id = 29, party_id = 80, party_generation = 1,
    party_status = "joined", party_member_ids = {29, 30, 32}, players_complete = true, visible_ids = {30}}
local ctx = {game = {character = c}, tick = {script_id = "me"}, state = {bot_root = root,
    coordination = sample, support_activity = "idle"}}
local world = {ready = true, character = c, map_id = 101, scene_generation = 4}
local function own() return support.local_state(ctx, world, sample) end
assert(own().activity == "idle" and #own().states == 0)
assert(io_module.publish(ctx, world, 1, "agent"))
local file <close> = assert(io.open(root .. "/state.json"))
local raw = file:read("a")
assert(raw:find('"states":[]', 1, true) and raw:find('"reason":"no_projection"', 1, true))
c.buffs = {{stat = "PAD", disease = false, value = 20, buff_id = 123, remaining_ms = 60000}}
assert(own().states[1].source == 123)
c.buffs[2] = {stat = "SPEED", disease = false, duration_ms = 0, remaining_ms = 0, value = 10}
local attrs = own().states
assert(#attrs == 2 and (attrs[1].stat == "SPEED" and attrs[1] or attrs[2]).remaining_ms == nil)
c.buffs_status = "unknown"
assert(not own().states)
c.mp = nil
assert(not own().hp)
c.mp = 0
-- 本人两次独立上报均处于自保区且仍在损血；不是施法者拿自己的吃药线看别人。
ctx.state.support_activity, sample.request_id = "hunt", "one"
local request = {kind = "hunt", request_id = "one", hp_floor = 0.3}
ctx.state.agent_manager = {active_request = request}
local function observe(hp, now)
    sample.sample_seq, ctx.tick.time, c.hp = sample.sample_seq + 1, now, hp
    return own().pressure
end
assert(not observe(60, 1) and not own().pressure)
assert(not observe(59, 1.5) and observe(45, 2) and not observe(46, 3) and not observe(46, 4))
assert(not observe(35, 7))
sample.request_id, request.request_id = "two", "two"
assert(not observe(34, 8))
sample.party_generation = 2
assert(not observe(33, 9))
c.max_hp = 150
assert(not observe(22, 10))
ctx.state.support_activity = "busy"
assert(not observe(21, 11))
ctx.state.support_activity = "hunt"
assert(not observe(80, 12) and observe(60, 13))
assert(not observe(130, 14) and not observe(30, 15))
sample.party_generation, ctx.state.support_activity, c.hp, c.max_hp = 1, "idle", 112, 112
ctx.state.agent_manager = nil
local function read(text, now, wall)
    local f = assert(io.open(root .. "/support.conf", "wb"))
    assert(f:write(text))
    assert(f:close())
    sample.sample_seq = sample.sample_seq + 1
    return support.receive(ctx, world, sample, root, now or 1, wall or 11000, own())
end
local function view(states, hp)
    return ("v1 me 29 101 4 80 1 %d 12500\npeer 30 teammate 9 3 33 9900 12400 230 -99 hunt %s %s\n")
        :format(sample.sample_seq, hp or "70 100 0 123", states or "PAD,0,20,123,60000;SEAL,1,-,-,-")
end
local report = read(view())
local p = report.peers['30']
assert(p and p.missing_hp == 30 and p.mp == 0 and p.activity == "hunt" and p.x == 230 and p.y == -99)
assert(p.session_id == "teammate" and p.party_generation == 3 and p.scene_generation == 9)
assert(p.states['buff:PAD'].remaining_ms == 58900 and p.states['disease:SEAL'].disease)
assert(report.peers['32'].reason == "not_visible")
assert(not p.pressure and read(view("0 pressure")).peers['30'].pressure)
assert(read(view("0 pressure", "100 100 8 123")).reason == "invalid")
assert(read(view("0 pressure", "- - - -")).reason == "invalid")
assert(read((view("0 pressure"):gsub("hunt", "busy"))).reason == "invalid")
assert(read(view("0 other")).reason == "invalid")
assert(read(view("0", "100 100 8 123")).peers['30'].missing_hp == 0)
p = read(view("-", "- - - -")).peers['30']
assert(not p.states and not p.missing_hp)
assert(not read(view("PAD,0,20,123,1000")).peers['30'].states)
assert(read(view(), 2, 12400).peers['30'].reason == "expired")
assert(read(view(), 3, 12500).reason == "expired")
assert(read((view():gsub("v1 me", "v1 other"))).reason == "identity_changed")
assert(read((view():gsub("101 4", "101 5"))).reason == "identity_changed")
assert(read((view():gsub("80 1 ", "80 2 "))).reason == "identity_changed")
assert(read((view():gsub("peer 30", "peer 31"))).reason == "invalid")
assert(read("").reason == "withdrawn")
local old = view()
assert(read(old).peers['30'].hp == 70)
assert(read(old, 3).reason == "expired")
assert(read(old).reason == "stale_sequence")
old = view()
assert(read(old).peers['30'].hp == 70)
sample.visible_ids = {}
assert(read(old).peers['30'].reason == "not_visible")
sample.visible_ids = {30}
assert(read(old).peers['30'].reason == "no_fresh_report")
assert(read(view()).peers['30'].hp == 70)
local clock = {}
assert(support.wall(clock, 10.98, 10) == 11000)
local upper = support.wall(clock, 11.1, 11)
assert(upper >= 11100 and upper < 11850)
assert(support.wall(clock, 13.1, 13) == 14000)
sample.players_complete = false
assert(read(view()).reason == "visibility_unknown")
sample.policy = "off"
assert(not own() and read(view()).reason == "disabled")
