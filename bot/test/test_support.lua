package.path = "bot/?.lua;" .. package.path
local support = require("lib.agent.support")
local root = assert(arg[1])
local sample = {sample_seq = 8, policy = "auto", character_id = 29, party_id = 80, party_generation = 1,
    party_status = "joined", party_member_ids = {29, 30, 32}, players_complete = true, visible_ids = {30}}
-- 独立文件协议：只提供收件所需的会话身份与跨次序号，不替换游戏观察、时钟或动作。
local ctx = {tick = {script_id = "me"}, state = {}}
local world = {map_id = 101, scene_generation = 4}
local function read(text, now, wall)
    local f = assert(io.open(root .. "/support.conf", "wb"))
    assert(f:write(text))
    assert(f:close())
    sample.sample_seq = sample.sample_seq + 1
    return support.receive(ctx, world, sample, root, now or 1, wall or 11000, true)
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
assert(read(view()).reason == "disabled")
