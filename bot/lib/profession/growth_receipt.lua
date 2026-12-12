-- Write-ahead receipt for the profession manager and legacy workers. A submitted
-- Lua intent is not a game acknowledgement. Keep this file until live facts
-- confirm it, or the binding explicitly rejects it before staging.
local serialize = require("lib.serialize")
local M = {}

function M.load(path)
    local file, _, code = io.open(path, "r")
    if not file then
        if code == 2 then return nil end
        return nil, "growth_receipt_unavailable"
    end
    local text = file:read(4097)
    file:close()
    if not text or #text > 4096 then return nil, "growth_receipt_invalid" end
    local decode = load(text, "@growth-receipt", "t", {})
    if not decode then return nil, "growth_receipt_invalid" end
    local ok, receipt = pcall(decode)
    if not ok or type(receipt) ~= "table" then return nil, "growth_receipt_invalid" end
    return receipt
end

function M.record(path, receipt)
    local previous, reason = M.load(path)
    if reason then return false, reason end
    if previous then return false, "growth_receipt_pending" end
    local text = serialize(receipt)
    if not text or #text > 4096 then return false, "growth_receipt_invalid" end
    local temporary = path .. ".tmp"
    local file = io.open(temporary, "w")
    if not file then return false, "growth_receipt_open_failed" end
    local written = file:write(text)
    local closed = file:close()
    if not written or not closed then return false, "growth_receipt_write_failed" end
    if not os.rename(temporary, path) then return false, "growth_receipt_publish_failed" end
    return true
end

function M.clear(path)
    if not os.remove(path) then return false, "growth_receipt_clear_failed" end
    return true
end

local unstaged = {input_busy = true, unsupported = true, input_slot_protected = true, auto_ap_state_unavailable = true}

function M.rejected(reason)
    return unstaged[reason] == true
end

return M
