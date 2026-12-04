package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
package.loaded["legacy.lib.skill_allocator"] = nil
local allocator = require("legacy.lib.skill_allocator")
local data = require("legacy.skill_templates")

local function stage_skills(template, completed_stage, visible_stage)
    local skills, targets = {}, {}
    for stage = 1, visible_stage do
        for _, goal in ipairs(template.stages[stage].goals) do
            local id = goal[1]
            targets[id] = math.max(targets[id] or 0, stage <= completed_stage and goal[2] or 0)
        end
    end
    for id, level in pairs(targets) do
        skills[tostring(id)] = {level = level, master_level = 40}
    end
    return skills
end

local function context(template_id)
    local calls = {}
    return {
        state = {bot = {config = {skill_template = template_id or "auto"}}},
        game = {player = {
            stop = function() end,
            skill_up = function(id)
                calls[#calls + 1] = id
                return true, "skill_up_requested"
            end,
        }},
    }, calls
end

local hero = data.templates.hero
local ctx, calls = context()
local world = {ready = true, now = 0, scene_generation = 1, character = {
    id = 1, job = 100, level = 10, sp = 0, skills_complete = true,
    skills = {},
}}
assert(not allocator.wants(ctx, world))
world.character.sp = nil
assert(not allocator.wants(ctx, world))
world.character.sp = 1
assert(allocator.wants(ctx, world) and ctx.state.skill_allocator == nil and #calls == 0)
ctx.state.skill_allocator = {pending = {}}
assert(not allocator.wants(ctx, world))
ctx.state.skill_allocator = {unknown = {}}
assert(not allocator.wants(ctx, world))
ctx.state.skill_allocator = nil
local receipt = require("legacy.lib.growth_receipt")
local old_load = receipt.load
ctx.state.growth_receipt_path = "ignored"
receipt.load = function() return {} end
assert(not allocator.wants(ctx, world))
receipt.load = old_load
ctx.state.growth_receipt_path = nil
world.character.sp = 0
local result = allocator.step(ctx, world)
assert(not result.block_dynamic and result.reason == "sp_empty" and #calls == 0, "SP=0 must not submit")

world.character.sp = 1
result = allocator.step(ctx, world)
assert(result.block_dynamic and result.action_owned and calls[1] == 1001004,
    "allocator must submit one point from route head")
world.now, world.character.skills_complete = 0.1, false
ctx.state.bot.config.skill_template = "invalid-during-pending"
result = allocator.step(ctx, world)
assert(result.block_dynamic and result.reason == "skill_confirmation_pending" and #calls == 1,
    "incomplete observation must retain the consumed point fence")
world.now, world.character.skills_complete = 0.2, true
ctx.state.bot.config.skill_template = "auto"
result = allocator.step(ctx, world)
assert(result.block_dynamic and #calls == 1, "pending point must be observed before another request")
world.character.skills["1001004"] = {level = 1, master_level = 20}
world.character.level = 11
world.character.sp = 3 -- 同期升级奖励SP，不能破坏目标技能+1的确认。
world.now = 0.4
result = allocator.step(ctx, world)
assert(not result.block_dynamic and result.reason == "skill_confirmed" and #calls == 1)

-- 到达转职等级但 job 尚未变化时，旧阶段即使有缺口也必须停等。
for _, boundary in ipairs({
    {level = 30, job = 100, template = "hero"},
    {level = 70, job = 110, template = "hero"},
    {level = 120, job = 111, template = "hero"},
}) do
    ctx, calls = context(boundary.template)
    world = {ready = true, now = 0, scene_generation = 20, character = {
        id = 1, job = boundary.job, level = boundary.level, sp = 10, skills_complete = true, skills = {},
    }}
    result = allocator.step(ctx, world)
    assert(result.reason == "awaiting_job_advancement" and #calls == 0,
        "advancement boundary must stop the old stage before target selection")
end

-- 转职后按实际 job 切换到下一阶段；已完成低阶目标不会重复提交。
ctx, calls = context("hero")
world = {ready = true, now = 0, scene_generation = 2, character = {
    id = 1, job = 111, level = 70, sp = 1, skills_complete = true,
    skills = stage_skills(hero, 2, 3),
}}
result = allocator.step(ctx, world)
assert(result.block_dynamic and calls[1] == 1111002, "third job must start its own stage route")

-- 30级二转只有1点本阶容量；表外斧系投入也必须占用本阶累计上限。
ctx, calls = context("hero")
local skills = stage_skills(hero, 1, 2)
skills["1101005"] = {level = 1, master_level = 20}
world = {ready = true, now = 0, scene_generation = 3, character = {
    id = 1, job = 110, level = 30, sp = 10, skills_complete = true, skills = skills,
}}
result = allocator.step(ctx, world)
assert(not result.block_dynamic and #calls == 0 and result.reason == "route_budget_exhausted",
    "stage cumulative cap must stop higher-stage overspend")

-- unknown 只观察，不重发同一点。
ctx, calls = context()
world = {ready = true, now = 0, scene_generation = 4, character = {
    id = 1, job = 100, level = 10, sp = 1, skills_complete = true,
    skills = stage_skills(hero, 0, 1),
}}
allocator.step(ctx, world)
world.now, world.character.level, world.character.sp = 0.5, 11, 4
result = allocator.step(ctx, world)
assert(result.block_dynamic and result.status == "waiting" and #calls == 1,
    "SP awarded while pending must not be mistaken for a failed point")
world.now = 2.1
result = allocator.step(ctx, world)
assert(not result.block_dynamic and result.status == "unknown" and #calls == 1)
world.now = 5
result = allocator.step(ctx, world)
assert(result.status == "unknown" and #calls == 1, "unknown request must not be resent")

-- 原生仍有未决 fence 时立即进入 unknown，不伪造一个新请求的确认窗口。
ctx, calls = context()
ctx.game.player.skill_up = function(id)
    calls[#calls + 1] = id
    return false, "skill_up_confirmation_pending"
end
world = {ready = true, now = 0, scene_generation = 7, character = {
    id = 1, job = 100, level = 10, sp = 1, skills_complete = true,
    skills = stage_skills(hero, 0, 1),
}}
result = allocator.step(ctx, world)
assert(result.status == "unknown" and not result.block_dynamic and #calls == 1)
world.now = 3
result = allocator.step(ctx, world)
assert(result.status == "unknown" and #calls == 1, "native pending fence must not be resubmitted")

-- 请求期间转职或换图会进入 unknown；不会把旧点当作新职业请求重发。
ctx, calls = context("hero")
world = {ready = true, now = 0, scene_generation = 8, character = {
    id = 1, job = 100, level = 29, sp = 1, skills_complete = true,
    skills = stage_skills(hero, 0, 1),
}}
allocator.step(ctx, world)
world.now, world.scene_generation, world.character.job = 0.2, 9, 110
result = allocator.step(ctx, world)
assert(result.status == "unknown" and #calls == 1, "context change must fence the consumed point")
world.now = 3
result = allocator.step(ctx, world)
assert(result.status == "unknown" and #calls == 1)

-- 四转未登记和当前 master 上限不足的技能跳过，继续寻找可加目标。
ctx, calls = context("hero")
skills = stage_skills(hero, 3, 4)
skills["1121008"] = nil
skills["1120003"] = {level = 0, master_level = 0}
skills["1121006"] = {level = 0, master_level = 10}
world = {ready = true, now = 0, scene_generation = 5, character = {
    id = 1, job = 112, level = 120, sp = 3, skills_complete = true, skills = skills,
}}
result = allocator.step(ctx, world)
assert(result.block_dynamic and calls[1] == 1121006,
    "fourth-job missing/capped goals must defer without blocking later learned goals")

-- 飞侠与海盗一转主攻不同，auto 模式安全停等；显式模板才动作。
local night_lord = data.templates["night-lord"]
ctx, calls = context()
world = {ready = true, now = 0, scene_generation = 6, character = {
    id = 1, job = 400, level = 10, sp = 1, skills_complete = true, skills = {},
}}
result = allocator.step(ctx, world)
assert(result.reason == "skill_route_required" and #calls == 0)
ctx, calls = context("night-lord")
world.character.skills = stage_skills(night_lord, 0, 1)
result = allocator.step(ctx, world)
assert(result.block_dynamic and calls[1] == 4001002)

world.character.skills_complete = false
ctx, calls = context("night-lord")
result = allocator.step(ctx, world)
assert(result.reason == "skills_incomplete" and #calls == 0)
print("skill allocator tests passed")
