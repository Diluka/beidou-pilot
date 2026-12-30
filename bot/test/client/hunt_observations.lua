local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c.world.facing = "Right"
c.character.job, c.character.magic_origin_is_caster = 200, true
c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
c.character.party = { status = "none", generation = 1 }
c.character.experience = 100
c.inventory.equipped = { { slot = -11, item_id = 1372000 } }
c.inventory.capacities = { ["2"] = 64 }
for i, item in ipairs({ 2060000, 2070000, 2330000, 2000001, 2010000, 2020000, 2050000, 2040000 }) do
    c.inventory.items[i] = { inventory_type = 2, item_id = item, quantity = i, slot = i }
end
local mob = {
    object_id = 8,
    template_id = 100100,
    x = 89,
    y = 100,
    active = true,
    can_fly = false,
    attack_rect = { left = 78, right = 100, top = 70, bottom = 100 },
}
c.scene.monsters = { mob }
c:allow("skill")
c.combat_rewards = {
    source = "beidou_1_12_contributor_kill_reward",
    map_id = c.world.map_id,
    scene_generation = 1,
    total_experience = 0,
    kills = {},
}
c:observe()
local initial = c:read("config.conf")
c:write("config.conf", initial .. "manage_metrics=0\nmanage_hunt=0\n")
c:start()
c:advance(500)
assert(not c:read("hunt.jsonl"))
assert(not c:session("lib.hunt.sampling"), "未启用统计不应提前装载采样模块")
c:write("config.conf", initial)
c:write("hunt.jsonl", '{"torn"')
local id = c:command("hunt")
c:expect("skill")
assert(c:session("lib.hunt.sampling").id == c.id)
local function last() return assert(c:read("hunt.jsonl"):match("([^\n]+)\n$")) end
local first = last()
assert(c:read("hunt.jsonl"):find('{"torn"\n{', 1, true))
assert(first:find('"mode":"solo"') and first:find('"run":"' .. c.id .. ':1"'))
assert(first:find('"ammo":6') and first:find('"potions":22') and first:find('"weapon":1372000'))
assert(first:find('"edges":[[1,2],[2,3],[3,4]]', 1, true) and first:find('"platforms":'))
assert(first:find('"mobs":[[1,100100,1]]', 1, true))
c:advance(500)
c.character.hp, c.character.experience = 570, 140
local rewards = c.combat_rewards
rewards.total_experience = 20
rewards.kills = {
    { sequence = 1, age_ms = 20, experience = 10 },
    { sequence = 2, age_ms = 0, experience = 10 },
    { sequence = 2, age_ms = 0, experience = 10 },
}
c:advance(1200)
assert(last():find('"phase":"fight"') and last():find('"skill":2001005') and not last():find('"platforms":'))
local trends = c:read("hunt-trends.json")
assert(trends:find('"request_id":"' .. id .. '"') and trends:find('"motion":"stationary"'))
assert(trends:find('"hp_down_observed":30') and trends:find('"exp_received":40'))
-- 两条有效击杀已可发布个人贡献；重复序号不能算第三次击杀。
c:wait(function() return last():find('"reward_exp":20,"reward_seq":2') end)
local path = "maps/" .. c.world.map_id .. ".json"
assert(not c:read(path))
rewards.kills[3] = { sequence = 3, age_ms = 0, experience = 5 }
rewards.total_experience = 25
c:advance(2000)
rewards.total_experience = 45
c:advance(2300)
assert(last():find('"reward_exp":45,"reward_seq":3'))
local heat = c:read("hunt-heat.json")
assert(heat:find('"schema":"beidou-hunt-maps/v1"', 1, true) and heat:find('"exp_received":40'))
assert(heat:find('"by_source":{"unknown":40}', 1, true), "击杀奖励与经验差不按站位强行归因")
c:enter(102000000, 10, 100)
c:advance(1000)
assert(last():find('"end_reason":"map_changed"'))
local map = assert(c:read(path))
assert(map:find('"exp_delta_observed":20') and map:find('"visits":1'))
assert(not c:read("maps/102000000.json"))

-- 同图换单分开记账。采样关闭不影响狩猎，恢复要开新轮次，文件轮转不能截断旧记录。
c = Client.new()
c.character.job, c.character.magic_origin_is_caster = 200, true
c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
c.character.party = { status = "joined", id = 80, generation = 1, member_ids = { 42, 43 } }
c.inventory.equipped = { { slot = -11, item_id = 1372000 } }
local config = c:read("config.conf")
c:start()
c:advance(500)
local old = (" "):rep(2 * 1024 * 1024 - 8)
c:write("hunt.jsonl", old)
c:command("hunt")
c:advance(500)
assert(c:read("hunt.1.jsonl") == old and last():find('"seq":1'))
local roster = assert(last():match('"roster":"([^"]+)"'))
local equipment = assert(last():match('"equipment":"([^"]+)"'))
c.character.party.member_ids = { 43, 42 }
c.inventory.equipped[1].item_id = 1372016
c:advance(1000)
assert(last():match('"roster":"([^"]+)"') == roster)
assert(assert(last():match('"equipment":"([^"]+)"')) ~= equipment)
c.scene.monsters_complete = false
c:advance(1000)
assert(not last():find('"mobs":'))
c.scene.monsters_complete = true
local second = c:command("hunt")
c:advance(500)
assert(c:read("hunt.jsonl"):find('"end_reason":"superseded"'))
assert(last():find('"run":"' .. c.id .. ':2"') and last():find('"seq":1'))
c:write("config.conf", config .. "manage_metrics=0\n")
c:advance(1500)
local disabled = last()
c:advance(1200)
assert(disabled == last() and c:read("targets.json"):find('"request_id":"' .. second .. '"'))
c:write("config.conf", config)
c:wait(function() return last():find('"run":"' .. c.id .. ':3"') end)
assert(last():find('"seq":1') and last():find('"mobs":[]', 1, true))
