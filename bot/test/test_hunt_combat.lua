local actions = dofile("bot/test/fixtures/weapon.lua")
local skills = require("lib.combat.skills")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.platforms = {
    {index = 1, left = -500, right = 980, segments = {-500, 980, 100, 100}},
    {index = 2, left = -500, right = 980, segments = {-500, 980, 60, 60}},
}
local function mob(id, x, y)
    y = y or 100
    return {object_id = id, x = x, y = y, hp_percent = 100, active = true,
        attack_rect = {left = x - 16, right = x + 16, top = y - 30, bottom = y}}
end

local techniques = require("lib.combat.tactics")
local session = {}
assert(not techniques(session, 200) and not techniques(session, 420))
assert(techniques(session, 300).contact)
local archery = techniques(session, 312)
for _, job in ipairs({320, 321, 322}) do assert(techniques(session, job) == archery) end
assert(techniques(session, 400).can_start and not techniques(session, 100))

local actor = {x = 0, y = 100, job = 212, mp = 200, magic_origin_is_caster = true, skills_complete = true,
    skills = {["2001005"] = {level = 20, resource = {mpCon = 20, mad = 40, attackCount = 2}}}}
local space = require("lib.combat.space")
local clear = space.room({mobs={mob(2, 70),mob(3, 85)}}, nav.platforms[1],
    assert(skills.choose(actor, nil, 2001005)), mob(4,350), 0)
assert(not clear(78,100,12) and not clear(150,100,12) and clear(30,100,12))

local function typed(id, x, template, y)
    local target = mob(id, x, y)
    target.template_id = template
    return target
end
-- 当前朝向能打两只主攻，另一边虽有一只主攻和更多杂怪，不能牺牲主攻覆盖数。
local melee = {job=100, mp=100, hp=100, max_hp=100,
    attack_profile={weapon_id=1322005, family="mace", action_set=1, actions=actions.mace},
    skills={[1001005]={level=1,resource={damage=72,hpCon=8,mpCon=6,mobCount=6}}}}
local swing = assert(skills.loadout(melee,{status="ok",checksums_valid=true,equipped={{slot=-11,item_id=1322005}}},
    {area_skill_id=1001005})).area
local primary = {typed(1,46,100101),typed(2,62,100101),typed(3,-49,100101)}
local extra = {typed(4,-58,100100),typed(5,-60,100100),typed(6,-67,100100)}
local focus, total, direction = space.coverage(swing,primary,actor,"left",extra)
assert(direction == "right" and total == 2 and focus.object_id == 1)
