package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local old_open = io.open
local plan_text, plan_exists = nil, false
io.open = function(path, mode)
    if path == "/plan-test/plan.conf" then
        if not plan_exists then return nil end
        return {read = function() return plan_text end, close = function() end}
    end
    return old_open(path, mode)
end
package.loaded["legacy.lib.supply_plan"] = nil
local supply_plan = require("legacy.lib.supply_plan")

local function read(text)
    plan_exists = text ~= nil
    plan_text = text
    return supply_plan.read("/plan-test")
end

local allowed_fields = {
    text = true, hunt_map = true, safe_map = true, safe_map_count = true,
    retreat_route = true, route = true,
}
local function check_fields(result)
    for field in pairs(result) do
        assert(allowed_fields[field], "unexpected supply plan field " .. tostring(field))
    end
end

-- 1) 文件缺失：按空文本处理，不使用任何键，路线回退到 root 下的默认文件。
do
    local result = read(nil)
    check_fields(result)
    assert(result.text == "", "missing plan.conf must read as empty text")
    assert(result.hunt_map == nil and result.safe_map == nil and result.safe_map_count == 0)
    assert(result.retreat_route == "/plan-test/route.retreat.json")
    assert(result.route == "/plan-test/route.json")
end

-- 2) 空文件与只有注释/空白行：无有效键，计数为零。
do
    local result = read("")
    assert(result.text == "" and result.hunt_map == nil and result.safe_map == nil)
    assert(result.safe_map_count == 0 and result.retreat_route == "/plan-test/route.retreat.json")

    local text = "# comment\n\n   \r\n   # spaced comment\n"
    result = read(text)
    assert(result.text == text, "text must be returned verbatim")
    assert(result.hunt_map == nil and result.safe_map == nil and result.safe_map_count == 0)
    assert(result.route == "/plan-test/route.json")
end

-- 3) 键正则与空白容忍：行首行尾空白、CRLF、无等号或注释前缀的行都不算键。
do
    local result = read(" hunt_map = 200 \r\nsafe_map=100\r\n#safe_map=7\r\n; hunt_map=9\r\n")
    assert(result.hunt_map == 200 and result.safe_map == 100)
    assert(result.safe_map_count == 1, "comments and unparsed lines must not count as safe_map")
    assert(result.text == " hunt_map = 200 \r\nsafe_map=100\r\n#safe_map=7\r\n; hunt_map=9\r\n")
end

-- 4) 非法值忽略；safe_map 先计数后校验，行内注释让值非法但仍计数。
do
    local result = read("hunt_map=abc\nhunt_map=+3\nhunt_map=3.0\nsafe_map=12x\nsafe_map=\nsafe_map=0\n")
    assert(result.hunt_map == nil, "strict ^%d+$ must reject non-digit values")
    assert(result.safe_map == 0, "a later valid safe_map must be accepted")
    assert(result.safe_map_count == 3, "invalid and empty safe_map lines still count")
end

-- 5) 同名键 last-wins；route/retreat_route 只接受非空值。
do
    local result = read("hunt_map=100\nhunt_map=200\nsafe_map=10\nsafe_map=20\n"
        .. "route=/first.json\nretreat_route=/r1.json\nroute=/second.json\nretreat_route=/r2.json\n")
    assert(result.hunt_map == 200 and result.safe_map == 20)
    assert(result.safe_map_count == 2)
    assert(result.route == "/second.json" and result.retreat_route == "/r2.json")
end

-- 6) 非法值不覆盖此前的有效值，计数仍包含非法行。
do
    local result = read("safe_map=7\nsafe_map=oops\nhunt_map=5\nhunt_map=nope\n")
    assert(result.safe_map == 7 and result.safe_map_count == 2)
    assert(result.hunt_map == 5)
end

-- 7) retreat_route/route 空值与缺失都回退到默认路径。
do
    local result = read("retreat_route=\nroute=   \n")
    assert(result.retreat_route == "/plan-test/route.retreat.json")
    assert(result.route == "/plan-test/route.json")

    result = read("retreat_route=/custom/retreat.json\nroute=/custom/route.json\n")
    assert(result.retreat_route == "/custom/retreat.json" and result.route == "/custom/route.json")
end

-- 8) 原文一致性：保留 CRLF、空行与结尾换行，供 memory.travel_plan 逐字比对。
do
    local text = "hunt_map=2\r\n\r\nsafe_map=3\n\n"
    local result = read(text)
    assert(result.text == text, "travel plan text must stay byte-identical")
end

-- 9) 默认路径按传入 root 生成，而不是固定 /work/bot。
do
    plan_exists, plan_text = true, ""
    local result = supply_plan.read("/other-root")
    assert(result.retreat_route == "/other-root/route.retreat.json")
    assert(result.route == "/other-root/route.json")
end

-- 10) io.open 在每次调用时从全局解析，不能被缓存为 upvalue。
do
    package.loaded["legacy.lib.supply_plan"] = nil
    io.open = function(path, mode)
        if path == "/plan-test/plan.conf" then
            return {read = function() return "hunt_map=1\n" end, close = function() end}
        end
        return old_open(path, mode)
    end
    local fresh = require("legacy.lib.supply_plan")
    io.open = function(path, mode)
        if path == "/plan-test/plan.conf" then
            return {read = function() return "hunt_map=2\n" end, close = function() end}
        end
        return old_open(path, mode)
    end
    assert(fresh.read("/plan-test").hunt_map == 2, "read must resolve global io.open at call time")
end

-- 11) 主控四处 plan.conf 解析已全部走本模块，不再内联解析。
do
    local file = assert(old_open("bot/legacy/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find('require("legacy.lib.supply_plan")', 1, true), "main must require lib.supply_plan")
    local _, reads = source:gsub("supply_plan%.read%(", "")
    assert(reads == 4, "main must read plan.conf through four supply_plan.read calls")
    assert(not source:find("/plan.conf", 1, true), "main must not parse plan.conf inline")
end

io.open = old_open
print("supply plan tests passed")
