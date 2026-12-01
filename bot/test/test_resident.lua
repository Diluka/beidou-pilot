package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local sustain_calls, equipment_calls, ap_calls, sp_calls = 0, 0, 0, 0
local sustain_block, equipment_block, equipment_status, ap_block, ap_status = false, false, nil, false, nil
local sustain_reason = "hp_potion"
package.loaded["lib.resident"] = nil
package.loaded["lib.sustain"] = {step = function()
    sustain_calls = sustain_calls + 1
    return sustain_block, sustain_block and sustain_reason or nil, sustain_block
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

local slot, held = {}, {}
local game = {player = {status = function() return {slots = {item = slot}, held = held} end}}
local original_step = resident.step
resident.step = function(ctx, world)
    if world.character == nil then world.character = {hp = 1, max_hp = 1, mp = 1, max_mp = 1} end
    if world.inventory == nil then world.inventory = {} end
    return original_step(ctx, world)
end
local ctx = {state = {bot = {config = {}}}, game = game}
for tick = 0, 99 do
    resident.step(ctx, {now = tick / 20})
end
assert(sustain_calls == 25 and equipment_calls == 5 and ap_calls == 5 and sp_calls == 5,
    "resident modules must follow 0.2/1/1/1 second cadence")

sustain_calls, equipment_calls, ap_calls, sp_calls = 0, 0, 0, 0
sustain_block, equipment_block, ap_block = true, true, true
ctx = {state = {bot = {config = {}}}, game = game}
local result = resident.step(ctx, {now = 0})
assert(not result.block_dynamic and result.action_owned and result.module == "sustain")
assert(sustain_calls == 1 and equipment_calls == 0 and ap_calls == 0 and sp_calls == 0,
    "sustain must have first priority")
result = resident.step(ctx, {now = 0.1})
assert(not result.block_dynamic and sustain_calls == 1 and equipment_calls == 0,
    "cached potion permits dynamic work but gates transactions")

sustain_block = false
ctx = {state = {bot = {config = {}}}, game = game}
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
ctx = {state = {bot = {config = {}}}, game = game}
result = resident.step(ctx, {now = 0})
assert(not result.block_dynamic and result.module == "equipment" and result.status == "unknown")
assert(equipment_calls == 1 and ap_calls == 1 and sp_calls == 1,
    "an unresolved equip must not starve AP or SP checks")

sustain_calls, equipment_calls, ap_calls, sp_calls = 0, 0, 0, 0
equipment_status, ap_block, ap_status = nil, false, "unknown"
ctx = {state = {bot = {config = {}}}, game = game}
result = resident.step(ctx, {now = 0})
assert(not result.block_dynamic and result.module == "ap" and result.status == "unknown")
assert(equipment_calls == 1 and ap_calls == 1 and sp_calls == 0,
    "AP unknown must be reported and stop lower resident work")

-- A cleared draft still has an active use_item until the held state confirms release.
sustain_block, equipment_status, ap_status = false, nil, nil
ctx = {state = {bot = {config = {}}}, game = game}
equipment_calls, ap_calls, sp_calls = 0, 0, 0
slot.input_action = "use_item"
result = resident.step(ctx, {now = 0})
assert(not result.block_dynamic and equipment_calls == 0 and ap_calls == 0 and sp_calls == 0)
slot.input_action, held = nil, {"use_item"}
result = resident.step(ctx, {now = 0.1})
assert(not result.block_dynamic and equipment_calls == 0)
held = {}
result = resident.step(ctx, {now = 0.2})
assert(equipment_calls == 1 and ap_calls == 1 and sp_calls == 1)

game.player.status = function() return {slots = {}, held = {}} end
ctx = {state = {bot = {config = {}}}, game = game}
result = resident.step(ctx, {now = 0})
assert(result.block_dynamic and result.reason == "item_slot_unknown")
game.player.status = function() return {slots = {item = slot}, held = held} end
sustain_block, sustain_reason = true, "reviving"
result = original_step(ctx, {now = 0.1, character = {hp = 0}})
assert(result.block_dynamic and result.reason == "reviving")
sustain_reason = "observation_unavailable"
result = original_step(ctx, {now = 0.15, character = {}})
assert(result.block_dynamic and result.reason == "observation_unavailable")

-- The default CLI starts a distinct survival session. Resident keeps its own
-- observation and item-transaction gates but must not execute sustain again.
sustain_calls, equipment_calls, ap_calls, sp_calls = 0, 0, 0, 0
sustain_block, sustain_reason, equipment_status, ap_status = true, "hp_potion", nil, nil
ctx = {survival_session_id = "survival-1", state = {bot = {config = {}}}, game = game}
result = original_step(ctx, {now = 0, character = {hp = 1, max_hp = 1, mp = 1, max_mp = 1}, inventory = {}})
assert(sustain_calls == 0 and equipment_calls == 1 and ap_calls == 1 and sp_calls == 1,
    "split resident must not execute sustain")
assert(not result.block_dynamic)
result = original_step(ctx, {now = 0.2, character = {hp = nil, max_hp = 1, mp = 1, max_mp = 1}, inventory = {}})
assert(result.block_dynamic and result.module == "sustain" and result.reason == "observation_unavailable",
    "dynamic session must retain its own unsafe-observation gate")
assert(sustain_calls == 0, "unsafe split observation must not fall back to local sustain")
slot.input_action = "use_item"
equipment_calls, ap_calls, sp_calls = 0, 0, 0
ctx = {survival_session_id = "survival-1", state = {bot = {config = {}}}, game = game}
result = original_step(ctx, {now = 0.4, character = {hp = 1, max_hp = 1, mp = 1, max_mp = 1}, inventory = {}})
assert(not result.block_dynamic and equipment_calls == 0 and ap_calls == 0 and sp_calls == 0,
    "sidecar potion slot must make cultivation yield without blocking dynamic actions")
slot.input_action = nil

package.loaded["lib.resident"] = nil
package.loaded["lib.sustain"] = nil
package.loaded["lib.equipment"] = nil
package.loaded["lib.ap_guard"] = nil
package.loaded["lib.skill_allocator"] = nil
print("resident scheduler tests passed")
