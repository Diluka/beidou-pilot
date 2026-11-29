package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local sustain_calls, equipment_calls, ap_calls, sp_calls = 0, 0, 0, 0
local sustain_block, equipment_block, equipment_status, ap_block, ap_status = false, false, nil, false, nil
package.loaded["lib.resident"] = nil
package.loaded["lib.sustain"] = {step = function()
    sustain_calls = sustain_calls + 1
    return sustain_block, sustain_block and "hp_potion" or nil, sustain_block
end}
package.loaded["lib.equipment"] = {step = function()
    equipment_calls = equipment_calls + 1
    return {status = equipment_status or (equipment_block and "claiming" or "idle"),
        block_dynamic = equipment_block}
end}
package.loaded["lib.ap_guard"] = {step = function()
    ap_calls = ap_calls + 1
    return {status = ap_status or (ap_block and "claiming" or "idle"), block_dynamic = ap_block,
        reason = ap_status and "ap_test_fault" or nil}
end}
package.loaded["lib.skill_allocator"] = {step = function()
    sp_calls = sp_calls + 1
    return {status = "idle", block_dynamic = false}
end}
local resident = require("lib.resident")

local ctx = {state = {bot = {config = {}}}, game = {}}
for tick = 0, 99 do
    resident.step(ctx, {now = tick / 20})
end
assert(sustain_calls == 25 and equipment_calls == 5 and ap_calls == 5 and sp_calls == 5,
    "resident modules must follow 0.2/1/1/1 second cadence")

sustain_calls, equipment_calls, ap_calls, sp_calls = 0, 0, 0, 0
sustain_block, equipment_block, ap_block = true, true, true
ctx = {state = {bot = {config = {}}}, game = {}}
local result = resident.step(ctx, {now = 0})
assert(result.block_dynamic and result.action_submitted and result.module == "sustain")
assert(sustain_calls == 1 and equipment_calls == 0 and ap_calls == 0 and sp_calls == 0,
    "sustain must have first priority")
result = resident.step(ctx, {now = 0.1})
assert(result.block_dynamic and sustain_calls == 1 and equipment_calls == 0,
    "cached sustain takeover must block")

sustain_block = false
result = resident.step(ctx, {now = 0.2})
assert(result.block_dynamic and result.module == "equipment")
assert(sustain_calls == 2 and equipment_calls == 1 and ap_calls == 0 and sp_calls == 0,
    "equipment must run before AP and SP")
result = resident.step(ctx, {now = 0.3})
assert(result.block_dynamic and equipment_calls == 1 and ap_calls == 0,
    "cached equipment takeover must block lower priorities")

equipment_block = false
result = resident.step(ctx, {now = 0.4})
assert(result.block_dynamic and result.module == "ap")
assert(equipment_calls == 2 and ap_calls == 1 and sp_calls == 0, "AP must run after equipment releases")
result = resident.step(ctx, {now = 0.5})
assert(result.block_dynamic and ap_calls == 1 and sp_calls == 0, "cached AP takeover must block SP")

ap_block = false
result = resident.step(ctx, {now = 0.6})
assert(not result.block_dynamic and ap_calls == 2 and sp_calls == 1,
    "SP resumes after higher priorities release")

sustain_calls, equipment_calls, ap_calls, sp_calls = 0, 0, 0, 0
equipment_status, ap_block, ap_status = "unknown", false, nil
ctx = {state = {bot = {config = {}}}, game = {}}
result = resident.step(ctx, {now = 0})
assert(not result.block_dynamic and result.module == "equipment" and result.status == "unknown")
assert(equipment_calls == 1 and ap_calls == 1 and sp_calls == 1,
    "an unresolved equip must not starve AP or SP checks")

sustain_calls, equipment_calls, ap_calls, sp_calls = 0, 0, 0, 0
equipment_status, ap_block, ap_status = nil, false, "unknown"
ctx = {state = {bot = {config = {}}}, game = {}}
result = resident.step(ctx, {now = 0})
assert(not result.block_dynamic and result.module == "ap" and result.status == "unknown")
assert(equipment_calls == 1 and ap_calls == 1 and sp_calls == 0,
    "AP unknown must be reported and stop lower resident work")

package.loaded["lib.resident"] = nil
package.loaded["lib.sustain"] = nil
package.loaded["lib.equipment"] = nil
package.loaded["lib.ap_guard"] = nil
package.loaded["lib.skill_allocator"] = nil
print("resident scheduler tests passed")
