local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")
local c = kpq.enter()
local old = kpq.page(c, "收集与飞侠首次转职所需最低敏捷（DEX）相同数量的通行证。")
c.character.x = -317
kpq.stock(c, 8)
local first = c:expect("party")
assert(first.text == "我还差 17 张证书（8/25）。")

-- 只取消副本，再取消整个主控；两次都通过工作台和运行时留下的进度恢复。
for i = 1, 2 do
    local previous = c.id
    if i == 1 then
        c:cancel(old)
    else
        c:cancel()
        c:advance(500)
        assert(c:session(previous).control_released and c:session(old).control_released)
        assert(c:start() ~= previous)
    end
    kpq.stock(c, 8 + i)
    assert(c:expect("party", i + 1).text:find("恢复组队任务", 1, true))
    local worker = c:session("lib.kpq.run")
    assert(c:session(old).control_released and worker.id ~= old and worker.id == c:read("kpq.session"))
    assert(worker.return_reason.goal == 25 and worker.return_reason.coupons == 8 + i)
    assert(c:count("npc_talk") == 1 and c:count("npc_reply") == 1)
    old = worker.id
end

-- 大步模拟慢帧，仍每半秒续订场景权限。报数沿用原来的三分钟期限。
while c.now < first.at + 179000 do
    c:tick(500)
end
assert(c:count("party") == 3)
assert(c:expect("party", 4, 1500).text == "我还差 15 张证书（10/25）。")
c:command("stop")
c:advance(500)
assert(c:read("kpq.session") == "" and c:session(old).control_released)
c:cancel()
c:advance(500)
c:start()
c:advance(1000)
assert(not c:session("lib.kpq.run") and c:count("npc_talk") == 1)
