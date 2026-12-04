package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T5-A 公开配置契约：bot/defaults.lua 的键集合 === 角色 config.conf 合法键集合。
-- 锁定三件事：
-- 1) 两份文档的默认值表与 defaults.lua 逐项一致（bot/README.md、docs/PHASE1.md）；
-- 2) 当前代码读取但此前未登记的隐藏键已登记，登记值与 reader 缺省语义等价；
-- 3) state.new 仍只合并 defaults 键：未知键忽略、数字/字符串覆盖语义不变。

local defaults = require("defaults")
local state_module = require("legacy.lib.state")

local function read_text(path)
    local file = assert(io.open(path, "r"), "missing contract document: " .. path)
    local text = file:read("*a")
    file:close()
    return assert(text)
end

local function escape_pattern(text)
    return (text:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

-- 解析文档中的两列默认值表：| `key` | `value` |；字符串值必须带双引号。
local function parse_documented_defaults(path, heading)
    local lines = {}
    for line in (read_text(path) .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
    local heading_pattern = "^" .. escape_pattern(heading) .. "%s*$"
    local heading_index
    for index, line in ipairs(lines) do
        if line:match(heading_pattern) then heading_index = index; break end
    end
    assert(heading_index, "missing heading '" .. heading .. "' in " .. path)
    local rows, started = {}, false
    for index = heading_index + 1, #lines do
        local line = lines[index]
        if line:match("^|") then
            started = true
            local cells = {}
            for cell in line:gmatch("([^|]+)") do cells[#cells + 1] = cell end
            local key = cells[1] and cells[1]:match("`([%w_]+)`")
            local raw = cells[2] and cells[2]:match("`([^`]*)`")
            if key and raw then
                local quoted = raw:match('^"(.*)"$')
                local value = quoted ~= nil and quoted or tonumber(raw)
                assert(value ~= nil, path .. ": unsupported default value '" .. raw .. "' for " .. key)
                assert(rows[key] == nil, path .. ": duplicate default key " .. key)
                rows[key] = value
            end
        elseif started then
            break
        end
    end
    return rows
end

local function assert_defaults_table(label, path, heading)
    local documented = parse_documented_defaults(path, heading)
    local registered = 0
    for key, value in pairs(defaults) do
        registered = registered + 1
        assert(documented[key] ~= nil, label .. " must document registered default key " .. key)
        assert(documented[key] == value,
            string.format("%s documents %s=%s, defaults.lua has %s", label, key,
                tostring(documented[key]), tostring(value)))
    end
    local documented_count = 0
    for key in pairs(documented) do
        documented_count = documented_count + 1
        assert(defaults[key] ~= nil, label .. " documents unregistered key " .. key)
    end
    assert(registered == documented_count, label .. " table and bot/defaults.lua key sets differ")
    return documented
end

local readme_defaults = assert_defaults_table("bot/README.md", "bot/README.md", "## 默认值")
local phase1_defaults = assert_defaults_table("docs/PHASE1.md", "docs/PHASE1.md", "### 6.3 Config keys")
for key, value in pairs(readme_defaults) do
    assert(phase1_defaults[key] == value, "README and PHASE1 disagree on default " .. key)
end

-- 隐藏键：代码直接读 config.conf 或经 bot.config 读取、此前未登记进 defaults.lua 的键。
-- mode 描述 reader 的缺省判定：
--   zero_disabled    value ~= "0" 时启用（缺省启用）
--   one_enabled      只有 value == "1" 启用（缺省关闭）
--   nonzero_enabled  只有显式非 nil 且非 0 才启用（缺省关闭）
--   unconfigured     nil/空串/0 都表示未配置
local hidden_keys = {
    action_proxy = {default = 1, mode = "zero_disabled", enabled = true},
    survival_arbiter = {default = 1, mode = "zero_disabled", enabled = true},
    behavior_arbiter = {default = 1, mode = "zero_disabled", enabled = true},
    growth_arbiter = {default = 1, mode = "zero_disabled", enabled = true},
    external_intake = {default = 1, mode = "zero_disabled", enabled = true},
    domain_channel = {default = 0, mode = "one_enabled", enabled = false},
    memory_enabled = {default = 0, mode = "nonzero_enabled", enabled = false},
    owner_name = {default = "", mode = "unconfigured"},
    owner_character_id = {default = 0, mode = "unconfigured"},
}
local function reader_effective(mode, value)
    if mode == "zero_disabled" then return value ~= 0 end
    if mode == "one_enabled" then return value == 1 end
    if mode == "nonzero_enabled" then return value ~= 0 end
    return nil
end
for key, spec in pairs(hidden_keys) do
    assert(defaults[key] == spec.default,
        string.format("hidden key %s must be registered as %s, got %s", key, tostring(spec.default),
            tostring(defaults[key])))
    if spec.mode ~= "unconfigured" then
        assert(reader_effective(spec.mode, defaults[key]) == spec.enabled,
            "registered default for " .. key .. " must match reader default semantics")
    end
end
-- owner 键的缺省登记值必须落在 reader 的“未配置”判定内。
assert(defaults.owner_name == nil or defaults.owner_name == "", "owner_name default must mean unconfigured")
assert(defaults.owner_character_id == nil or defaults.owner_character_id <= 0,
    "owner_character_id default must mean unconfigured")

-- state.new 的合并语义：只合并 defaults 键；数字默认 tonumber 覆盖，字符串默认原样保留。
local test_root = "tmp/bot-config-contract-test"
os.execute("rm -rf " .. test_root .. " && mkdir -p " .. test_root)
local previous_root = state_module.bot_root
state_module.bot_root = test_root

local plain = state_module.new()
for key, value in pairs(defaults) do
    assert(plain.config[key] == value, "state.new must expose registered default " .. key)
end
for key in pairs(hidden_keys) do
    assert(plain.config[key] ~= nil, "state.new must expose hidden key " .. key)
end

local config_file = assert(io.open(test_root .. "/config.conf", "w"))
config_file:write(table.concat({
    "unknown_switch=1",
    "unknown_text=random",
    "attack_range=130",
    "follow_distance=not_a_number",
    "attack_mode=ranged",
    "owner_name=Alice",
    "owner_character_id=123",
    "action_proxy=0",
    "domain_channel=1",
}, "\n") .. "\n")
config_file:close()

local overridden = state_module.new()
assert(overridden.config.unknown_switch == nil, "unknown config.conf keys must be ignored")
assert(overridden.config.unknown_text == nil, "unknown config.conf keys must be ignored")
assert(overridden.config.attack_range == 130, "number defaults must accept numeric overrides")
assert(overridden.config.follow_distance == defaults.follow_distance,
    "unparsable number overrides must fall back to the default")
assert(overridden.config.attack_mode == "ranged", "string defaults must accept raw string overrides")
assert(overridden.config.owner_name == "Alice", "registered owner_name must reach bot.config")
assert(overridden.config.owner_character_id == 123, "registered owner_character_id must reach bot.config")
assert(overridden.config.action_proxy == 0, "registered switch must use numeric override semantics")
assert(overridden.config.domain_channel == 1, "registered switch must use numeric override semantics")

state_module.bot_root = previous_root
os.execute("rm -rf " .. test_root)

print("bot config contract tests passed")
