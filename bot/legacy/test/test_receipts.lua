package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T4.3 R2：邮箱回执出口契约。主控应用结果与 Intake 拒绝结果统一进入 receipts
-- outbox，由 io.publish 落盘；调用方不再直接改 state.pending_receipts。
local receipts = require("lib.receipts")

local context = {state = {}}
local first = {id = "one", _ok = true}
local second = {id = "two", _ok = false, _reason = "expired"}
assert(receipts.offer(context, first) == true)
assert(receipts.offer(context, second) == true)
assert(context.state.force_publish == true, "offering a receipt must request a publish")
assert(context.state.pending_receipts == nil, "the legacy queue must not be used")
local pending = receipts.pending(context)
assert(#pending == 2 and pending[1] == first and pending[2] == second)
pending[1] = nil
assert(#receipts.pending(context) == 2, "pending returns a copy")

local drained = receipts.drain(context)
assert(#drained == 2 and drained[1] == first and drained[2] == second)
assert(#receipts.pending(context) == 0 and context.state.receipt_outbox ~= nil)
assert(#receipts.drain(context) == 0, "draining an empty outbox is safe")

receipts.restore(context, {first})
assert(#receipts.pending(context) == 1 and receipts.pending(context)[1] == first)
assert(receipts.offer(context, "not-a-receipt") == false)
assert(receipts.offer({}, first) == false, "missing state must be rejected")

do
    local io_file = assert(io.open("bot/lib/io.lua", "r"))
    local io_source = io_file:read("*a")
    io_file:close()
    assert(io_source:find('require("lib.receipts")', 1, true) ~= nil,
        "io.publish must drain the receipts outbox")
    assert(io_source:find("pending_receipts", 1, true) == nil,
        "io.publish must not read the legacy receipt queue")
    local intake_file = assert(io.open("bot/legacy/lib/intake.lua", "r"))
    local intake_source = intake_file:read("*a")
    intake_file:close()
    assert(intake_source:find("receipts_out.offer", 1, true) ~= nil,
        "intake rejections must go through the receipts outbox")
end

print("receipts outbox contract: ok")
