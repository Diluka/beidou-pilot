package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local profession = require("lib.profession")
local receipt = require("lib.profession.growth_receipt")
local root = "tmp/bot-profession-test"
local config = root .. "/config.conf"
local ap_path, sp_path = root .. "/growth-ap.receipt.lua", root .. "/growth-sp.receipt.lua"
assert(os.execute("mkdir -p tmp/bot-profession-test"))
os.remove(config)
os.remove(ap_path)
os.remove(sp_path)

local function configure(text)
    local file = assert(io.open(config, "w"))
    assert(file:write(text))
    assert(file:close())
end

local character = {id = 37, job = 0, level = 1, hp = 50, ap = 5, sp = 1, strength = 10,
    dexterity = 4, intelligence = 4, luck = 4, skills_complete = true, skills = {}}
local world = {ready = true, now = 0, scene_generation = 1, character = character}
local calls, stops = {}, 0
local controller = {}
local ctx = {state = controller, game = {player = {
    stop = function(scope)
        assert(scope == "owned")
        stops = stops + 1
    end,
    auto_ap = function(...)
        assert(select("#", ...) == 0)
        assert(receipt.load(ap_path).ap == 5 and not receipt.load(sp_path))
        calls[#calls + 1] = "ap"
        return true
    end,
    skill_up = function(id)
        assert(receipt.load(sp_path).skill_id == id and not receipt.load(ap_path))
        calls[#calls + 1] = id
        return true
    end,
}}}

local function invalid(expected)
    local memory, reason = profession.new(root, character)
    assert(not memory and reason == expected, tostring(reason))
end
invalid("target_job_required")
configure("#target_job=112\n")
invalid("target_job_required")
for _, value in ipairs({"auto", "hero", "100", "110", "111", "113", "1112", "0112", "112.0", "112,122", "0x70"}) do
    configure("target_job=" .. value .. "\n")
    invalid("target_job_invalid")
end
for _, value in ipairs({"112", "122", "auto", ""}) do
    configure("target_job=" .. value .. "\ntarget_job=112\n")
    invalid("target_job_duplicate")
end
configure("target_job=112\n")
for _, job in ipairs({200, 120, 131, 122, 1000}) do
    character.job = job
    invalid("job_route_mismatch")
end

-- 十二条路线逐阶检查门槛；等级直接到 200 时也只允许实际职业的下一阶。
for _, jobs in ipairs({
    {100, 110, 111, 112}, {100, 120, 121, 122}, {100, 130, 131, 132},
    {200, 210, 211, 212}, {200, 220, 221, 222}, {200, 230, 231, 232},
    {300, 310, 311, 312}, {300, 320, 321, 322}, {400, 410, 411, 412},
    {400, 420, 421, 422}, {500, 510, 511, 512}, {500, 520, 521, 522},
}) do
    configure("target_job=" .. jobs[4] .. "\r\nresident_ap_enabled=0\nresident_sp_enabled=0\n")
    character.job = 0
    local memory = assert(profession.new(root, character))
    assert(memory.target_job == jobs[4])
    for stage, level in ipairs({jobs[1] == 200 and 8 or 10, 30, 70, 120}) do
        character.level = level - 1
        assert(not profession.due(memory, character) and not profession.wants(ctx, memory, world))
        character.level = level
        assert(profession.due(memory, character) == jobs[stage] and profession.wants(ctx, memory, world))
        assert(profession.step(ctx, memory, world, false).status == "idle")
        character.level = 200
        local result = profession.step(ctx, memory, world, true)
        assert(result.status == "advance" and result.job == jobs[stage])
        character.job = jobs[stage]
    end
    assert(not profession.due(memory, character) and not profession.wants(ctx, memory, world))
    assert(profession.step(ctx, memory, world, true).reason == "disabled")
end

-- 一转时按四转目标选择刀飞技能，先分配 AP，再逐点分配 SP。
configure("target_job=422\n")
character.job, character.level = 0, 9
local memory = assert(profession.new(root, character))
assert(not profession.wants(ctx, memory, world))
assert(profession.step(ctx, memory, world, true).reason == "awaiting_first_job")
character.level = 10
assert(profession.step(ctx, memory, world, true).job == 400)
character.job, character.level = 400, 20
character.skills = {[4001002] = 3, [4001003] = 1, [4000000] = 3, [4000001] = 8}
assert(profession.wants(ctx, memory, world))
assert(profession.step(ctx, memory, world, false).status == "idle")
assert(#calls == 0 and stops == 0)
assert(profession.step(ctx, memory, world, true).status == "claiming" and calls[1] == "ap")
character.ap = 0
assert(not profession.wants(ctx, memory, world))
assert(profession.step(ctx, memory, world, true).reason == "ap_confirmation_pending")
character.strength = 15
assert(profession.step(ctx, memory, world, false).reason == "ap_confirmed" and #calls == 1)
assert(profession.wants(ctx, memory, world))
assert(profession.step(ctx, memory, world, true).status == "claiming" and calls[2] == 4001334)
world.ready, character.sp, character.skills[4001334] = false, 0, 1
assert(profession.step(ctx, memory, world, false).block_dynamic and receipt.load(sp_path))
world.ready, character.sp, character.skills[4001334] = true, 1, nil
character.ap, character.level = 5, 30
assert(profession.due(memory, character) == 420 and not profession.wants(ctx, memory, world))
assert(profession.step(ctx, memory, world, true).reason == "skill_confirmation_pending")
world.now = 3
assert(profession.step(ctx, memory, world, true).status == "unknown" and #calls == 2)

-- 重启并禁用 SP 后也不能越过旧收据去转职或加 AP；错角色、技能增量异常不算确认。
configure("target_job=422\nresident_sp_enabled=0\n")
world.scene_generation, world.now = 2, 0
character.id, character.skills[4001334], character.sp = 38, 1, 0
memory = assert(profession.new(root, character))
assert(profession.step(ctx, memory, world, true).status == "unknown" and receipt.load(sp_path))
character.id, character.skills[4001334] = 37, 2
memory = assert(profession.new(root, character))
assert(not profession.wants(ctx, memory, world))
assert(profession.step(ctx, memory, world, true).status == "unknown" and #calls == 2)
character.skills[4001334] = 1
assert(profession.step(ctx, memory, world, false).reason == "skill_confirmed" and not receipt.load(sp_path))
assert(profession.wants(ctx, memory, world) and profession.step(ctx, memory, world, true).job == 420)
character.job = 410
assert(not profession.wants(ctx, memory, world))
assert(profession.step(ctx, memory, world, true).reason == "job_route_mismatch")

-- AP 也要跨重启等待原始点数全部落实；没有可加点数时不打断动态任务。
character.job = 420
assert(profession.step(ctx, memory, world, true).status == "claiming" and calls[3] == "ap")
configure("target_job=422\nresident_ap_enabled=0\n")
memory = assert(profession.new(root, character))
character.ap, character.strength = 0, 19
assert(not profession.wants(ctx, memory, world))
assert(profession.step(ctx, memory, world, true).status == "unknown" and receipt.load(ap_path))
character.strength = 20
assert(profession.step(ctx, memory, world, false).reason == "ap_confirmed" and not receipt.load(ap_path))
character.ap = 5
assert(not profession.wants(ctx, memory, world) and profession.step(ctx, memory, world, true).reason == "sp_empty")
character.sp, character.skills_complete = 1, false
assert(not profession.wants(ctx, memory, world) and #calls == 3)
assert(ctx.state == controller and not controller.ap_guard and not controller.skill_allocator)
assert(not controller.growth_receipt_path)

-- 有剩余 SP 但本阶段预算用尽，也不应要求主控停手。
character.job, character.level, character.skills_complete = 400, 10, true
character.skills = {[4001002] = 1}
assert(not profession.wants(ctx, memory, world))
assert(profession.step(ctx, memory, world, true).reason == "route_budget_exhausted" and #calls == 3)

-- SP 单独启用；关停时不需要保留路线，但仍须核对加点回执，后续不能续投。
configure("target_job=422\nmanage_advance=0\nmanage_ap=0\nmanage_sp=1\n")
character.level = 20
character.skills = {[4001002] = 3, [4001003] = 1, [4000000] = 3, [4000001] = 8}
memory = assert(profession.new(root, character))
assert(profession.wants(ctx, memory, world))
assert(profession.step(ctx, memory, world, true).status == "claiming" and calls[4] == 4001334)
configure("manage_advance=0\nmanage_ap=0\nmanage_sp=0\n")
profession.refresh(memory)
assert(profession.step(ctx, memory, world, true).reason == "skill_confirmation_pending")
character.sp, character.skills[4001334] = 0, 1
assert(profession.step(ctx, memory, world, true).reason == "skill_confirmed" and not receipt.load(sp_path))
character.sp = 2
assert(not profession.wants(ctx, memory, world) and profession.step(ctx, memory, world, true).status == "disabled")
assert(#calls == 4)

-- 原生槽明确拒绝时撤回凭证；不确定是否派发时保留凭证，直到实读核实，不重放。
configure("manage_advance=0\nmanage_ap=1\nmanage_sp=0\n")
profession.refresh(memory)
local rejection = "input_busy"
ctx.game.player.auto_ap = function()
    assert(receipt.load(ap_path).ap == 5)
    calls[#calls + 1] = "ap"
    return false, rejection
end
local refused = profession.step(ctx, memory, world, true)
assert(refused.status == "fault" and refused.reason == rejection and not receipt.load(ap_path))
rejection = nil
assert(profession.step(ctx, memory, world, true).status == "unknown" and receipt.load(ap_path))
assert(not profession.wants(ctx, memory, world))
assert(profession.step(ctx, memory, world, true).status == "unknown" and #calls == 6)
character.ap, character.strength = 0, character.strength + 5
assert(profession.step(ctx, memory, world, true).reason == "ap_confirmed" and not receipt.load(ap_path))

configure("target_job=422\nmanage_advance=0\nmanage_ap=0\nmanage_sp=1\n")
profession.refresh(memory)
ctx.game.player.skill_up = function(id)
    assert(receipt.load(sp_path).skill_id == id)
    return false, "input_slot_protected"
end
refused = profession.step(ctx, memory, world, true)
assert(refused.status == "fault" and refused.reason == "input_slot_protected" and not receipt.load(sp_path))

local broken = assert(io.open(sp_path, "w"))
assert(broken:write("return {{"))
assert(broken:close())
invalid("growth_receipt_invalid")
assert(os.remove(sp_path))
assert(os.remove(config))
print("profession tests passed")
