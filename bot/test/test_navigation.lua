package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local route = require("lib.navigation.route")

local function portal(from, to)
    return {from = from, to = to, portal = "east00", portal_at = {{-120, 45}}}
end

local function scroll(from, to)
    return {from = from, to = to, item_id = 2030000, verified = true}
end

local function step(plan, observation, status, kind)
    local result = route.step(plan, observation)
    assert(result.status == status, "expected " .. status .. ", got " .. result.status)
    if kind then assert(result.leg.kind == kind) end
    return result
end

-- 同图到达只承诺地图。缺资料、断链、反向和无坐标都不能当作可达。
local same = assert(route.plan(1, 1))
assert(same.cost == 0 and #same.legs == 0)
step(same, {}, "unknown")
step(same, {map_id = 1}, "arrived")
local unknown, reason = route.plan(nil, 1)
assert(not unknown and reason == "map_unknown")
local ordinary = {routes = {{portal(1, 2), portal(2, 3), portal(3, 4)}}}
local reverse, unavailable = route.plan(4, 1, ordinary)
assert(not reverse and unavailable == "no_route")
assert(not route.plan(1, 4, {routes = {{portal(1, 2), portal(3, 4)}}}))
assert(not route.plan(1, 4, {routes = {{{from = 1, to = 4, portal = "east"}}}}))
local crossing = {routes = {{portal(1, 2), portal(2, 3)}, {portal(5, 2), portal(2, 4)}}}
assert(route.plan(1, 4, crossing).cost == 2)
assert(not route.plan(1, 5, crossing))

local walk = assert(route.plan(1, 4, ordinary))
assert(walk.cost == 3 and walk.mesos == 0 and walk.scroll_count == 0)
local first = step(walk, {map_id = 1}, "action", "portal").leg
assert(first.from == 1 and first.to == 2 and first.portal == "east00" and first.portal_at[1][1] == -120)
step(walk, {map_id = 1}, "waiting")
step(walk, {map_id = 2}, "action", "portal")
step(walk, {map_id = 3}, "action", "portal")
step(walk, {map_id = 4}, "arrived")
assert(not ordinary.routes[1][1].kind, "must not modify injected route")
local skipped = assert(route.plan(1, 4, ordinary))
step(skipped, {map_id = 1}, "action", "portal")
assert(step(skipped, {map_id = 3}, "replan", "portal").reason == "unexpected_destination")
assert(route.plan(3, 4, ordinary).cost == 1)

-- 在原生路线的中段换乘，拒绝旧专用卷、未经确认的落点及侵占保有量的方案。
local options = {
    routes = ordinary.routes, scroll_count = 11,
    scrolls = {
        {from = 1, to = 4, item_id = 2030004, verified = true},
        {from = 1, to = 4, item_id = 2030000},
        scroll(2, 4),
    },
}
local mixed = assert(route.plan(1, 4, options))
assert(mixed.cost == 2 and mixed.scroll_count == 1)
step(mixed, {map_id = 1}, "action", "portal")
step(mixed, {map_id = 2}, "unknown")
local use = step(mixed, {map_id = 2, scroll_count = 11}, "action", "scroll").leg
assert(use.item_id == 2030000 and use.from == 2 and use.to == 4)
step(mixed, {map_id = 2, scroll_count = 10}, "waiting")
step(mixed, {map_id = 4, transaction = "unknown"}, "unknown")
step(mixed, {map_id = 4}, "waiting")
step(mixed, {map_id = 4, transaction = "confirmed", scroll_count = 10}, "arrived")
options.scroll_count = 10
assert(route.plan(1, 4, options).cost == 3)
options.scroll_count = nil
assert(route.plan(1, 4, options).cost == 3)

-- 同程优先回城卷；不能为了先回城绕行。省卷抵达换乘点才可能走完全程。
local chain = {
    routes = {{portal(1, 2), portal(2, 3)}}, scrolls = {scroll(1, 3), scroll(3, 4)}, scroll_count = 11,
}
local limited = assert(route.plan(1, 4, chain))
assert(limited.cost == 3 and limited.legs[1].kind == "portal" and limited.scroll_count == 1)
chain.scroll_count = 12
local two = assert(route.plan(1, 4, chain))
assert(two.cost == 2 and two.scroll_count == 2)
step(two, {map_id = 1, scroll_count = 12}, "action", "scroll")
step(two, {map_id = 3, transaction = "confirmed", scroll_count = 11}, "action", "scroll")
step(two, {map_id = 4}, "waiting")
step(two, {map_id = 4, transaction = "confirmed"}, "arrived")
local stale = assert(route.plan(1, 4, chain))
assert(step(stale, {map_id = 1, scroll_count = 11}, "replan").reason == "scroll_reserve")
chain.routes = {{portal(1, 4)}}
assert(route.plan(1, 4, chain).legs[1].kind == "portal")
chain.scrolls = {scroll(1, 4)}
assert(route.plan(1, 4, chain).legs[1].kind == "scroll")

-- #792：传送本身计一段。只有缩短全程、能交接且余额足够时才使用；同程选低价。
local quick = {
    routes = ordinary.routes, mesos = 500,
    teleports = {
        {map_id = 2, price = 10, category = "town", remaining = {portal(2, 3), portal(3, 4)}},
        {map_id = 7, price = 500, category = "town", remaining = {portal(7, 4)}},
        {map_id = 8, price = 300, category = "leveling", remaining = {portal(8, 4)}},
        {map_id = 9, price = 1, category = "boss", remaining = {portal(9, 4)}},
        {map_id = 5, price = 1, category = "town", remaining = {portal(6, 4)}},
    },
}
assert(route.plan(1, 4, quick).cost == 3)
quick.teleport_ready = true
local paid = assert(route.plan(1, 4, quick))
assert(paid.cost == 2 and paid.mesos == 300 and paid.legs[1].to == 8)
step(paid, {map_id = 1, mesos = 500}, "action", "teleport")
step(paid, {map_id = 8}, "waiting")
step(paid, {transaction = "confirmed"}, "unknown")
step(paid, {map_id = 8}, "action", "portal")
step(paid, {map_id = 4}, "arrived")
local poor = assert(route.plan(1, 4, quick))
assert(step(poor, {map_id = 1, mesos = 299}, "replan").reason == "insufficient_mesos")
quick.mesos = 299
assert(route.plan(1, 4, quick).legs[1].kind == "portal")
quick.scrolls, quick.scroll_count = {scroll(2, 4)}, 11
assert(route.plan(1, 4, quick).legs[1].kind == "portal", "no paid tie with a portal + scroll")
quick.routes = nil
local combined = assert(route.plan(1, 4, quick))
assert(combined.cost == 2 and combined.mesos == 10 and combined.legs[2].kind == "scroll")

-- 交易未明先停；明确错图或失败才交回规划器。已取消的旧计划不会因迟到回执复活。
quick.teleports = {{map_id = 4, price = 10, category = "activity", remaining = {}}}
local wrong = assert(route.plan(1, 4, quick))
step(wrong, {map_id = 1, mesos = 10}, "action", "teleport")
step(wrong, {map_id = 7, transaction = "unknown"}, "unknown")
local invalid = step(wrong, {map_id = 7, transaction = "confirmed"}, "replan", "teleport")
assert(invalid.reason == "unexpected_destination" and invalid.leg.to == 4)
step(wrong, {map_id = 1, mesos = 10}, "replan")
local rejected = assert(route.plan(1, 4, quick))
step(rejected, {map_id = 1, mesos = 10}, "action", "teleport")
step(rejected, {transaction = "failed", reason = "not_available"}, "unknown")
assert(step(rejected, {map_id = 1}, "replan").reason == "not_available")
local cancelled = assert(route.plan(1, 4, chain))
step(cancelled, {map_id = 1, scroll_count = 12}, "action", "scroll")
step(cancelled, {cancelled = true}, "cancelled")
step(cancelled, {map_id = 4, transaction = "confirmed"}, "cancelled")

print("navigation route tests passed")
