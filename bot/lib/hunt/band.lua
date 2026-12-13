-- 主控完成文件和身份校验。指挥、移动、战斗各自在本拍复核当前 Goal 和租期；
-- 不把另一轮狩猎的约束或已过期指令带回自由狩猎。
local M = {TOPIC = "agent.coord.assignment"}

function M.current(env, task)
    local fact = env.read(M.TOPIC)
    local a = fact and fact.value
    if not a or a.phase == "release" or a.request_id ~= task.request_id
        or (task.goal_id and a.goal_id ~= task.goal_id)
        or a.map_id ~= task.map_id or a.scene_generation ~= task.scene_generation then return end
    if (env.real_now or env.now) >= a.deadline then return end
    if a.lease_until_ms and (os.time() + 1) * 1000 >= a.lease_until_ms then return end
    return a
end

function M.inside(a, x)
    return not a or x ~= nil and x >= a.x_min and (x < a.x_max or a.x_max_inclusive and x == a.x_max)
end

-- 补位只扩展选怪，不扩大站位、探路或清障范围。窄区两条补位带分别向外延伸。
function M.target(a, x, scope)
    if scope ~= "edge" then return M.inside(a, x) end
    if not a or not x then return false end
    return (a.x_min ~= a.terrain_left and x >= a.x_min - a.assist_px and x < a.x_min)
        or (not a.x_max_inclusive and x >= a.x_max and x < a.x_max + a.assist_px)
end

function M.room(a, standable)
    if not a then return standable end
    return function(x, y, tolerance)
        return M.inside(a, x) and (not standable or standable(x, y, tolerance))
    end
end

return M
