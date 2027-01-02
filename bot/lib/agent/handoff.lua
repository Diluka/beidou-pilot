-- 脚本中心需要独占输入。转职和领奖共用放键、目标快照及宿主唤醒协议。
local receipt = require("lib.profession.growth_receipt")
local config = require("lib.config")
local M = {}

function M.release(ctx, sessions, exit_reason)
    local waiting = ctx.tick.control_release_pending
    for _, entry in pairs(sessions) do
        if entry.session_id then
            local status = ctx.tick.session_status(entry.session_id)
            if not status then return false, "session_unknown" end
            if not exit_reason then
                if not status.control_released then waiting = true end
            elseif status.status == "running" or status.status == "starting" then
                if not entry.stopping then
                    local ok, reason = ctx.plugins.stop(entry.session_id, exit_reason)
                    if not ok then return false, reason end
                    entry.stopping = true
                end
                waiting = true
            elseif not status.control_released then
                waiting = true
            else
                entry.session_id, entry.stopping, entry.next_at = nil, nil, nil
            end
        end
    end
    return not waiting, "release_pending"
end

function M.matches(resume, previous, world)
    return resume and previous and previous.session == resume.session and previous.character_id == world.character.id
        and previous.map_id == world.map_id and previous.scene_generation == world.scene_generation
end

-- 操作结果只认同一角色和同一会话；地图/场景只用于判断原任务能否在原现场恢复。
function M.matches_actor(resume, previous, world)
    return resume and previous and previous.session == resume.session and previous.character_id == world.character.id
end

-- 跨客户端只交出仍归主控持有的猎令，不带当前执行段、窗口、路线或交易。
function M.restart_hunt(ctx, state, world)
    -- 内存中的未决限制无法跨客户端核销，不能把它丢掉后重新规划消费。
    if not ctx.agent_maintenance or state.suspended and state.suspended.uncertain then return end
    local intent = state.suspended and state.suspended.request or state.active_request
    if not intent or intent.kind ~= "hunt" or state.pending_command or not world.ready
        or not world.character or world.character.id ~= intent.character_id then return end
    return {
        request_id = intent.intent_id or intent.request_id, character_id = intent.character_id,
        map_id = intent.map_id, management = config.revision(ctx.state.bot_root),
        skill_id = intent.skill_id, area_skill_id = intent.area_skill_id,
        mob_ids = intent.mob_ids, avoid_damage = intent.avoid_damage,
    }
end

function M.publish(ctx, state, world, kind, plan, request)
    local actor = world.character
    request.done, request.session = true, ctx.tick.script_id
    request.character_id, request.before, request.level = actor.id, actor.job, actor.level
    request.map_id, request.scene_generation = world.map_id, world.scene_generation
    request.created_ms, request.deadline_ms = os.time() * 1000, ctx.bot_deadline_ms
    request.active_request, request.hunt = state.active_request, state.hunt
    local wait = state.suspended
    if wait then
        -- 等返程时仍可以加点、领奖。仅传递开放的业务目标和消费限制，不带路径与旧槽。
        request.active_request = wait.request
        request.suspended = {supply = wait.supply, revive = wait.revive, no_teleport = wait.no_teleport}
    end
    if state.maintenance and state.maintenance.pet.done then request.pet_reason = state.maintenance.pet.reason end
    local saved, reason = receipt.record(plan.path, request)
    if not saved then return nil, reason end
    -- 文件只唤醒宿主。完整请求和当日进度仅留在本地收据中。
    local path = ctx.state.bot_root .. "/" .. kind .. ".request"
    local file = io.open(path .. ".tmp", "wb")
    if file then
        local written = file:write(request.session, "\n")
        if file:close() and written and os.rename(path .. ".tmp", path) then
            request.active_request, request.hunt, request.history, request.suspended = nil, nil, nil, nil
            if kind == "advance" then request.restart_hunt = M.restart_hunt(ctx, state, world) end
            ctx.state.force_publish = true
            return request
        end
    end
    local _, err = receipt.clear(plan.path)
    return nil, err or kind .. "_publish_failed"
end

return M
