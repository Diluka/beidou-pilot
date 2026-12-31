local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c.world.facing = "Right"
c.character.job, c.character.magic_origin_is_caster = 200, true
c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
c.character.party = { status = "joined", id = 80, generation = 1, member_ids = { 43, 42 } }
c.inventory.equipped = { { slot = -11, item_id = 1372000 } }
c.scene.monsters = {
    {
        object_id = 8,
        template_id = 100100,
        x = 89,
        y = 100,
        active = true,
        can_fly = false,
        attack_rect = { left = 78, right = 100, top = 70, bottom = 100 },
    },
}
local ring = {
    status = "ok",
    character_id = 42,
    map_id = c.world.map_id,
    scene_generation = 1,
    first_seq = 1,
    last_seq = 0,
    events = {},
    observed_at_ms = 1700000000500,
}
c.local_attacks = ring
c:allow("skill")
c:manage("hunt", "metrics", "potions")
c:write("agent-supply.tsv", "2\t2120000\t1\t0\n2000002\t100\t0\t300\t0\t0\t0\n")
c.inventory.items = { { inventory_type = 2, slot = 1, item_id = 2000002, quantity = 3 } }
c:start()
c:advance(500)
c:command("hunt")
c:expect("skill")

local function last() return assert(("\n" .. c:read("hunt.jsonl")):match("\n([^\n]+)\n$")) end
local function tick()
    ring.observed_at_ms = 1700000000000 + c.now + 20
    c:tick()
end
local function sample()
    local previous, deadline = #c:read("hunt.jsonl"), c.now + 1300
    repeat
        tick()
        assert(c.now <= deadline)
    until previous ~= #c:read("hunt.jsonl")
    return last()
end
local function recent()
    local deadline = c.now + 1200
    local at = assert(last():match('"at_ms":(%d+)'))
    repeat
        local value = c:read("targets.json"):match('"recent_combat":(%b{})')
        if value and value:match('"at_ms":(%d+)') == at then return value end
        tick()
    until c.now > deadline
    error(c:read("targets.json"))
end
local function emit(targets, skill, x)
    local seq = ring.last_seq + 1
    ring.last_seq = seq
    local event = {
        seq = seq,
        at_ms = 1700000000000 + c.now,
        parsed = targets ~= nil,
        skill_id = skill,
        x = x or 10,
        y = 100,
        targets = targets,
    }
    table.insert(ring.events, event)
    if #ring.events > 32 then
        table.remove(ring.events, 1)
        ring.first_seq = ring.first_seq + 1
    end
    return event.at_ms
end

assert(last():find('"party_members":[42,43]', 1, true))
assert(sample():find('"events":[]', 1, true), last()) -- 持续按键不等于出手。
local at = emit({}, 2001005)
emit({}, 2001005)
assert(sample():find(("[1,%d,2001005,0,0,0,0,0]"):format(at), 1, true), last())
local empty = recent()
assert(empty:find('"aim_id":8') and empty:find('"focus_empty":2') and empty:find('"misses":0'), empty)
local miss = { { object_id = 8, hits = { 0 } } }
emit(miss, 2001005, 100)
emit(miss, 2001005, 100)
assert(sample():find('"after_seq":2'), last())
local misses = recent()
assert(misses:find('"focus_all_miss":2') and misses:find('"focus_empty":0') and misses:find('"damage":0'), misses)
assert(misses:find('"samples":4') and misses:find('"empty":2') and misses:find('"all_miss":2'), misses)
-- 同一批次混合群攻、普攻、未解析和未知段，按出手只记一次，不把旁人的命中记给 8。
emit(nil, nil)
emit({ { object_id = 8, hits = { -1, 0 } } }, 0)
at = emit({ { object_id = 8, hits = { 0 } }, { object_id = 9, hits = { 100, 200 } } }, 2001005)
local group = sample()
assert(group:find(("[7,%d,2001005,300,2,1,2,0]"):format(at), 1, true), group)
assert(group:find(",-1,0,0,0,-1,0]", 1, true) and group:find(",0,0,0,1,1,1]", 1, true))
assert(not group:find("object_id") and not group:find("aim_id"))
local mixed = recent()
assert(mixed:find('"effective":1') and mixed:find('"unknown":2') and mixed:find('"focus_hits":0'), mixed)
assert(mixed:find('"focus_misses":1') and mixed:find('"focus_empty":2'), mixed)
assert(sample():find('"events":[]', 1, true))
assert(recent():find('"samples":7')) -- 旧环快照不重放。
-- 紧接出手后短暂自动补血。没有换目标或断流，不应把攻击游标重置到这次出手之后。
emit({ { object_id = 8, hits = { 75, 0 } } }, 2001005)
c:allow("use_item")
c.character.hp = 320
local potion = c:expect("use_item")
c:dispatch(potion)
c.inventory.items[1].quantity, c.character.hp = 2, 600
assert(sample():find(",2001005,75,1,1,1,0]", 1, true), last())
for _ = 1, 10 do
    sample()
end
assert(recent():find('"samples":0'))
for _ = 1, 33 do
    emit({}, 0)
end
local overflow = sample()
assert(overflow:find('"after_seq":41') and overflow:find('"events":[]', 1, true))
assert(recent():find('"gap":true'))
ring.character_id = 43
assert(not sample():find('"combat":'))
ring.character_id = 42
emit(miss, 0)
assert(sample():find('"after_seq":42'))
c.character.party.member_ids = { 42, 44 }
emit(miss, 0)
assert(sample():find('"after_seq":43') and last():find('"party_members":[42,44]', 1, true))
c:manage("hunt")
c:advance(2200)
assert(not c:read("targets.json"):find('"recent_combat":'))
