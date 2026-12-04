-- @tick.gear 3
-- @tick.budget_ms 250
-- @tick.overrun skip
-- 手动 script start 绝对路径时，确保能按包根 require lib.*。
local function ensure_package_path()
    local source = debug.getinfo(1, "S").source
    local root = type(source) == "string" and source:match("^@(.-)/[^/]+$") or nil
    if root and root ~= "" and not package.path:find(root .. "/?.lua;", 1, true) then
        package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path
    end
end
ensure_package_path()

--
-- combat 执行体会话（#816 契约入口）：只写 skill 槽；目标区域/模式/目标来自
-- directive，Goal 只表示一场战斗会话；不移动、不用物品。状态/终态通过共享事实和事件汇报。
local protocol = require("lib.agent.protocol")
local combat_executor = require("lib.combat.executor")
local world_module = require("lib.world")
local hunt_range = require("lib.hunt_range")
local defaults = require("defaults")
local config_module = require("lib.config")
local io_module = require("lib.io")

local BOT_ROOT = "/work/bot"

local function effective_config()
    local settings = {}
    for key, value in pairs(defaults) do settings[key] = value end
    for key, raw in pairs(config_module.read_values(BOT_ROOT) or {}) do
        local default = defaults[key]
        if default ~= nil then
            if type(default) == "string" then
                settings[key] = raw
            elseif type(default) == "number" then
                local parsed = tonumber(raw)
                if parsed ~= nil then settings[key] = parsed end
            end
        end
    end
    return settings
end

local function env_of(context)
    return {
        now = tonumber(context.tick and context.tick.time) or 0,
        script_id = context.tick and context.tick.script_id,
        player = context.game.player,
        config = effective_config,
        observe = function() return world_module.observe(context) end,
        character = function() return context.game.character end,
        facing = function()
            local facing = context.game.world and context.game.world.facing
            return type(facing) == "string" and facing:lower() or nil
        end,
        inventory = function() return context.game.inventory end,
        attack_terrain = function() return context.game.attack_terrain end,
        resolve = function(config, character, inventory)
            local ok, result, reason = pcall(hunt_range.resolve, config, character, inventory)
            if not ok then return nil, tostring(result) end
            return result, reason
        end,
        aim = function(shot, stance, mob, facing, attack_terrain, scene)
            return hunt_range.aim(shot, stance, mob, facing, attack_terrain, scene, nil)
        end,
        read = function(topic) return context.shared.read(topic) end,
        publish = function(topic, value, ttl_ms)
            if not protocol.flat(value) then return false, "invalid_value" end
            return context.shared.publish(topic, value, ttl_ms, "role")
        end,
        event = function(topic, value, options)
            if not protocol.flat(value) then return false, "invalid_value" end
            local ok, seq = context.events.publish(topic, value, options)
            if ok then io_module.event(context, "agent/" .. topic:gsub("%.", "/"), value) end
            return ok, seq
        end,
    }
end

function main(context)
    if type(context.shared) ~= "table" or type(context.events) ~= "table" or type(context.game) ~= "table" then
        context.state.combat_unavailable = "shared_events_or_game_unavailable"
        return "done"
    end
    local state = context.state
    state.combat = state.combat or {}
    local env = env_of(context)
    local ok, reason = combat_executor.step(state.combat, env)
    if not ok then
        context.state.combat_error = tostring(reason)
        context.events.publish("agent.error", {scope = "combat", reason = tostring(reason)}, {
            level = "urgent",
            ttl_ms = 2000,
        })
        return "done"
    end
    return true
end
