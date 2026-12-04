package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- workflow-input.conf 在每次 read 时从全局 io.open 读取，与主控一致；离线用例
-- 只在固定 root 下替换文件内容。
local ROOT = "/workflow-window-test"
local content, present = nil, false
local old_open = io.open
io.open = function(path, mode)
    if path ~= ROOT .. "/workflow-input.conf" then return old_open(path, mode) end
    if not present then return nil end
    local position = 0
    return {
        read = function(_, count)
            if position > 0 then return nil end
            position = position + 1
            return count and content:sub(1, count) or content
        end,
        close = function() end,
    }
end
package.loaded["legacy.lib.workflow_window"] = nil
local workflow_window = require("legacy.lib.workflow_window")

local TOKEN = "0123456789abcdef0123456789abcdef"
local INSTANCE = "instance-1"
local CONTROLLER = "00ff"
local CHARACTER = 12

local function read(text)
    content, present = text, text ~= nil
    return workflow_window.read(ROOT, INSTANCE, CONTROLLER, CHARACTER)
end

-- 默认身份字段；overrides 覆盖单个字段，suffix 只用于构造非法/版本 1 行。
local function fields(overrides)
    local value = {instance = INSTANCE, controller = CONTROLLER, character = tostring(CHARACTER), scene = "7",
        deadline = "1700000000"}
    for key, item in pairs(overrides or {}) do value[key] = item end
    return value
end

local function line_v1(kind, overrides)
    local value = fields(overrides)
    return "1 " .. kind .. " " .. TOKEN .. " " .. value.instance .. " " .. value.controller .. " "
        .. value.character .. " " .. value.scene .. " " .. value.deadline .. (value.suffix or "") .. "\n"
end

local function line_v2(kind, overrides)
    local value = fields(overrides)
    return "2 " .. kind .. " " .. TOKEN .. " " .. value.instance .. " " .. value.controller .. " "
        .. value.character .. " " .. value.scene .. " " .. value.deadline .. " " .. value.equipment .. "\n"
end

-- 1) 输入身份缺失或非法时不读文件：文件内容本身合法也不得返回窗口。
content, present = line_v1("quest", {}), true
assert(workflow_window.read(ROOT, nil, CONTROLLER, CHARACTER) == nil)
assert(workflow_window.read(ROOT, INSTANCE, nil, CHARACTER) == nil)
assert(workflow_window.read(ROOT, INSTANCE, CONTROLLER, nil) == nil)
assert(workflow_window.read(ROOT, INSTANCE, CONTROLLER, 0) == nil)
assert(workflow_window.read(ROOT, INSTANCE, CONTROLLER, -1) == nil)

-- 2) 文件缺失或为空。
content, present = nil, false
assert(workflow_window.read(ROOT, INSTANCE, CONTROLLER, CHARACTER) == nil)
assert(read("") == nil)

-- 3) 合法版本 1（quest 无后缀）与版本 2（supply 带装备引用）。
local window = read(line_v1("quest", {}))
assert(window and window.kind == "quest" and window.token == TOKEN)
assert(window.character_id == CHARACTER and window.scene_generation == 7 and window.expires_at == 1700000000)
assert(window.equipment_ref == nil)
assert(workflow_window.read(ROOT, INSTANCE, CONTROLLER, CHARACTER).kind == "quest", "read is repeatable")

window = read(line_v2("supply", {scene = "9", deadline = "1700000001", equipment = "eq1|purchased.01"}))
assert(window and window.kind == "supply" and window.equipment_ref == "eq1|purchased.01")
assert(window.scene_generation == 9 and window.expires_at == 1700000001)

window = read(line_v2("supply", {scene = "9", deadline = "1700000001", equipment = "eq1|opaque-01"}))
assert(window and window.equipment_ref == "eq1|opaque-01")
-- Lua 模式中的 | 是字面量，既有协议要求装备引用以 "eq1|" 开头。
assert(read(line_v2("supply", {scene = "9", deadline = "1700000001", equipment = "eq1"})) == nil)
assert(read(line_v2("supply", {scene = "9", deadline = "1700000001", equipment = "purchased.01"})) == nil)

-- 4) 版本、kind 与后缀边界：版本 1 不接受后缀，版本 2 只接受 supply 且必须带装备引用。
assert(read("3 quest " .. TOKEN .. " " .. INSTANCE .. " " .. CONTROLLER .. " 12 7 1700000000\n") == nil)
assert(read("0 quest " .. TOKEN .. " " .. INSTANCE .. " " .. CONTROLLER .. " 12 7 1700000000\n") == nil)
assert(read(line_v1("hunt", {})) == nil)
assert(read(line_v1("Supplies", {})) == nil)
assert(read(line_v1("quest", {suffix = " eq1"})) == nil)
assert(read(line_v1("quest", {suffix = " leftover"})) == nil)
assert(read(line_v2("quest", {scene = "9", deadline = "1700000001", equipment = "eq1|a"})) == nil)
assert(read(line_v2("supply", {scene = "9", deadline = "1700000001", equipment = ""})) == nil)
assert(read(line_v2("supply", {scene = "9", deadline = "1700000001", equipment = "eq1|a b"})) == nil)
assert(read(line_v2("supply", {scene = "9", deadline = "1700000001", equipment = "eq1|a"})) ~= nil,
    "a single space before the equipment reference is the only valid separator")

-- 5) token 长度、身份不匹配、场景/期限长度边界。
assert(read(line_v1("quest", {}):gsub(TOKEN, ("a"):rep(31))) == nil)
assert(read(line_v1("quest", {}):gsub(TOKEN, ("a"):rep(33))) == nil)
assert(read(line_v1("quest", {instance = "instance-2"})) == nil)
assert(read(line_v1("quest", {controller = "00fe"})) == nil)
assert(read(line_v1("quest", {character = "13"})) == nil)
assert(read(line_v1("quest", {scene = ("1"):rep(16)})) == nil)
assert(read(line_v1("quest", {deadline = ("1"):rep(13)})) == nil)

local accepted = read(line_v1("quest", {scene = ("1"):rep(15), deadline = ("1"):rep(12)}))
assert(accepted and accepted.scene_generation == 111111111111111 and accepted.expires_at == 111111111111,
    "15-digit scene and 12-digit deadline are the accepted upper bounds")

-- 6) 装备引用长度上限 240（含 eq1| 前缀）与文件长度上限 512 字节。
local long_ref = "eq1|" .. ("a"):rep(236)
window = read(line_v2("supply", {scene = "9", deadline = "1700000001", equipment = long_ref}))
assert(window and #window.equipment_ref == 240 and window.equipment_ref == long_ref)
assert(read(line_v2("supply", {scene = "9", deadline = "1700000001",
    equipment = "eq1|" .. ("a"):rep(237)})) == nil)

local long_instance, long_controller = ("b"):rep(300), ("a"):rep(153)
content = "1 quest " .. TOKEN .. " " .. long_instance .. " " .. long_controller .. " 12 7 1700000000\n"
present = true
assert(#content == 512)
window = workflow_window.read(ROOT, long_instance, long_controller, CHARACTER)
assert(window and window.scene_generation == 7, "a 512-byte workflow input is accepted")
content = "1 quest " .. TOKEN .. " " .. long_instance .. "b " .. long_controller .. " 12 7 1700000000\n"
present = true
assert(#content == 513)
assert(workflow_window.read(ROOT, long_instance .. "b", long_controller, CHARACTER) == nil)

-- 7) 结尾换行是协议的一部分：缺换行或换行后有残留都拒绝。
content = line_v1("quest", {}):sub(1, -2)
present = true
assert(workflow_window.read(ROOT, INSTANCE, CONTROLLER, CHARACTER) == nil)
content = line_v1("quest", {}) .. "trailing"
present = true
assert(workflow_window.read(ROOT, INSTANCE, CONTROLLER, CHARACTER) == nil)

-- 8) parked：只有带 handoff_id 且已经 arrived 的撤退才算停驻。
assert(workflow_window.parked(nil) == false)
assert(workflow_window.parked({}) == false)
assert(workflow_window.parked({status = "arrived"}) == false)
assert(workflow_window.parked({handoff_id = "session-1-91"}) == false)
assert(workflow_window.parked({handoff_id = "session-1-91", status = "sheltered"}) == false)
assert(workflow_window.parked({handoff_id = "session-1-91", status = "arrived"}) == true)

-- 9) select：已到达门禁由调用方传入，本函数只过滤 supply 装备窗口的字段、场景与过期。
local world = {scene_generation = 5}
local marker = {kind = "supply", token = TOKEN, equipment_ref = "eq1|purchased", scene_generation = 5,
    expires_at = 100}
assert(workflow_window.select(marker, world, {equipment = "side"}, 99) == marker,
    "unexpired matching equipment window is selected")
assert(workflow_window.select(marker, world, {}, 99) == marker, "empty growth sessions table is still present")
assert(workflow_window.select(marker, world, nil, 99) == nil, "growth sessions absence wins")
assert(workflow_window.select(nil, world, {}, 99) == nil)
assert(workflow_window.select(marker, world, {}, 100) == nil, "expiry boundary is not unexpired")
assert(workflow_window.select(marker, world, {}, 101) == nil)
assert(workflow_window.select({kind = "quest", scene_generation = 5, expires_at = 100}, world, {}, 99) == nil)
assert(workflow_window.select({kind = "supply", scene_generation = 5, expires_at = 100}, world, {}, 99) == nil,
    "supply window without equipment reference is not a growth workflow")
assert(workflow_window.select({kind = "supply", equipment_ref = "eq1|a", scene_generation = 4, expires_at = 100},
    world, {}, 99) == nil)

-- 10) workflow_facts：只输出非 nil 字段，字段集合与主控 controller_context 约定一致。
local function fact_keys(facts)
    local keys = {}
    for key, value in pairs(facts) do
        assert(value ~= nil, "workflow facts must not contain nil fields: " .. tostring(key))
        keys[#keys + 1] = key
    end
    table.sort(keys)
    return table.concat(keys, ",")
end

assert(fact_keys(workflow_window.workflow_facts({}, nil)) == "")
assert(fact_keys(workflow_window.workflow_facts(nil, nil)) == "")
assert(fact_keys(workflow_window.workflow_facts({}, {token = "lease"})) == "growth_supply_token")
assert(workflow_window.workflow_facts({}, {token = "lease"}).growth_supply_token == "lease")

local full_facts = workflow_window.workflow_facts({
    growth_workflow = {token = "lease", equipment_ref = "eq1|purchased", expires_at = 100, scene_generation = 5},
}, {token = "lease"})
assert(fact_keys(full_facts) == "growth_supply_token,growth_workflow_equipment_ref,"
    .. "growth_workflow_expires_at,growth_workflow_scene_generation,growth_workflow_token")
assert(full_facts.growth_supply_token == "lease" and full_facts.growth_workflow_token == "lease")
assert(full_facts.growth_workflow_equipment_ref == "eq1|purchased")
assert(full_facts.growth_workflow_expires_at == 100 and full_facts.growth_workflow_scene_generation == 5)

local partial = workflow_window.workflow_facts({growth_workflow = {token = "t2"}}, nil)
assert(fact_keys(partial) == "growth_workflow_token" and partial.growth_workflow_token == "t2")
assert(fact_keys(workflow_window.workflow_facts({growth_workflow = false}, {token = "lease"}))
    == "growth_supply_token")

-- 合并语义：主控把事实逐键写入 controller_context，缺省字段不覆盖已有键。
local context = {phase = "supply_hold", growth_blocked = 0}
for key, value in pairs(workflow_window.workflow_facts({}, nil)) do context[key] = value end
assert(context.phase == "supply_hold" and context.growth_blocked == 0)
for key, value in pairs(full_facts) do context[key] = value end
assert(context.phase == "supply_hold" and context.growth_supply_token == "lease"
    and context.growth_workflow_token == "lease")

-- 11) claim：bot.workflow_yield 的构造与合并顺序。
local behavior_sessions = {idle = "behavior-idle", navigate = "behavior-navigate",
    follow = "behavior-follow", hunt = "behavior-hunt"}
local growth_sessions = {equipment = "growth-equipment", ap = "growth-ap", sp = "growth-sp"}
local claim_marker = {kind = "supply", token = TOKEN, scene_generation = 5, expires_at = 200}
local claim = workflow_window.claim(claim_marker, CHARACTER, 5, "survival-session", behavior_sessions,
    growth_sessions, 100)
assert(claim.kind == "supply" and claim.token == TOKEN and claim.request_id == TOKEN)
assert(claim.character_id == CHARACTER and claim.scene_generation == 5 and claim.survival == "survival-session")
assert(claim.allow_input == true, "unexpired matching scene without equipment ref allows input")
assert(claim.idle == "behavior-idle" and claim.navigate == "behavior-navigate")
assert(claim.follow == "behavior-follow" and claim.hunt == "behavior-hunt")
assert(claim.equipment == "growth-equipment" and claim.ap == "growth-ap" and claim.sp == "growth-sp")
assert(claim_marker.equipment_ref == nil and claim_marker.kind == "supply")

local scoped = workflow_window.claim({kind = "supply", token = TOKEN, equipment_ref = "eq1|purchased",
    scene_generation = 5, expires_at = 200}, CHARACTER, 5, nil, behavior_sessions, nil, 100)
assert(scoped.allow_input == false, "an equipment reference never allows input")
assert(scoped.survival == nil and scoped.idle == "behavior-idle" and scoped.equipment == nil)

assert(workflow_window.claim({kind = "supply", token = TOKEN, scene_generation = 5, expires_at = 200},
    CHARACTER, 5, nil, {}, nil, 200).allow_input == false, "expiry boundary is not unexpired")
assert(workflow_window.claim({kind = "supply", token = TOKEN, scene_generation = 4, expires_at = 200},
    CHARACTER, 5, nil, {}, nil, 100).allow_input == false, "scene mismatch never allows input")
assert(workflow_window.claim({kind = "supply", token = TOKEN, scene_generation = 5, expires_at = 200},
    CHARACTER, 5, nil, {}, nil, 100).allow_input == true)

local overridden = workflow_window.claim(claim_marker, CHARACTER, 5, nil, behavior_sessions,
    {idle = "growth-idle"}, 100)
assert(overridden.idle == "growth-idle", "growth sessions override a same-named behavior session")

-- 12) main 接线：构造搬入模块，读取条件、写入、publish 与动作仍留在 main。
do
    local file = assert(io.open("bot/legacy/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find("workflow_window.parked(memory.supply_retreat)", 1, true) ~= nil)
    assert(source:find("workflow_window.select(marker, world, growth_sessions, os.time())", 1, true)
        ~= nil)
    assert(source:find("workflow_window.workflow_facts(memory, workflow_hold)", 1, true) ~= nil)
    assert(source:find("workflow_window.claim(marker, character.id, world.scene_generation", 1, true) ~= nil)
    assert(source:find("survival_session_id, behavior_sessions, growth_sessions, os.time())", 1, true) ~= nil,
        "main must pass the fact-derived session ids to the workflow claim")
    assert(source:find("workflow_hold = marker", 1, true) ~= nil)
    assert(source:find("memory.growth_workflow = supply_equipment", 1, true) ~= nil)
    assert(source:find("memory.growth_blocked = #commands > 0", 1, true) ~= nil)
    assert(source:find('"bot.workflow_yield"', 1, true) ~= nil)
    assert(source:find('"bot.controller_context"', 1, true) ~= nil)
    assert(source:find('marker.kind == "supply"', 1, true) == nil, "window selection must not stay inline")
    assert(source:find("marker.equipment_ref and marker.scene_generation", 1, true) == nil,
        "window selection must not stay inline")
end

print("workflow window tests passed")
