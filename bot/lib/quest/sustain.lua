local config = require("lib.config")
local io_module = require("lib.io")
local management = require("lib.quest.management")
local M = {}

function M.step(ctx, world)
    local character = world.character
    local player = ctx.game.player
    if not character or character.hp == nil then
        player.use_item(nil)
        return true, "observation_unavailable"
    end
    local state = ctx.state
    state.sustain = state.sustain or {}
    local memory = state.sustain
    if character.hp <= 0 then
        if memory.potion then player.use_item(nil) end
        memory.potion = nil
        return true, "character_dead"
    end

    if character.max_hp == nil or character.max_hp <= 0 or character.mp == nil
        or character.max_mp == nil or character.max_mp <= 0 or not world.inventory then
        local accepted = player.use_item(nil)
        return true, "observation_unavailable", accepted == true
    end

    if not memory.config then
        local values = config.read_values(config.root(ctx)) or {}
        memory.config = {
            hp_item = tonumber(values.hp_item) or 0, mp_item = tonumber(values.mp_item) or 0,
            pot_hp = tonumber(values.pot_hp), pot_mp = tonumber(values.pot_mp),
        }
    end
    local hp, mp = character.hp / character.max_hp * 100, character.mp / character.max_mp * 100
    local hp_floor, mp_floor = memory.config.pot_hp or 60, memory.config.pot_mp or 30
    if hp < hp_floor then memory.need_hp = true elseif hp > hp_floor + 5 or hp == 100 then memory.need_hp = false end
    if mp < mp_floor then memory.need_mp = true elseif mp > mp_floor + 5 or mp == 100 then memory.need_mp = false end
    local kind = memory.need_hp and "hp" or memory.need_mp and "mp"
    if memory.potion and memory.potion ~= kind then
        player.use_item(nil)
        memory.potion = nil
    end
    if kind then
        local id = memory.config[kind .. "_item"]
        local root = config.root(ctx)
        if not config.enabled(root, "potions") or not management.item_enabled(root, id) then
            if memory.potion then player.use_item(nil) end
            memory.potion = nil
            return false, "management_disabled"
        end
        for _, item in ipairs(world.inventory) do
            if id > 0 and id <= 2147483647 and id % 1 == 0 and item.item_id == id
                and type(item.quantity) == "number" and item.quantity > 0 then
                memory.potion = kind
                local accepted, reason = player.use_item(id)
                return true, accepted and kind .. "_potion" or reason or kind .. "_potion_rejected",
                    accepted == true
            end
        end
        player.use_item(nil)
        memory.potion = nil
        -- 无药时返回给任务步骤决定是否避险；
        -- 事件按 30 秒限频，避免每 tick 刷屏。
        local now = world.now or 0
        if not memory.no_potion_at or now - memory.no_potion_at >= 30 then
            memory.no_potion_at = now
            io_module.event(ctx, "sustain/no_potion", {reason = "no_potion", kind = kind, item_id = id,
                session_id = ctx.tick and ctx.tick.script_id})
        end
        return false, nil
    end
    return false, nil
end

return M
