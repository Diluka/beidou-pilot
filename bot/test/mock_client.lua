-- 此处是测试驱动的独立 Lua VM。正式包在 TickRuntime 的各自会话中运行。
local native = assert(mock_native, "请用 bot/test/run.sh 运行客户端场景")
local weapon_actions = dofile(BOT_ROOT .. "/test/fixtures/weapon.lua")
local Client = {}
Client.__index = Client

function Client.new()
    native.reset()
    local self = setmetatable({
        now = 0,
        calls = {},
        allowed = {},
        deny = {},
        held = {},
        commands = 0,
        world = { map_id = 103000000, ready = true, scene_generation = 1, dead = false },
        character = {
            id = 42,
            name = "Bot",
            level = 28,
            job = 100,
            hp = 600,
            max_hp = 600,
            mp = 200,
            max_mp = 200,
            ap = 0,
            sp = 0,
            x = 10,
            y = 100,
            on_ground = true,
            action_idle = true,
            drop_gate_open = true,
            physics = { velocity = { x = 0, y = 0 } },
            skills = {},
            skills_complete = true,
        },
        scene = {
            players = {},
            players_complete = true,
            monsters = {},
            monsters_complete = true,
            npcs = {},
            drops = {},
            drops_complete = true,
            projectiles = {},
            projectiles_complete = true,
        },
        inventory = { checksums_valid = true, unavailable = {}, items = {} },
        dialog = {
            dialog_open = false,
            focused_talk_dialog_open = false,
            registered_talk_dialog_open = false,
            script_dialog_open = false,
        },
        terrain = {
            navigation = dofile(BOT_ROOT .. "/test/fixtures/synthetic.lua").navigation,
            monster_spawns = {},
            portals = {},
        },
        inbox = {},
        sent = {},
    }, Client)
    return self
end

-- 整体替换托管投影。未指定的模块一律关闭，与允许观测的输入种类分开。
function Client:manage(...)
    local lines = {}
    for i, key in ipairs({ ... }) do
        lines[i] = "manage_" .. key .. "=1\n"
    end
    self:write("management.state", table.concat(lines))
end

function Client:write(path, text)
    local f = assert(io.open("/work/bot/" .. path, "w"))
    assert(f:write(text))
    assert(f:close())
end

function Client:read(path)
    local f, err, code = io.open("/work/bot/" .. path, "r")
    if code == 2 then return nil end
    assert(f, err)
    local text = assert(f:read("a"))
    assert(f:close())
    return text
end

function Client:command(kind, fields)
    self.commands = self.commands + 1
    fields = fields or {}
    local id = fields.id or "cmd" .. self.commands
    local values = { id = id, kind = kind, ttl = 0, source = "cli" }
    if kind == "move" or kind == "combat" or kind == "supply" or kind == "revive" then
        values.session_id, values.character_id = self.id, self.character.id
    end
    for k, v in pairs(fields) do
        values[k] = v
    end
    local lines = {}
    for k, v in pairs(values) do
        lines[#lines + 1] = k .. "=" .. v
    end
    for slot = 1, 8 do
        local path = "queue/slot" .. slot .. ".cmd"
        if not self:read(path) and not self:read("queue/slot" .. slot .. ".processing") then
            self:write(path, table.concat(lines, "\n") .. "\n")
            return id
        end
    end
    error("mailbox full")
end

-- 许可只表示测试接受这种输入；事务的派发、拒绝和游戏状态变化必须分别提供。
function Client:allow(...)
    for _, kind in ipairs({ ... }) do
        self.allowed[kind] = true
    end
end

function Client:start(options)
    if type(options) ~= "table" then options = { agent_maintenance = options or false } end
    for _, key in ipairs({ "supply", "condition" }) do
        local filename = "agent-" .. key .. ".tsv"
        if self:read(filename) then options[key .. "_catalog"] = "/work/bot/" .. filename end
    end
    local serialize = dofile(BOT_ROOT .. "/lib/serialize.lua")
    self:write("launch.lua", assert(serialize(options)))
    self.id = native.start(self)
    return self.id
end

function Client:observe() native.observe(self) end

function Client:feedback(call, result) native.feedback(call, result) end

function Client:tick(ms)
    ms = ms or 20
    self.now = self.now + ms
    local profile = self.character and self.character.attack_profile
    if profile and not profile.actions_pending and profile.actions == nil then
        profile.actions = weapon_actions[profile.family]
    end
    local calls, held = native.tick(self, ms)
    self.held = held
    for _, call in ipairs(calls) do
        local kind = call.kind
        assert(self.allowed[kind] or kind == "release", ("意外输入 %s @%dms"):format(kind, self.now))
        call.at = self.now
        local list = self.calls[kind] or {}
        self.calls[kind] = list
        list[#list + 1] = call
    end
end

function Client:advance(ms)
    while ms > 0 do
        local step = math.min(ms, 20)
        self:tick(step)
        ms = ms - step
    end
end

function Client:wait(predicate, timeout)
    local deadline = self.now + (timeout or 2000)
    repeat
        local result = predicate()
        if result then return result end
        if self.now >= deadline then break end
        self:tick()
    until false
    error(("等待超时 @%dms: %s"):format(self.now, self:read("state.json") or "没有主控状态"), 2)
end

function Client:count(kind) return #(self.calls[kind] or {}) end

function Client:expect(kind, index, timeout)
    return self:wait(function() return self.calls[kind] and self.calls[kind][index or 1] end, timeout)
end

function Client:dispatch(call) native.feedback(call, { dispatched = true, reason = "native_dispatched" }) end

function Client:reject(call, reason) native.feedback(call, { effect = "rejected", reason = reason }) end

function Client:session(module_or_id)
    for _, s in ipairs(native.sessions()) do
        if s.id == module_or_id then return s end
        for _, entry in ipairs(s.modules or {}) do
            if entry.name == module_or_id and s.status == "running" then return s end
        end
    end
end

function Client:cancel(id) native.cancel(id or self.id) end

function Client:expect_failure(id, reason) native.expect_failure(id, reason) end

function Client:enter(map_id, x, y)
    self.world.map_id = map_id
    self.world.scene_generation = self.world.scene_generation + 1
    self.character.x, self.character.y = x, y
    self:tick()
end

return Client
