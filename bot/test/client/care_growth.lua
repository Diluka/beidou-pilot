local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
-- 错误职业目标不能反复终止主控；授权修正后同一会话继续工作。
do
    local invalid = Client.new()
    invalid.character.job = 200
    invalid:write("management.state", "manage_advance=1\ntarget_job=112\n")
    invalid:start()
    invalid:advance(1200)
    assert(invalid:read("state.json"):find("job_route_mismatch", 1, true))
    assert(not invalid:read("advance.request"))
    invalid:manage()
    local stop = invalid:command("stop")
    invalid:advance(1200)
    assert(invalid:read("queue/done/" .. stop) == "ok\n" and invalid:session(invalid.id).status == "running")
    assert(not invalid:read("state.json"):find("job_route_mismatch", 1, true))
end
do
    local damaged = Client.new()
    damaged:write("growth-sp.receipt.lua", "return {{")
    damaged:start()
    damaged:advance(1200)
    assert(damaged:session(damaged.id).status == "running")
    assert(damaged:read("state.json"):find("growth_receipt_invalid", 1, true))
    assert(damaged:read("growth-sp.receipt.lua") == "return {{")
end

local c = Client.new()
local ap, sp = "growth-ap.receipt.lua", "growth-sp.receipt.lua"
local function advance_request()
    c:wait(function() return c:read("advance.request") == c.id .. "\n" end)
    return assert(load(assert(c:read("growth-advance.receipt.lua")), "advance", "t", {}))()
end

local actor = c.character
actor.job, actor.level, actor.str, actor.dex, actor.int, actor.luk = 400, 20, 10, 4, 4, 4
actor.skills = {
    ["4001002"] = { level = 3 },
    ["4001003"] = { level = 1 },
    ["4000000"] = { level = 3 },
    ["4000001"] = { level = 8 },
}
c:write("management.state", "target_job=422\nmanage_ap=1\nmanage_sp=1\nmanage_advance=1\n")
c:start()
c:advance(500)
local workers = {}
for _, name in ipairs({ "lib.agent.scheduler", "lib.movement.executor", "lib.combat.executor" }) do
    workers[name] = assert(c:session(name)).id
end
-- 刀飞路线先加 AP。仅剩余点数减少、属性增量不足时，不能清凭证或继续投 SP。
c:allow("auto_ap", "skill_up")
actor.ap, actor.sp = 5, 1
c:dispatch(c:expect("auto_ap"))
actor.ap, actor.str = 0, 14
c:advance(500)
assert(c:read(ap) and not c:read(sp) and c:count("skill_up") == 0)
actor.str = 15
local skill = c:expect("skill_up")
assert(skill.skill_id == 4001334 and not c:read(ap) and c:read(sp))
c:dispatch(skill)
actor.level, actor.ap = 30, 5
c:advance(3000)
assert(c:read(sp) and not c:read("advance.request") and c:count("auto_ap") == 1 and c:count("skill_up") == 1)
for name, id in pairs(workers) do
    assert(c:session(name).id == id)
end
-- 超时后撤销加点权限，仍须核对技能实增恰好一级，才可交出转职控制权。
c:write("management.state", "target_job=422\nmanage_advance=1\n")
actor.sp, actor.skills["4001334"] = 0, { level = 2 }
c:advance(500)
assert(c:read(sp) and not c:read("advance.request"))
actor.skills["4001334"].level = 1
local request = advance_request()
assert(not c:read(sp) and request.before == 400 and request.job == 420 and request.session == c.id)
for _, id in pairs(workers) do
    assert(c:session(id).control_released)
end

-- 结果未知不能靠超时解锁。游戏明确提示条件不足才等升级。
c:write("advance.rejected", "session=other\n")
c:start({ advance_resume = { session = c.id, status = "unknown" } })
c:tick(60000)
c:advance(1000)
assert(c:read("state.json"):find("advance_unconfirmed") and c:read("advance.request") ~= c.id .. "\n")
actor.job, actor.level = 420, 70
assert(advance_request().job == 421)
c:write("advance.rejected", "session=" .. c.id .. "\nreason=requirements_not_met\n")
c:start()
c:tick(60000)
c:advance(1000)
assert(c:read("state.json"):find('"status":"rejected"') and c:read("advance.request") ~= c.id .. "\n")
actor.level = 71
assert(advance_request().job == 421)

-- 同级的旧版拒绝也能恢复。重新启动不能重置原有冷却，过期后仍以当前开关和职业路线为准。
c = Client.new()
c.character.job, c.character.level = 200, 30
c:write("management.state", "target_job=222\nmanage_advance=1\n")
c:start()
local first = advance_request()
assert(first.before == 200 and first.job == 220)
c:write("advance.rejected", "session=" .. first.session .. "\n")
c:start()
c:tick(25000)
c:advance(500)
assert(c:read("advance.request") == first.session .. "\n")
c:manage()
c:tick(6000)
c:advance(500)
assert(c:read("advance.request") == first.session .. "\n")
c:write("management.state", "target_job=232\nmanage_advance=1\n")
local next_try = advance_request()
assert(next_try.job == 230 and next_try.level == 30 and next_try.session ~= first.session)

-- 翻页一度消失，当前等级不变。只有确认原窗已关，才重新交接；成功后不再试同一职业。
c:write("advance.rejected", "session=" .. c.id .. "\nreason=not_submitted\n")
c:start({ advance_resume = { session = c.id, status = "rejected", reason = "dialog_closed" } })
c:advance(1200)
assert(c:read("state.json"):find("advance_retry_wait"))
c.dialog.dialog_open = true
c:tick(31000)
c:advance(500)
assert(c:read("advance.request") == next_try.session .. "\n")
c.dialog.dialog_open = false
assert(advance_request().job == 230)
c.character.job = 230
c:start({ advance_resume = { session = c.id, status = "changed" } })
c:advance(1000)
assert(not c:read("growth-advance.receipt.lua") and c:session(c.id).status == "running")

-- 从狩猎交接时遇到翻页中断，退让期间应继续攻击；新停止指令不能被后续同级重试覆盖。
c = Client.new()
c.character.job, c.character.level, c.character.magic_origin_is_caster = 200, 29, true
c.character.skills = {
    ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } },
}
c:write("management.state", "target_job=222\nmanage_advance=1\nmanage_hunt=1\n")
c.scene.monsters_complete = false
c:start()
c:advance(300)
local hunt = c:command("hunt", { hp_floor = 0.4, skill_id = 2001005 })
c:advance(500)
assert(c:read("queue/done/" .. hunt) == "ok\n")
c.character.level, c.scene.monsters_complete = 30, true
local interrupted = advance_request()
assert(interrupted.active_request.request_id == hunt and interrupted.job == 220)
c:write("advance.rejected", "session=" .. interrupted.session .. "\nreason=not_submitted\n")
c.world.facing = "Right"
c.scene.monsters = {
    {
        object_id = 1,
        template_id = 100100,
        x = 60,
        y = 100,
        active = true,
        can_fly = false,
        attack_rect = { left = 48, right = 72, top = 70, bottom = 100 },
    },
}
c:allow("skill")
c:start({ advance_resume = { session = interrupted.session, status = "rejected", reason = "dialog_closed" } })
assert(c:expect("skill").skill_id == 2001005)
local stop = c:command("stop")
c:wait(function() return c:read("queue/done/" .. stop) end)
c.scene.monsters = {}
c:tick(31000)
local retried = advance_request()
assert(retried.job == 220 and retried.level == 30 and not retried.active_request)
