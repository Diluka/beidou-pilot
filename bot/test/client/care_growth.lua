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

-- 同图死亡时，旧加点不能占着事务槽阻止复活；撤槽不代表可以再加一次。
for _, action in ipairs({ "skill_up", "auto_ap" }) do
    local c = Client.new()
    local actor = c.character
    actor.job, actor.level, actor.str, actor.dex, actor.int, actor.luk = 400, 20, 10, 4, 4, 4
    local ap = action == "auto_ap"
    local path = ap and "growth-ap.receipt.lua" or "growth-sp.receipt.lua"
    c:write("management.state", "target_job=422\nmanage_ap=1\nmanage_sp=1\nmanage_revive=1\n")
    c:start()
    c:advance(500)
    c:allow(action, "revive")
    actor.ap, actor.sp = ap and 5 or 0, ap and 0 or 1
    local first = c:expect(action)
    if ap then c:dispatch(first) end
    actor.hp = 0
    local revive = c:expect("revive")
    assert(revive.token and c:read(path) and c:expect("release").token == first.token)
    c:dispatch(revive)
    actor.hp = 50
    c:advance(3200)
    assert(c:count(action) == 1 and c:count("revive") == 1 and c:read(path))
end

-- 入口拒绝和受理后的派发前拒绝均不应锁死转职；无回执或已派发则继续保留凭证。
for _, action in ipairs({ "skill_up", "auto_ap" }) do
    for _, outcome in ipairs({ "missing", "sent", "denied", "rejected", "recover", "revoked" }) do
        local c = Client.new()
        local actor = c.character
        actor.job, actor.level, actor.str, actor.dex, actor.int, actor.luk = 400, 20, 10, 4, 4, 4
        local ap = action == "auto_ap"
        local path = ap and "growth-ap.receipt.lua" or "growth-sp.receipt.lua"
        local reason = ap and "auto_ap_state_unavailable" or "skill_up_gate_closed"
        c:write("management.state", "target_job=422\nmanage_ap=1\nmanage_sp=1\nmanage_advance=1\n")
        c:start()
        c:advance(500)
        c:allow(action)
        if outcome == "denied" then c.deny[action] = ap and reason or "skill_up_state_unavailable" end
        actor.ap, actor.sp = ap and 5 or 0, ap and 0 or 1
        local first = c:expect(action)
        assert(c:read(path))
        if outcome == "denied" then
            assert(first.denied and not first.token)
        elseif outcome == "sent" then
            c:dispatch(first)
            c:advance(300)
            c:reject(first, reason) -- 后续反馈不能覆盖已经观察到的派发。
        elseif outcome ~= "missing" then
            c:reject(first, reason)
        end
        if outcome == "revoked" then
            c:manage()
            c:advance(3200)
            assert(not c:read(path) and c:count(action) == 1 and not c:read("advance.request"))
            c:write("management.state", "target_job=422\nmanage_advance=1\n")
        end
        if outcome == "recover" then
            c:advance(1000)
            assert(not c:read(path) and c:count(action) == 1)
            local retry = c:expect(action, 2)
            assert(retry.token and retry.token ~= first.token and c:read(path))
            c:dispatch(retry)
            if ap then
                actor.ap, actor.str = 0, 15
            else
                actor.sp, actor.skills[("%d"):format(retry.skill_id)] = 0, { level = 1 }
            end
        end
        actor.level = 30
        c:tick(3300)
        c:advance(1000)
        assert(c:count(action) == (outcome == "recover" and 2 or 1))
        if outcome == "missing" or outcome == "sent" then
            assert(c:read(path) and not c:read("advance.request"))
        else
            assert(not c:read(path) and c:read("advance.request") == c.id .. "\n", action .. ":" .. outcome)
        end
    end
end

-- 加点已派发后换图，仍按属性或技能实际增量确认，不把场景代次当结果。
for _, action in ipairs({ "skill_up", "auto_ap" }) do
    local c = Client.new()
    local actor = c.character
    actor.job, actor.level, actor.str, actor.dex, actor.int, actor.luk = 400, 20, 10, 4, 4, 4
    local ap = action == "auto_ap"
    local path = ap and "growth-ap.receipt.lua" or "growth-sp.receipt.lua"
    c:write("management.state", "target_job=422\nmanage_ap=1\nmanage_sp=1\n")
    c:start()
    c:advance(500)
    c:allow(action)
    actor.ap, actor.sp = ap and 5 or 0, ap and 0 or 1
    local first = c:expect(action)
    c:dispatch(first)
    c:enter(c.world.map_id, 20, 100)
    if ap then
        actor.ap, actor.str = 0, 15
    else
        actor.sp, actor.skills[("%d"):format(first.skill_id)] = 0, { level = 1 }
    end
    c:advance(1000)
    assert(not c:read(path), action .. " 换图后应按实际增量确认")
end

-- 同拍有两类加点和福利时只提交 AP。未决期间不交接；超时只挡住成长，不饿死签到。
do
    local c = Client.new()
    local actor = c.character
    actor.job, actor.level, actor.str, actor.dex, actor.int, actor.luk = 400, 20, 10, 4, 4, 4
    c:write("management.state", "target_job=422\nmanage_ap=1\nmanage_sp=1\nmanage_rewards=1\n")
    c:start()
    c:advance(300)
    c:allow("auto_ap")
    actor.ap, actor.sp = 5, 1
    c:tick(3000)
    c:dispatch(c:expect("auto_ap"))
    c:advance(1200)
    assert(not c:read("reward.request") and c:session("lib.agent.scheduler"))
    assert(c:read("state.json"):find('"reward":"daily"', 1, true))
    c:wait(function() return c:read("reward.request") == c.id .. "\n" end)
    assert(c:count("auto_ap") == 1 and c:read("growth-ap.receipt.lua") and not c:read("growth-sp.receipt.lua"))
end

-- 野图转职获选后才借用调度器避险。到期的福利不得在移动和复核落点期间交接。
do
    local c = Client.new()
    local nav = c.terrain.navigation
    nav.platforms = {
        { index = 1, left = 0, right = 300, segments = { 0, 300, 100, 100 }, open_left = true, open_right = true },
        { index = 2, left = 100, right = 200, segments = { 100, 200, 40, 40 }, open_left = true, open_right = true },
    }
    nav.ropes, nav.walls = {}, {}
    nav.candidates = { walk = {}, step = {}, drop = {}, jumpup = { 1, 2, 150, 150, 60 }, rope = {} }
    c.terrain.monster_spawns = { { x = 20, y = 100 } }
    c:write("management.state", "target_job=112\nmanage_advance=1\nmanage_refuge=1\nmanage_rewards=1\n")
    c:start()
    c:advance(300)
    c.character.level = 30
    c:allow("move", "jump")
    c:tick(3000)
    assert(c:expect("move").keys[1] == "right")
    c.character.x = 150
    c:dispatch(c:expect("jump"))
    c.character.on_ground, c.character.y = false, 60
    c:advance(120)
    assert(not c:read("advance.request") and not c:read("reward.request"))
    c.character.on_ground, c.character.y = true, 40
    c:wait(function() return c:read("advance.request") == c.id .. "\n" end)
    assert(not c:read("reward.request") and #c.held == 0)
end

-- 同是一转飞侠，刀飞不能加投掷射程。旧版已花的点计入一转，先补满隐身再给集中术。
for _, case in ipairs({
    { target = 412, attack = 0, stealth = 1, range = 0, focus = 3, next = 4000001 },
    { target = 422, attack = 0, stealth = 1, range = 0, focus = 3, next = 4001334 },
    { target = 422, attack = 20, stealth = 19, range = 8, focus = 3, next = 4001003 },
    { target = 422, attack = 20, stealth = 20, range = 0, focus = 17, next = 4000000 },
    { target = 422, attack = 20, stealth = 20, range = 8, focus = 10, next = 4200000 },
}) do
    local c = Client.new()
    local actor = c.character
    actor.job, actor.level = case.stealth == 20 and 420 or 400, case.stealth == 20 and 30 or 29
    actor.skills = {
        ["4001002"] = { level = 3 },
        ["4001003"] = { level = case.stealth },
        ["4001334"] = { level = case.attack },
        ["4000000"] = { level = case.focus },
        ["4000001"] = { level = case.range },
    }
    c:write("management.state", "manage_sp=1\ntarget_job=" .. case.target .. "\n")
    c:start()
    c:allow("skill_up")
    actor.sp = 1
    local skill = c:expect("skill_up")
    assert(skill.skill_id == case.next, ("路线 %d 错选了 %d"):format(case.target, skill.skill_id))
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

-- 结果不明、未对应本次请求的拒绝不能重放；游戏明确拒绝条件时等升级。
c:write("advance.rejected", "session=unrelated\n")
c:start({ advance_resume = { session = c.id, status = "unknown" } })
c:advance(1000)
assert(c:read("state.json"):find("advance_unconfirmed") and c:read("advance.request") ~= c.id .. "\n")
actor.job, actor.level = 420, 70
assert(advance_request().job == 421)
c:write("advance.rejected", "session=" .. c.id .. "\nreason=requirements_not_met\n")
c:start()
c:advance(1000)
assert(c:read("state.json"):find('"status":"rejected"') and c:read("advance.request") ~= c.id .. "\n")
actor.level = 71
assert(advance_request().job == 421)

-- 新客户端遇到旧版只有会话号的拒绝，按当前职业和路线重新判断，不带回旧目标或等待升级。
c = Client.new()
c.character.job, c.character.level, c.character.magic_origin_is_caster = 200, 29, true
c.character.skills = {
    ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } },
}
c:write("management.state", "target_job=222\nmanage_advance=1\nmanage_hunt=1\n")
c.scene.monsters_complete = false
c:start()
c:advance(300)
local hunt = c:command("hunt", { skill_id = 2001005 })
c:advance(500)
assert(c:read("queue/done/" .. hunt) == "ok\n")
c.character.level, c.scene.monsters_complete = 30, true
local old = advance_request()
assert(old.job == 220 and old.active_request.request_id == hunt)
c:write("advance.rejected", "session=" .. old.session .. "\n")
c:write("management.state", "target_job=232\nmanage_advance=1\nmanage_hunt=1\n")
c:start()
local fresh = advance_request()
assert(fresh.job == 230 and fresh.level == 30 and fresh.session ~= old.session and not fresh.active_request)
c.character.job = 230
c:start()
c:advance(1000)
assert(not c:read("growth-advance.receipt.lua") and c:session(c.id).status == "running")
