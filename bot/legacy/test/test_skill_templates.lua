package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local data = require("legacy.skill_templates")

local count = 0
for id, template in pairs(data.templates) do
    count = count + 1
    assert(template.id == id and #template.jobs == 4 and #template.stages == 4)
    local levels = {}
    for stage_index, stage in ipairs(template.stages) do
        local spent = 0
        for _, goal in ipairs(stage.goals) do
            local skill_id, target = goal[1], goal[2]
            assert(type(skill_id) == "number" and skill_id > 0 and skill_id % 1 == 0)
            assert(type(target) == "number" and target > 0 and target % 1 == 0)
            local current = levels[skill_id] or 0
            assert(target >= current, id .. " has a decreasing goal for " .. skill_id)
            spent = spent + target - current
            levels[skill_id] = target
        end
        assert(spent == stage.budget,
            string.format("%s stage %d budget mismatch: %d ~= %d", id, stage_index, spent, stage.budget))
    end
end
assert(count == 12)
assert(data.templates.hero.weapon == "sword")
assert(data.templates.paladin.weapon == "sword")
assert(data.templates["dark-knight"].weapon == "spear")
assert(data.templates.bowmaster.weapon == "bow" and data.templates.marksman.weapon == "crossbow")
assert(data.templates["night-lord"].weapon == "claw" and data.templates.shadower.weapon == "dagger")
assert(data.templates.buccaneer.weapon == "knuckle" and data.templates.corsair.weapon == "gun")
assert(data.first_job_defaults[100] and data.first_job_defaults[200] and data.first_job_defaults[300])
assert(data.first_job_defaults[400] == nil and data.first_job_defaults[500] == nil)
local job_count = 0
for job in pairs(data.adventurer_jobs) do
    job_count = job_count + 1
    assert(job >= 100 and job <= 522)
end
assert(job_count == 41 and data.adventurer_jobs[400] and data.adventurer_jobs[500])
assert(not data.adventurer_jobs[0] and not data.adventurer_jobs[1000])
print("skill template tests passed")
