local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
mock_native.delay_read(BOT_ROOT .. "/lib/agent/manager.lua")
c:start()
assert(c:session(c.id).tick.session_profile.initialization_us >= 300000)
c:advance(500)
local ids = {}
for _, name in ipairs({ "lib.agent.manager", "lib.agent.scheduler", "lib.movement.executor", "lib.combat.executor" }) do
    local s = assert(c:session(name), name .. " did not start")
    assert(not ids[s.id], "执行体必须各自拥有独立会话")
    ids[s.id] = true
    assert(s.module_root == BOT_ROOT and s.resumes >= 2, name .. " must run multiple ticks from the real package")
    assert(s.tick.session_profile.initialization_us >= 0 and s.budget_yields == 0)
    assert(s.tick.budget_instructions > 0 and s.tick.budget_ms == nil)
end
local phases = c:session(c.id).tick.session_profile.phases
for _, phase in ipairs({ "entry", "world", "poll", "terrain", "resident", "publish" }) do
    assert(phases[phase].samples > 0, phase .. " was not measured")
end
assert(c:read("state.json"):find('"management":":0"', 1, true))
local rejected = c:command("hunt")
c:advance(300)
assert(c:read("queue/rejected/" .. rejected) == "rejected=hunt_disabled\n")

-- 取消一个子会话，主控应发现它退出，并用新的 ID 恢复执行。
local old = c:session("lib.combat.executor").id
c:cancel(old)
c:advance(2000)
assert(c:session(old).status == "cancelled" and c:session(old).control_released)
assert(c:session("lib.combat.executor").id ~= old)
c:cancel()
c:advance(500)
assert(c:session(c.id).control_released and c:session(c.id).status == "cancelled")
for _, name in ipairs({ "lib.agent.scheduler", "lib.movement.executor", "lib.combat.executor" }) do
    assert(not c:session(name), name .. " 主控退出后不应继续运行")
end

-- 没有聊天接收者的空档不补投旧指令；新会话能收新消息。
local function stop(id)
    c.inbox = {
        { sender = "Alice", channel = "whisper", text = "#停止", bytes = 5, id = id, created_ms = os.time() * 1000 },
    }
    c:tick()
    assert(#c.inbox == 0)
end
stop("stale")
c:allow("whisper")
c:manage("chat", "rewards")
c:start()
c:advance(300)
assert(c:count("whisper") == 0)
stop("new")
assert(c:expect("whisper").text:find("停止请求已受理", 1, true))

-- 即使前任已为领奖保留收件箱，未指定交接来源的普通启动也不能接收空档指令。
c:wait(function() return c:read("reward.request") == c.id .. "\n" end, 3000)
assert(c:session(c.id).control_released)
stop("unclaimed")
c:start()
c:advance(300)
assert(c:count("whisper") == 1)
stop("fresh")
assert(c:expect("whisper", 2).text:find("停止请求已受理", 1, true))
