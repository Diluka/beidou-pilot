-- 新版主控的聊天词表和只读答复。
local M = {}

local words = {
    where = "位置 where", status = "状态 status state", help = "帮助 help", skills = "技能 skill skills",
    quest = "任务 task quest", supply = "补给 supply restock", channel = "频道 channel", revive = "复活",
    follow = "跟随 follow", hunt = "打猎 hunt", stop = "停止 停下 stop stay",
}
local defaults = {}
for action, names in pairs(words) do
    for name in names:gmatch("%S+") do defaults[name] = action end
end

local questions = {
    "在哪", "哪里", "哪儿", "什么地方", "什么图", "哪张图", "哪个图", "位置", "坐标",
    "where", "location", "which map", "what map",
}

-- 一行出错就弃用本次的整份别名；声明同动作的默认名称一次是合法的。
local function aliases(config)
    if #config > 8192 or config:find("\0") or not utf8.len(config) then return end
    local seen, extra = {}, {}
    for line in (config:gsub("^\u{feff}", "") .. "\n"):gmatch("([^\n]*)\n") do
        line = line:gsub("\r$", "")
        -- 旧配置保留的召唤别名不注册，也不影响其它行。
        if line ~= "" and line:sub(1, 1) ~= "#" and not line:match("^summon=") then
            local action, names = line:match("^([a-z]+)=(.+)$")
            if not words[action] or seen[action] then return end
            seen[action] = true
            for name in (names:lower() .. ","):gmatch("([^,]*),") do
                if name == "" or name:find("[%s=#]") or extra[name] then return end
                if defaults[name] and defaults[name] ~= action then return end
                extra[name] = action
            end
        end
    end
    return extra
end

function M.parse(message, config)
    local text = message.text
    if text:sub(1, 1) ~= "#" then
        if message.channel == "whisper" and message.bytes <= 40 then
            local lower = text:lower()
            for _, keyword in ipairs(questions) do
                if lower:find(keyword, 1, true) then return "location", "", false end
            end
        end
        return nil, "", false
    end
    local verb, argument = text:gsub("[ \r\n\t]+$", ""):match("^#([^ \t]*)[ \t]*(.*)$")
    verb = verb:lower()
    if not config or config == "" then return defaults[verb] or "unknown", argument, false end
    local extra = aliases(config)
    return defaults[verb] or (extra and extra[verb]) or "unknown", argument, not extra
end

-- 逐个 UTF-8 字符切分，CP936 的非 ASCII 字符最多占两字节；可编码性由发送入口核实。
function M.parts(text)
    local result, start, size = {}, 1, 0
    for offset, code in utf8.codes(text) do
        local width = code < 128 and 1 or 2
        if size + width > 120 then
            result[#result + 1] = text:sub(start, offset - 1)
            start, size = offset, 0
        end
        size = size + width
    end
    if start <= #text then result[#result + 1] = text:sub(start) end
    return result
end

local function skills(actor)
    local ids, stages, lines = {}, {{}, {}, {}, {}}, {}
    for key, skill in pairs(actor.skills or {}) do
        if skill.level > 0 then ids[#ids + 1] = math.tointeger(key) end
    end
    table.sort(ids)
    for _, id in ipairs(ids) do
        local job = id // 10000
        local stage = job % 100 == 0 and 1 or job % 10 + 2
        if job % 1000 ~= 0 and stages[stage] then
            local skill = actor.skills[tostring(id)]
            local group = stages[stage]
            group[#group + 1] = (skill.name or ("[" .. id .. "]")) .. math.tointeger(skill.level)
        end
    end
    for stage, group in ipairs(stages) do
        if #group > 0 then lines[#lines + 1] = stage .. "转：" .. table.concat(group, " ") end
    end
    if not actor.skills_complete or not actor.skills then
        lines[#lines + 1] = "技能观察不完整"
    elseif #lines == 0 then
        lines[1] = "尚未学习职业技能"
    end
    if actor.skill_points and actor.skill_points > 0 then
        lines[#lines + 1] = "未使用技能点：" .. math.tointeger(actor.skill_points)
    end
    return lines
end

local function value(n) return math.tointeger(n) or "未知" end

local function backpack(inv)
    local capacity = inv and inv.capacities and inv.capacities["2"]
    if not inv or inv.status ~= "ok" or not inv.checksums_valid or (inv.unavailable and #inv.unavailable > 0)
        or not capacity or not inv.items then return "背包观察不可用" end
    local used, medicine, ammo = 0, 0, 0
    for _, item in ipairs(inv.items) do
        if item.inventory_type == 2 then
            used = used + 1
            local family = item.item_id // 10000
            if (family >= 200 and family <= 202) or family == 205 then
                medicine = medicine and item.quantity and medicine + item.quantity
            elseif family == 206 or family == 207 or family == 233 then
                ammo = ammo and item.quantity and ammo + item.quantity
            end
        end
    end
    return ("背包 消耗 %d/%d 药品和食物 %s 弹药 %s"):format(used, capacity, value(medicine), value(ammo))
end

local function buffs(actor)
    if actor.buffs_status ~= "ok" or not actor.buffs then return "buff 观察不可用" end
    local labels = {}
    for i, buff in ipairs(actor.buffs) do
        if i > 5 then break end
        -- 旧桥的中文标签可能仍是 CP936，此时只用稳定的英文属性名。
        labels[i] = buff.label and utf8.len(buff.label) and buff.label or buff.stat
    end
    return "buff " .. #actor.buffs .. " 个" .. (#labels > 0 and "：" .. table.concat(labels, "/") or "")
end

local modes = {
    idle = "待机", hunt = "狩猎", navigate = "移动", combat = "战斗", supply = "补给", move = "跨图移动",
    pet = "宠物照料", potion = "宠物药栏", revive_return = "复活返程", advance_refuge = "转职避险", notice = "处理弹窗",
}

function M.query(action, context, state)
    if action == "help" then
        return {
            "指令：#位置 #状态 #技能 #任务（仅查列表） #帮助",
            "指令：#频道 数字 #打猎 #停止 #复活" .. (context.agent_maintenance and " #补给" or ""),
            "用法：#跟随 [角色名]，不填就跟随你；同频道可跨图",
        }
    end
    if action == "skills" then return skills(context.game.character) end
    if action ~= "where" and action ~= "location" and action ~= "status" then return end

    local info = context.chat.info() or {}
    local id = context.game.world.map_id
    local map = info.map_name or (id and ("map %d"):format(id))
    if map and info.channel then map = map .. ("（频道 %d）"):format(info.channel) end
    if action ~= "status" then
        if map then return {"我在" .. map} end
        return action == "where" and {"当前位置未知"} or {}
    end

    local actor = context.game.character
    local task = (state.profession and state.profession.refuge) or (state.maintenance and state.maintenance.job)
        or state.active_request
    if task and task.kind == "follow_travel" then task = task.previous end
    local mode = actor.hp == 0 and "死亡" or task and (modes[task.kind] or task.kind) or "待机"
    if state.kpq and actor.hp ~= 0 then mode = "废都组队任务" end
    if state.lpq and actor.hp ~= 0 then mode = state.lpq.binding.full and "时空裂缝" or "时空裂缝第八关" end
    if task and task.kind == "follow" and actor.hp ~= 0 then mode = "跟随 " .. task.target end
    local exp, required = actor.experience, info.exp_required
    local progress = "等级 " .. value(actor.level) .. " 经验 " .. value(exp)
    if exp and required and required > 0 then
        local scaled = math.min(10000, exp * 10000 // required)
        progress = progress .. (" (%d.%02d%%)"):format(scaled // 100, scaled % 100)
    end
    return {
        ("模式 %s 地图 %s HP %s/%s MP %s/%s"):format(mode, map or "未知", value(actor.hp), value(actor.max_hp),
            value(actor.mp), value(actor.max_mp)),
        progress .. " 金币 " .. value(actor.mesos_checksum_valid and actor.mesos),
        backpack(context.game.inventory), buffs(actor), "点券暂不支持观察",
    }
end

return M
