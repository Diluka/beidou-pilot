local M = {}

function M.new()
    return {slots = {}}
end

function M.run(scheduler, name, now, interval, active_interval, step)
    local slot = scheduler.slots[name]
    if not slot then
        slot = {}
        scheduler.slots[name] = slot
    end

    if slot.next_run_at ~= nil and now + 1e-9 < slot.next_run_at then
        return slot.disposition or {status = "idle", block_dynamic = false}, false
    end

    slot.disposition = step() or {status = "idle", block_dynamic = false}
    slot.next_run_at = now + (slot.disposition.block_dynamic and active_interval or interval)
    return slot.disposition, true
end

return M
