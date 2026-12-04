package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T5-B 配置读取集中层契约测试：解析规则（重复键 last-wins、未知键保留、非法行忽略、
-- 缺失文件可区分）、flag 的布尔/数值语义、root 优先级，以及各调用点的缓存时机
-- 保持。配置通过替换全局 io.open 注入，验证运行时没有缓存文件句柄或解析函数。

local saved_open = io.open
local files, opens = {}, {}

local function fake_file(text)
    local rows = {}
    for line in (text .. "\n"):gmatch("(.-)\n") do rows[#rows + 1] = line end
    local index = 0
    return {
        lines = function()
            return function()
                index = index + 1
                return rows[index]
            end
        end,
        close = function() return true end,
    }
end

io.open = function(path, mode)
    opens[path] = (opens[path] or 0) + 1
    local text = files[path]
    if text ~= nil then return fake_file(text) end
    return saved_open(path, mode)
end

local config = require("lib.config")

-- 1) 解析规则：重复键 last-wins，未知/非法行忽略，值保留首个 '=' 之后的全部内容。
files["/parse/config.conf"] = "a=1\nb=two\na=3\nnot a pair\n=x\n spaced=v\nc=x=y\n"
local values = assert(config.read_values("/parse"))
assert(values.a == "3" and values.b == "two" and values.c == "x=y")
assert(values[""] == nil and values[" spaced"] == nil)
assert(config.read_values("/parse-missing") == nil, "missing config file must stay distinguishable")
assert(config.read("/parse/checkpoint.conf") == nil, "a missing file must return nil")
files["/parse/checkpoint.conf"] = "mode=hunt\n"
assert(config.read("/parse/checkpoint.conf").mode == "hunt")

-- 2) flag：布尔沿用 `~= "0"`，数值按 tonumber 解析且非法值回退默认。
files["/flag/config.conf"] = "on=1\noff=0\ntruthy=yes\nlast=1\nlast=0\nnum=42\nbadnum=oops\n"
assert(config.flag("/flag", "on", false) == true)
assert(config.flag("/flag", "off", true) == false)
assert(config.flag("/flag", "truthy", false) == true, "non-zero raw values keep the legacy truthy semantics")
assert(config.flag("/flag", "last", true) == false, "flag must use the last duplicate value")
assert(config.flag("/flag", "missing", true) == true)
assert(config.flag("/flag", "missing", false) == false)
assert(config.flag("/flag", "num", 0) == 42)
assert(config.flag("/flag", "badnum", 7) == 7, "invalid numbers fall back to the default")
assert(config.flag("/flag", "absent_num", 9) == 9)
assert(config.flag("/no-such-root", "on", true) == true, "a missing file must keep the caller default")

-- 3) root：context.state.bot_root、context.bot_root、/work/bot。
assert(config.root({state = {bot_root = "/state-root"}, bot_root = "/context-root"}) == "/state-root")
assert(config.root({state = {}, bot_root = "/context-root"}) == "/context-root")
assert(config.root({bot_root = "/context-root"}) == "/context-root")
assert(config.root({state = {}}) == "/work/bot")
assert(config.root(nil) == "/work/bot")

-- 4) state：每次 new() 重读，类型化覆盖规则与 checkpoint 校验不变。
files["/state/config.conf"] = "attack_mode=ranged\nattack_range=150\nunknown_key=1\nresident_ap_enabled=0\n"
local state_module = require("legacy.lib.state")
local saved_state_root = state_module.bot_root
state_module.bot_root = "/state"
local state = state_module.new()
assert(state.config.attack_mode == "ranged" and state.config.attack_range == 150)
assert(state.config.resident_ap_enabled == 0 and state.config.unknown_key == nil)
assert(state.config.loot_radius == 150, "unconfigured keys keep their defaults")
files["/state/config.conf"] = "attack_range=abc\n"
assert(state_module.new().config.attack_range == 110, "invalid numbers fall back to the default")
files["/state/config.conf"] = "attack_range=120\nattack_range=130\n"
assert(state_module.new().config.attack_range == 130, "duplicate keys are last-wins")
assert((opens["/state/config.conf"] or 0) >= 3, "state.new must re-read config on every call")
files["/state/checkpoint.conf"] = "mode=hunt\ntarget=12\nmap_id=7\n"
local checkpoint_state = state_module.new()
assert(checkpoint_state.checkpoint and checkpoint_state.checkpoint.mode == "hunt"
    and checkpoint_state.last_error == nil)
files["/state/checkpoint.conf"] = "mode=invalid\n"
local invalid_checkpoint = state_module.new()
assert(invalid_checkpoint.checkpoint == nil and invalid_checkpoint.last_error == "checkpoint_invalid_or_missing")
state_module.bot_root = saved_state_root

-- 5) world：config 在模块级缓存首次读取，root(context) 的 context.bot_root 回退生效。
local saved_world = package.loaded["lib.world"]
package.loaded["lib.world"] = nil
local world_module = require("lib.world")
files["/world/config.conf"] = "follow_distance=99\n"
assert(world_module.observe({bot_root = "/world", tick = {time = 1}}).now == 1)
assert((opens["/world/config.conf"] or 0) == 1)
assert(world_module.observe({state = {bot_root = "/world-changed"}, tick = {time = 2}}).now == 2)
assert((opens["/world/config.conf"] or 0) == 1 and (opens["/world-changed/config.conf"] or 0) == 0,
    "world config must stay cached after the first observe")
package.loaded["lib.world"] = saved_world

-- 6) raw 调用点按会话缓存一次：action_client / intake / sustain。
local action_client = require("legacy.lib.action_client")
local client_ctx = {state = {}, events = {publish = function() end}}
files["/client/config.conf"] = "action_proxy=1\n"
assert(action_client.enabled(client_ctx, "/client") == true)
assert(action_client.enabled(client_ctx, "/client") == true)
assert((opens["/client/config.conf"] or 0) == 1, "the action proxy switch must be cached per session")
files["/client/config.conf"] = "action_proxy=0\n"
assert(action_client.enabled(client_ctx, "/client") == true, "a cached session must not re-read the switch")
local client_disabled = {state = {}, events = {publish = function() end}}
assert(action_client.enabled(client_disabled, "/client") == false)

local intake = require("legacy.lib.intake")
files["/intake/config.conf"] = "external_intake=0\n"
local intake_ctx = {state = {bot_root = "/intake"}, events = {publish = function() end, poll = function() end}}
assert(intake.enabled(intake_ctx) == false)
assert(intake.enabled(intake_ctx) == false)
assert((opens["/intake/config.conf"] or 0) == 1, "the external intake switch must be cached per session")
files["/intake/config.conf"] = "external_intake=1\n"
assert(intake.enabled(intake_ctx) == false, "a cached session must not re-read the switch")
local intake_default = {state = {bot_root = "/intake-default"},
    events = {publish = function() end, poll = function() end}}
assert(intake.enabled(intake_default) == true, "a missing config keeps the switch enabled")

local sustain = require("legacy.lib.sustain")
files["/sustain/config.conf"] = "hp_item=2000000\nmp_item=2000001\n"
local sustain_ctx = {state = {bot_root = "/sustain"}, game = {player = {use_item = function() return true end}}}
local sustain_world = {now = 0, character = {hp = 100, max_hp = 100, mp = 100, max_mp = 100}, inventory = {}}
assert(not sustain.step(sustain_ctx, sustain_world))
assert(sustain_ctx.state.sustain.config.hp_item == 2000000
    and sustain_ctx.state.sustain.config.mp_item == 2000001)
assert((opens["/sustain/config.conf"] or 0) == 1)
files["/sustain/config.conf"] = "hp_item=bad\n"
assert(not sustain.step(sustain_ctx, sustain_world))
assert(sustain_ctx.state.sustain.config.hp_item == 2000000, "sustain item ids must stay cached per session")
assert((opens["/sustain/config.conf"] or 0) == 1)

-- 7) domain_channel：只有 domain_channel=1 启用，且判定按会话缓存一次。
local channel = require("legacy.lib.domain_channel")
files["/domain/config.conf"] = "domain_channel=yes\n"
local domain_ctx = {state = {bot_root = "/domain"}, events = {publish = function() end}, tick = {script_id = "s"}}
local processed, reason = channel.poll(domain_ctx)
assert(processed == 0 and reason == "disabled", "only domain_channel=1 may enable the channel")
files["/domain/config.conf"] = "domain_channel=1\n"
local enabled_ctx = {state = {bot_root = "/domain"}, events = {publish = function() end}, tick = {script_id = "s"}}
assert(channel.poll(enabled_ctx) == 0, "domain_channel=1 must open the channel")
local domain_opens = opens["/domain/config.conf"]
files["/domain/config.conf"] = "domain_channel=0\n"
assert(channel.poll(enabled_ctx) == 0)
assert(opens["/domain/config.conf"] == domain_opens, "the domain channel gate must be cached per session")

io.open = saved_open
print("config reader tests passed")
