-- 新主控的任务交接。库存、宠物、药品各有独立状态；这里只编排本轮到店或跨图行程。
local supplies = require("lib.supply.plan")
local usage = require("lib.supply.usage")
local restock = require("lib.supply.restock")
local commerce = require("lib.supply.commerce")
local discard = require("lib.supply.discard")
local trade = require("lib.trade")
local outfit = require("lib.agent.outfit")
local pool = require("lib.agent.goal_pool")
local receipt_store = require("lib.profession.growth_receipt")
local inventory_catalog = require("lib.agent.supply_catalog")
local pet = require("lib.care.pet")
local startup = require("lib.care.startup")
local pet_refuge = require("lib.agent.pet_refuge")
local manuals = require("lib.agent.manuals")
local gacha = require("lib.agent.gacha")
local medicine = require("lib.care.medicine")
local daily = require("lib.agent.pet_daily")
local feeding = require("lib.care.feeding")
local query = require("lib.navigation.query")
local route = require("lib.navigation.route")
local scroll = require("lib.navigation.scroll")
local io_module = require("lib.io")
local terrain = require("lib.terrain")
local movement_graph = require("lib.movement.graph")
local config = require("lib.config")
local M = {}

-- 现金栏正槽可以证明持有，但空栏不证明没有宠物（已穿戴、商城保管箱未覆盖）。
local function ownership(inventory)
    if not inventory or inventory.status ~= "ok" or not inventory.checksums_valid then return nil end
    local found
    for _, item in ipairs(inventory.items or {}) do
        if item.inventory_type == 5 and item.item_id // 10000 == 500 then
            if found then return true end
            found = item
        end
    end
    if found then return true, found.item_id, found.slot end
end

-- 只把登录时可核实的唯一原宠带过跟随和宿主交接，不按同品种重新选一只。
local function single_pet(game, target)
    local c = game.character
    local facts = c.pet_care
    if not facts or not facts.inventory_complete or not facts.pets or not game.inventory
        or game.inventory.status ~= "ok" or not game.inventory.checksums_valid then return nil, "unavailable" end
    if facts.character_id ~= c.id or #facts.pets ~= 1 then return end
    local row = facts.pets[1]
    local _, id, slot = ownership(game.inventory)
    if not id or not slot or slot <= 0 or row.item_id ~= id or row.slot ~= slot
        or type(row.instance) ~= "string" or not row.instance:match("^[1-9]%d*$") or type(row.active) ~= "boolean"
        or facts.active_count ~= (row.active and 1 or 0) then return end
    if target and (target.character_id ~= c.id or target.item_id ~= id or target.slot ~= slot
        or target.instance ~= row.instance) then return end
    return row
end

local function login_pet(game, row)
    return {character_id = game.character.id, item_id = row.item_id, slot = row.slot, instance = row.instance}
end

local function new_cycle(job)
    local cycle = restock.new()
    cycle.skipped = job.visited or {}
    cycle.new_groups, cycle.family = job.new_groups, job.family
    cycle.recharge_blocked = job.recharge_blocked
    job.visited = cycle.skipped
    return cycle
end

local function selected_shop(self)
    local job = self.job
    if job and job.npc then
        for _, shop in ipairs(self.catalog.shops) do
            if shop.map_id == job.target and shop.npc_id == job.npc then return shop end
        end
    end
end

function M.can_supply(self)
    return self.catalog and self.catalog.shops and #self.catalog.shops > 0
end

function M.new(context)
    local data, reason = inventory_catalog.read(context.supply_catalog)
    local self = {
        root = context.state.bot_root,
        usage = usage.new(context.state.bot_root),
        gear = outfit.new(context.state.bot_root),
        pool = context.state.agent_manager.pool,
        on_trade = commerce.settle, trade_event = io_module.event,
        catalog = data and supplies.compile(data), pet = pet.new(), medicine = medicine.new(), unconfirmed_food = {},
        next_check = 0, report = {supply = reason or context.supply_error or "watching", catalog_error = context.supply_error},
    }
    context.state.maintenance = self.report
    if context.handoff_idle == "gacha_rejected" then gacha.recover(self, context) end
    local receipt = context.agent_resume
    trade.restore(self, receipt)
    if receipt then
        self.job, self.receipt = receipt.resume, receipt
        self.unconfirmed_food = self.job.unconfirmed_food or self.unconfirmed_food
        self.medicine.unconfirmed = self.job.unconfirmed_potions or self.medicine.unconfirmed
        self.job.unconfirmed_food, self.job.unconfirmed_potions = nil, nil
        self.scroll_used, self.notice_generation = self.job.scroll_used, self.job.notice_generation
        self.pet.done, self.pet.reason = self.job.kind ~= "pet" and self.job.pet_reason ~= nil, self.job.pet_reason
        self.report.pet_missing = self.job.pet_missing
        local op = receipt.operation
        if op.kind == "gacha" then
            local status, workflow = gacha.settle(self, context, receipt)
            self.receipt = nil
            if status then
                gacha.finish(self, context, status, workflow)
                self.job = nil
            end
            return self
        end
        if op.kind == "redeem" or op.kind == "expand" then
            local status, settled = manuals.settle(self, context, receipt)
            self.report[op.kind] = status
            local result = receipt.result
            local current = receipt.character_id == context.game.character.id and result.map_id == context.game.world.map_id
                and result.scene_generation == context.game.world.scene_generation
            io_module.event(context, "agent/" .. op.kind, {status = status, count = op.count,
                request_id = receipt.previous_session, reason = result.reason, capacity_before = op.capacity,
                workflow = current and result.workflow or nil,
                capacity_after = result.capacity_after, price = result.price, automatic = true})
            self.receipt = nil
            if self.job.kind ~= "supply" then
                self.job = nil
                return self
            end
            -- 续启后由主控先收新命令，再按真实库存继续原补给；未决不得再下单或恢复旧目标。
            if not settled then
                self.job.service_error = op.kind .. "_unconfirmed"
            elseif op.kind == "redeem" and result.ok then
                -- 每批沿用原补给目标，下一拍根据实收重算，不沿用上一次的份数。
                self.job.manual_attempted, self.job.redeemed_session = nil, receipt.previous_session
            elseif op.kind == "expand" then
                self.job.full_shop = nil
            end
        end
        if self.job.kind == "supply" then self.cycle = new_cycle(self.job) end
        if self.job.kind == "pet" and self.job.pending_pet and receipt.operation.kind == "dismiss_notice" then
            self.pet_window = {operation = self.job.pending_pet, character_id = receipt.character_id,
                checked_exit = self.job.checked_exit}
            self.job.pending_pet, self.job.checked_exit = nil, nil
        end
        self.report.supply = self.job.kind
    end
    return self
end

function M.cancel_feed(self, context)
    local result = feeding.poll(self, context)
    medicine.settle(self.medicine, result)
end

function M.trading(self)
    -- 只用当前会话已落盘的本笔收据判定在途；不另设可能被跳帧打断的等待标记。
    local fence = self.trade_fence
    return fence and fence.started and not self.trade_error and (self.shop_identity or fence.operation.kind == "drop_item")
end

-- 派发移动子段和唤醒宿主前都复核。已经提交的交易、用卷和交接回执另行结算。
function M.allowed(self)
    local job, root = self.job, self.root
    if not job then return true end
    local op = self.handoff and self.handoff.operation or self.pet_window and self.pet_window.operation
    if op and op.kind == "teleport" and not config.enabled(root, "paid_travel") then return false end
    if job.kind == "follow_travel" then
        return job.previous ~= nil and config.enabled(root, "party") and config.enabled(root, "travel")
    end
    if job.kind == "move" or job.kind == "notice" then return config.enabled(root, "travel") end
    if job.kind == "expand" or job.kind == "redeem" then return manuals.allowed(root, job.kind) end
    if job.kind == "revive_return" or job.kind == "hunt_return" then
        return config.enabled(root, "return_trip") and config.enabled(root, "hunt")
    end
    if job.kind == "potion" then return pet.allowed(root, job.request.kind) end
    if job.kind == "pet" then
        if self.child and not config.enabled(root, "refuge") then return false end
        local pending = job.pending_pet or op
        return pet.allowed(root, pending and pending.kind)
    end
    if job.kind == "supply" then
        if job.returning then return config.enabled(root, "return_trip") end
        if op and (op.kind == "redeem" or op.kind == "expand") then
            return config.enabled(root, "restock") and manuals.allowed(root, op.kind)
        end
        if job.shop_permission and not config.enabled(root, job.shop_permission) then return false end
        if (job.shop_permission == "equip" or job.shop_permission == "buy_equipment") and job.target
            and (not self.stock or self.stock.map_id ~= job.target) and not config.enabled(root, "travel") then return false end
        if op and op.kind == "shop_buy_equipment" and not commerce.purchase_allowed(root, self.stock.job, op.item_id) then
            return false
        end
        if op then return trade.allowed(root, op.kind) end
    end
    return true
end

-- 同图超时或被新指令打断时，原生事务槽可能还没随换图释放。保留 scroll_used，不能重发。
local function release_scroll(self, context)
    local pending = self.scroll or self.pet_window and self.pet_window.scroll
    if not (pending and pending.sent) then return end
    local slot = context.game.player.status().slots.transaction
    if slot and slot.session_id == context.tick.script_id and slot.input_action == "return_scroll" then
        context.game.player.stop("owned")
    end
end

-- 回图同拍可能先收到新命令。收据照常核销，是否执行下一步由当前工作流决定。
local function settle_pet(self, context)
    local receipt, game = self.receipt, context.game
    self.receipt = nil
    local op, result = receipt.operation, receipt.result
    if receipt.character_id ~= game.character.id or result.map_id ~= game.world.map_id
        or result.scene_generation ~= game.world.scene_generation then return nil, "pet_target_changed" end
    local next_op, reason = startup.step(self.job, game, op, result)
    if op.kind == "pet_fill" then
        io_module.event(context, "agent/pet_fill", {status = result.status, withdrawn = result.withdrawn,
            purchased = result.purchased, spent = result.spent, cause = result.cause, reason = reason})
    elseif op.kind == "pet_wear_set" then
        io_module.event(context, "agent/pet_wear", {status = result.status, completed = result.completed,
            map_id = game.world.map_id, reason = reason, cause = result.cause})
        -- 键位、物品或宠物身份不符不能靠定时开包修复。只有点击前的临时窗口冲突可再检查。
        if reason == "pet_wear_rejected" and (result.status ~= "rejected"
            or result.cause ~= "window_changed" and result.cause ~= "inventory_focus_changed") then
            reason = result.cause or "wear_unavailable"
        end
    end
    return next_op, reason
end

local function end_pet(self, context, reason)
    local job = self.job
    local pending = reason == "active" and job.login_pet
        or (reason == "pet_wear_rejected" or reason == "wear_observed") and job.startup and job.startup.fill_buy ~= nil
    self.pet.done, self.pet.reason, self.report.pet = true, pending and "pet_fill_pending" or reason, reason
    self.report.pet_missing = job.startup and job.startup.missing or job.pet_missing
    self.next_wear = context.tick.time + 10
end

function M.cancel(self, context, reason)
    if self.job and self.job.kind == "gacha" then gacha.finish(self, context, reason or "cancelled") end
    release_scroll(self, context)
    if self.job and self.job.kind == "supply" and not self.job.manual_only then
        self.last_cleanup = self.stock and self.stock.consume_cleanup
    end
    if M.trading(self) then
        -- 取消只撤销本会话意图；若已发出而尚未确认，保留收据，不能重新下单。
        context.game.player.stop("owned")
    end
    if self.trade_fence then self.trade_error = "trade_unconfirmed" end
    if self.job and self.job.kind == "pet" then
        local status, state = "cancelled", self.job.startup
        if state and state.resume_only then
            local op, outcome
            if self.receipt and not self.pet_window then op, outcome = settle_pet(self, context)
            else op = self.pet_window and self.pet_window.operation end
            if reason == "superseded" then
                status = outcome or op and (state.fill_buy ~= nil and "pet_fill_pending" or "active") or status
            end
        end
        end_pet(self, context, status)
    end
    self.pet_window, self.report.pet_refuge = nil, nil
    if self.query then query.cancel(self.query) end
    self.job, self.query, self.plan, self.child, self.receipt = nil, nil, nil, nil, nil
    self.cycle, self.live, self.handoff = nil, nil, nil
    self.shop_identity = nil
    self.last_shortage = self.shortage
    self.scroll = nil
    self.dialog_wait, self.report.waiting_dialog = nil, nil
    self.report.supply = "cancelled"
end

function M.start(self, kind, id, target, origin)
    if kind == "supply" and not M.can_supply(self) then return nil, "supply_catalog_unavailable" end
    self.job = {kind = kind, id = id, target = target, origin = origin, auto = id == nil}
    if kind == "supply" then
        pool.remove(self.pool, "supply")
        self.report.weapon_issue = nil
        usage.flush(self.usage)
        local p = self.stock
        if p then self.job.weapon_target = p.weapon_in_bag or p.weapon_shop and p.evaluation.starter_weapon end
        if not id and p and (p.weapon_shop or p.weapon_in_bag) and not p.low and not p.pressure then
            self.job.weapon_only = true
        end
        self.next_check, self.gear.next_check = 0, 0
        self.cycle = new_cycle(self.job)
        self.report.supply = "planning"
    end
    return true
end

local function finish(self, context, reason)
    local job = self.job
    if job.kind == "gacha" then
        gacha.finish(self, context, reason)
        self.job, self.handoff = nil, nil
        return {kind = "finish", status = reason, ok = false}
    end
    release_scroll(self, context)
    local ok = reason == "arrived" or reason == "complete" or reason == "partial_safe" or reason == "relocate"
        or reason == "bound" or reason == "dismissed"
    if self.query then query.cancel(self.query) end
    if job.kind == "pet" then
        end_pet(self, context, reason)
        self.pet_window, self.report.pet_refuge = nil, nil
        -- ok 决定是否交还暂存目标；召唤结果仍以 reason 为准，未确认也不能重发。
        ok = job.login_pet ~= nil and job.previous ~= nil
            or job.upkeep == true and (reason == "ready" or reason == "equipment_partial" or reason == "pet_wear_rejected"
                or reason == "wear_observed" or reason == "pet_purchase_rejected")
        self.restocked = reason == "ready" or reason == "active" or reason == "equipment_partial"
        self.medicine.next_at = 0
        self.report.supply = "watching"
    elseif job.kind == "potion" then
        local column = job.request.kind == "pet_hp" and "hp" or "mp"
        self.medicine.checks[column] = reason == "bound" and "confirmed" or "unconfirmed"
        if reason == "bound" then self.restocked = true end
        self.report.supply = "watching"
    elseif job.kind == "notice" then
        self.report.supply = "watching"
        self.report.notice = reason
    elseif job.kind == "supply" then
        if self.trade_fence then self.trade_error = "trade_unconfirmed" end
        self.report.commerce_error = self.trade_error or self.report.commerce_error
        self.report.sold, self.report.proofs, self.report.proceeds = job.sold, job.proofs, job.proceeds
        self.report.discarded = job.discarded
        self.report.purchased, self.report.weapon_issue = job.purchased, job.weapon_issue
        self.report.supply = reason
        self.restocked = true
        -- 仅开书没有尝试采购或清包，不应挡住下一轮实际缺货或清包。
        if not job.manual_only then
            self.last_shortage = self.shortage
            self.last_cleanup = self.stock and self.stock.consume_cleanup
            if (job.teleport_blocked or job.travel_error) and reason == "partial_safe" and job.auto
                and context.state.agent_manager.suspended and self.stock.low then
                self.deferred_restock = self.stock.pressure or ""
            end
        end
    end
    self.job, self.query, self.plan, self.child, self.receipt = nil, nil, nil, nil, nil
    self.cycle, self.live, self.handoff = nil, nil, nil
    self.shop_identity = nil
    self.scroll = nil
    self.dialog_wait, self.report.waiting_dialog = nil, nil
    if self.report.supply == "watching" and self.report.catalog_error then self.report.supply = self.report.catalog_error end
    io_module.event(context, "agent/" .. job.kind, {status = reason, request_id = job.id, automatic = job.auto,
        reason = job.travel_error or job.weapon_issue,
        sold = job.sold, sold_slots = job.sold_slots, discarded = job.discarded, proofs = job.proofs,
        proceeds = job.proceeds, purchased = job.purchased, missing = job.kind == "pet" and self.report.pet_missing or nil,
        hunt_minutes = job.kind == "supply" and self.report.hunt_minutes or nil})
    return {kind = "finish", id = job.kind == "move" and job.id or nil, status = reason, ok = ok, previous = job.previous,
        blocked = job.service_error or job.uncertain and reason or job.equip_error or self.trade_error
            or reason == "resume_identity_changed" and reason,
        waiting_equip = job.equip_error ~= nil and self.gear.state.unknown ~= nil,
        no_teleport = job.no_teleport or job.teleport_blocked}
end

local function handoff(self, context, operation)
    local world = context.game.world
    self.job.pet_reason = self.pet.reason
    if self.job.kind ~= "pet" then self.job.pet_missing = self.report.pet_missing end
    self.job.scroll_used = self.scroll_used
    if next(self.unconfirmed_food) then self.job.unconfirmed_food = self.unconfirmed_food end
    if self.medicine.unconfirmed and next(self.medicine.unconfirmed) then self.job.unconfirmed_potions = self.medicine.unconfirmed end
    self.handoff = {
        done = true, kind = "agent_operation", character_id = context.game.character.id,
        map_id = world.map_id, scene_generation = world.scene_generation, operation = operation, resume = self.job,
    }
    return {kind = "yield"}
end

-- 放键或等待落地期间队友可能已经回到本图。消费前交还跟随，由它核对身份和坐标。
local function relocate(job, scene)
    if job.kind ~= "follow_travel" then return false end
    if scene.players_complete ~= true or not scene.players then return true end
    for _, player in ipairs(scene.players) do
        if player.name == job.previous.target then return true end
    end
    return false
end

-- 只有主控观察到全部子会话释放输入，才允许唤醒宿主。文件不带任何操作参数。
function M.release(self, context, sessions)
    local action = self.handoff
    local game = context.game
    if self.job.interrupt or not M.allowed(self) then
        if not self.live or self.job.kind ~= "supply" then return finish(self, context, "management_disabled") end
        -- 交易仍在等放键，尚无已派发收据。撤掉订单，只交接关闭本店。
        self.job.tx, self.cycle.pending = nil, nil
        action.operation = {kind = "shop_close", npc_id = self.job.npc}
    end
    if game.character.id ~= action.character_id then return finish(self, context, "handoff_scene_changed") end
    local changed = game.world.map_id ~= action.map_id or game.world.scene_generation ~= action.scene_generation
    if self.pet_window and (changed or not pet_refuge.confirm(self.pet_window, context)) then
        -- 还未唤醒宿主。保留已消费回执对应的下一步，让主控恢复调度并重新避险。
        self.handoff, self.pet_window.request, self.pet_window.landing = nil, nil, nil
        return
    end
    if changed then return finish(self, context, "handoff_scene_changed") end
    if relocate(self.job, game.scene) then return finish(self, context, "relocate") end
    local waiting = context.tick.control_release_pending
    for _, entry in pairs(sessions) do
        if entry.session_id then
            local status = context.tick.session_status(entry.session_id)
            if not status then return finish(self, context, "session_unknown") end
            if status.status == "running" or status.status == "starting" then
                if not entry.stopping then
                    local ok = context.plugins.stop(entry.session_id, "agent_handoff")
                    if not ok then return finish(self, context, "plugin_stop_failed") end
                    entry.stopping = true
                end
                waiting = true
            elseif not status.control_released then
                waiting = true
            end
        end
    end
    if waiting then return end
    usage.flush(self.usage)
    local kind = action.operation.kind
    if kind == "shop_buy_equipment" then
        local reason = trade.stage(self, context, action.operation)
        if reason then return finish(self, context, reason) end
    elseif kind == "gacha" then
        local reason = gacha.stage(self, context)
        if reason then return finish(self, context, reason) end
    elseif kind == "expand" or kind == "redeem" then
        local reason = manuals.stage(self, context, action.operation)
        if reason then return finish(self, context, reason) end
    elseif self.pet_window then
        if self.job.purchase then
            local operation, reason = startup.release(self.job, game, action.operation)
            if not operation then return finish(self, context, reason) end
            action.operation, self.pet_window.operation = operation, operation
            if operation.kind == "pet_fill" and not pet.allowed(self.root, "pet_set") then
                operation.buy, self.job.startup.fill_buy = 0, 0
            end
            if operation.kind == "pet_wear_set" then
                -- 交接后主控不再运行，背包打开前仍须能发现这段时间内的击退。
                local c = game.character
                action.origin = {x = c.x, y = c.y, hp = c.hp}
            end
        elseif self.job.login_pet then
            local row = single_pet(game, self.job.login_pet)
            if not row then return finish(self, context, "pet_target_changed") end
            if row.active then return finish(self, context, "active") end
        else
            local _, id, slot = ownership(game.inventory)
            if action.operation.item_id ~= id or action.operation.slot ~= slot then
                return finish(self, context, "pet_target_changed")
            end
        end
    end
    local path = context.state.bot_root .. "/agent-operation.request"
    local file = io.open(path .. ".tmp", "wb")
    local written = file and file:write(context.tick.script_id, "\n")
    if not file or not file:close() or not written or not os.rename(path .. ".tmp", path) then
        if kind == "expand" or kind == "redeem" or kind == "gacha" then
            local _, reason = receipt_store.clear(self.root .. "/agent-" .. kind .. ".receipt.lua")
            if reason then return finish(self, context, reason) end
        end
        return finish(self, context, file and "handoff_publish_failed" or "handoff_write_failed")
    end
    action.created_ms = os.time() * 1000
    return action
end

local function observe(self, context, now, view, hunt_id)
    local game = context.game
    local has_pet = ownership(game.inventory)
    self.report.pet = self.pet.reason
    local facts = game.character.pet_care
    if facts and facts.character_id ~= game.character.id then facts = nil end
    self.report.login_hp_item, self.report.login_mp_item = facts and facts.login_hp_item, facts and facts.login_mp_item
    self.report.current_hp_item, self.report.current_mp_item = facts and facts.hp_item, facts and facts.mp_item
    self.report.active_pets = facts and facts.active_count
    if not self.catalog then return end
    local receipt = self.receipt
    local live = view or receipt and receipt.result.shop or self.live
    local shop = not (receipt and receipt.operation.kind == "shop_close") and selected_shop(self) or nil
    local demand = usage.targets(self.usage, game.character.id)
    local p = supplies.plan(game, self.catalog, has_pet, shop, live, manuals.allowed(self.root, "redeem"), demand)
    usage.observe(self.usage, game, p, self.catalog, now, hunt_id)
    p.return_fare = self.job and self.job.return_fare
    self.stock = p
    self.report.inventory_error = p.error
    -- 报告按实际消耗折算的最短续航，不用药品整堆下限或尚未兑现的充值量虚增分钟数。
    local minutes
    for _, name in ipairs({"hp", "mp", "ammo"}) do
        local role = p.roles[name]
        self.report[name .. "_have"] = role and role.have
        self.report[name .. "_target"] = role and role.target
        self.report[name .. "_low"] = role and role.low
        self.report[name .. "_backup"] = role and role.backup
        local used = demand and demand[name]
        if role and role.have and used and used > 0 and (name ~= "ammo" or demand.family == supplies.ammo_family(p.weapon_id)) then
            local duration = role.have * 120 // used
            minutes = math.min(minutes or duration, duration)
        end
    end
    self.report.hunt_seconds, self.report.hunt_minutes = demand and demand.seconds, minutes
    if p.error then
        if self.feeding then M.cancel_feed(self, context) end
        self.report.scrolls, self.shortage = nil, nil
        return
    end
    self.report.hp_item, self.report.mp_item = p.hp_item, p.mp_item
    self.report.short, self.report.scrolls = p.low, p.counts[2030000]
    self.report.food = p.roles.food and p.roles.food.have
    self.report.unpriced_groups = p.roles.ammo and p.roles.ammo.unpriced
    p.pet_hp, p.pet_mp = self.report.current_hp_item, self.report.current_mp_item
    p.pet_medicine_unknown = has_pet and (not p.pet_hp or not p.pet_mp or p.pet_hp < 0 or p.pet_mp < 0)
    commerce.plan(self, game, p, self.job)
    discard.plan(self, game, p, self.job)
    if not p.consume_cleanup then self.last_cleanup = nil end
    daily.observe(self, context, now, has_pet)
    self.shortage = config.enabled(self.root, "restock") and p.low and table.concat({
        p.map_id, p.mesos or "?", p.weapon_id or "?", p.free_slots,
        p.roles.hp and p.roles.hp.have or "?", p.roles.mp and p.roles.mp.have or "?",
        p.roles.ammo and p.roles.ammo.have or "?", self.report.food or "?",
        p.pressure or ""}, ":") or p.pressure
    if p.weapon_shop or p.weapon_in_bag then
        self.shortage = (self.shortage or "") .. (p.weapon_in_bag and ":equip:" or ":buy:")
            .. (p.weapon_in_bag or p.evaluation.starter_weapon)
    end
    if not self.shortage then self.last_shortage = nil end
end

-- 继续原目标的前提按现场重新计算。工作流在途时只展示依赖；结束后也不能靠它的成功码解锁。
function M.reconcile(self, context, wait)
    local game, now, job = context.game, context.tick.time, self.job
    local intent, queue = wait.request, self.pool
    local returning = job and (job.returning or job.kind == "hunt_return" or job.kind == "revive_return")
    local away = intent.kind ~= "follow" and game.world.map_id ~= intent.map_id
    local reason = wait.uncertain or self.trade_error or self.trade_fence and "pending_receipt"
    local action = job and not returning and job.kind
    local delay = wait.retry_at and now < wait.retry_at and "retry_pending" or nil
    local stock_reason
    if not job and not reason and wait.supply then
        if not wait.checked or now >= self.next_check then
            observe(self, context, now)
            self.next_check, wait.checked = now + 1, true
        end
        local p = self.stock
        if not p or not p.safe_to_resume then
            action = "supply"
            stock_reason = not M.can_supply(self) and "supply_catalog_unavailable" or p.error
                or not config.enabled(self.root, "restock") and "restock_disabled"
                or not p.low and "stock_unavailable" or delay
            -- 挂起时普通维护让位给原目标。可兑换指导书或已有清包需求时，先走不花金币的步骤。
            if not stock_reason and (p.mesos or 0) <= 0 and not (p.pressure and p.sales and p.sales[1])
                and not manuals.plan(self, context, p, true) then
                stock_reason = p.mesos and "insufficient_mesos" or "mesos_unavailable"
            end
        end
    end
    local settlement = pool.update(queue, "settlement", reason, 0, reason)
    local prerequisite = pool.update(queue, "upkeep", action, 20, stock_reason, settlement and settlement.id)
    if prerequisite then
        prerequisite.owner, prerequisite.running, prerequisite.kind = "continuation", job ~= nil, action
    end
    local before = prerequisite or settlement
    local back = pool.update(queue, "return_trip", away, 25,
        not config.enabled(self.root, "return_trip") and "return_disabled" or delay, before and before.id)
    if back then back.owner, back.running = "continuation", not not returning end
    local dependency = back or before
    wait.blocked_by = dependency and dependency.id
    wait.blocked = (game.shop and game.shop.open or game.dialog and game.dialog.dialog_open) and "window_blocked"
        or (self.feeding or self.gear.state.pending) and "transaction_pending" or nil
end

function M.resume_step(self, wait, goal)
    -- 只重算路线或按真实缺口重做计划，不复用旧订单、用卷或已经提交的传送点击。
    if goal.id == "upkeep" then
        M.start(self, "supply", nil, nil, wait.request.map_id)
    else
        M.start(self, wait.revive and "revive_return" or "hunt_return", nil, wait.request.map_id)
    end
    self.job.no_teleport = wait.no_teleport
    wait.checked, goal.running = nil, true
end

local function request_routes(self, context, goals, batch, quote_from)
    if not self.query then
        local state, error = query.new(context, context.game.world.map_id, goals, {batch = batch, quote_from = quote_from})
        if not state then return nil, error end
        self.query = state
    end
    local routes, reason = query.poll(context, self.query)
    if reason ~= "pending" then self.query = nil end
    return routes, reason
end

local function plan_route(self, game, target, options, no_teleport, outbound)
    -- 限时主控没有消费交接，复活返程也只走普通门。
    local normal = self and (not self.job or self.job.kind ~= "revive_return")
    options.teleport_ready = normal and config.enabled(self.root, "paid_travel") and not no_teleport
        and not (self.job and self.job.teleport_blocked)
    options.scroll_count = self and self.report.scrolls
    options.scrolls = normal and config.enabled(self.root, "scroll") and not self.scroll_used and scroll.edges or nil
    if outbound then
        if outbound.scroll_count > 0 then options.scrolls = nil end
        return route.plan(outbound.to, target, options)
    end
    return route.plan(game.world.map_id, target, options)
end

-- 地图移动和跟随用同一份候选与预算。查询归发起者，换目标或换图时可独立撤销。
function M.plan_trip(self, context, owner, target, no_teleport)
    local routes, reason = request_routes(owner, context, {target}, false)
    if not routes then return nil, reason end
    return plan_route(self, context.game, target, routes[target], no_teleport)
end

local function move(self, request)
    self.child = request
    return {kind = "move", request = request}
end

-- 去、回的门户和票价都可能不同。出发前只反查选中的店，落地后按当前场景复核。
local function reserve_return(self, context, outbound)
    local job = self.job
    local routes, reason = request_routes(self, context, {job.origin}, false, outbound and outbound.to)
    if not routes then return nil, reason end
    local options = routes[job.origin]
    local back, why = plan_route(self, context.game, job.origin, options, false, outbound)
    if not back then return nil, why end
    job.return_fare = back.mesos
    if not outbound then
        job.quoted_here = true
        job.direct_town = nil
        for _, destination in ipairs(options.teleports) do
            if destination.category == "town" and destination.map_id == job.origin and back.teleport and back.cost == 1 then
                job.direct_town = true
            end
        end
    end
    return true
end

local function travel(self, context)
    local job, game = self.job, context.game
    if not M.allowed(self) then return finish(self, context, "management_disabled") end
    if not self.plan then
        local plan, reason = M.plan_trip(self, context, self, job.target, job.no_teleport)
        if reason == "pending" then return end
        if not plan then return finish(self, context, reason) end
        self.plan = plan
    end
    if job.kind == "supply" and job.origin and job.target ~= job.origin and not job.return_fare
        and config.enabled(self.root, "return_trip") then
        local ok, reason = reserve_return(self, context, self.plan)
        if reason == "pending" then return end
        if not ok then
            if reason ~= "no_route" then return finish(self, context, reason) end
            restock.skip(self.cycle, selected_shop(self), "no_return_route")
            self.plan, job.target, job.npc, job.shop_permission = nil, nil, nil, nil
            return
        end
    end
    if job.outcome == "partial_unsafe" and not (job.direct_town and self.plan.teleport and self.plan.cost == 1) then
        return finish(self, context, job.outcome)
    end
    local result = route.step(self.plan, {map_id = game.world.map_id, scroll_count = self.report.scrolls,
        transaction = self.scroll_confirmed and "confirmed" or nil})
    self.scroll_confirmed = nil
    if result.status == "arrived" then self.plan = nil; return end
    if result.status ~= "action" then return finish(self, context, result.reason or result.status) end
    local leg = result.leg
    if leg.kind == "teleport" then
        if not config.enabled(self.root, "paid_travel") then return finish(self, context, "management_disabled") end
        return handoff(self, context, {kind = "teleport", destination = leg.to})
    elseif self.travel_menu then
        -- 不需要传送。下一拍让恢复流程收起窗口，再从实际位置查路。
        self.plan, job.close_menu = nil, true
        return
    elseif leg.kind == "portal" then
        local point = leg.portal_at[1]
        return move(self, {target_kind = "crossing", map_id = leg.from, target_map_id = leg.to,
            portal = leg.portal, x = point[1], y = point[2]})
    end
    if not config.enabled(self.root, "scroll") then return finish(self, context, "management_disabled") end
    local pending, reason = scroll.begin(context, leg)
    if not pending then return finish(self, context, reason) end
    self.scroll = pending
end

local function select_shop(self, context)
    local maps = {}
    for _, shop in ipairs(self.catalog.shops) do maps[#maps + 1] = shop.map_id end
    local routes, why = request_routes(self, context, maps, true)
    if not routes then return nil, why end
    local evaluated = {}
    for _, shop in ipairs(self.catalog.shops) do
        local id = shop.map_id
        if evaluated[id] == nil then evaluated[id] = plan_route(self, context.game, id, routes[id], self.job.no_teleport) or false end
        shop.reachable, shop.cost = not not evaluated[id], evaluated[id] and evaluated[id].cost or nil
        shop.fare = evaluated[id] and evaluated[id].mesos or nil
    end
    observe(self, context, context.tick.time)
    local store, reason
    if not self.job.weapon_only and config.enabled(self.root, "restock") then
        store, reason = restock.choose(self.cycle, self.stock, self.catalog.shops)
    end
    local shop, permission = commerce.choose(self, self.stock, store)
    self.job.shop_permission = permission
    return shop, reason
end

local function shop_target(game, npc_id)
    local found
    for _, npc in ipairs(game.scene.npcs or {}) do
        if npc.template_id == npc_id then
            if found then return nil end
            found = npc
        end
    end
    return found
end

-- 同一轮缺样共用一次观察期，窗口忙、背包和金币轮流缺读也不续期。已派发的原生交易由 trade.poll 计时。
local function shop_timeout(self, context, reason)
    local cycle, now = self.cycle, context.tick.time
    cycle.shop_wait = cycle.shop_wait or now + 2
    if now >= cycle.shop_wait then return reason end
end

local function wait_shop(self, context, reason)
    if shop_timeout(self, context, reason) then return finish(self, context, reason) end
end

local function return_from_operation(self, context)
    local receipt = self.receipt
    local job, result, op = self.job, receipt.result, receipt.operation
    if context.game.character.id ~= receipt.character_id or context.game.world.map_id ~= result.map_id
        or context.game.world.scene_generation ~= result.scene_generation then return "resume_identity_changed" end
    -- 成交后的盘点依赖原单；没读全之前不消费回执，也不改写原槽快照。
    if result.ok and result.shop and job.kind == "supply" and job.npc == op.npc_id and self.stock then
        local view, reason = trade.window(self, context, result.shop)
        if reason then return reason end
        if not view or view.busy then return shop_timeout(self, context, "shop_unconfirmed") end
        if self.stock.error == "inventory_unavailable" then return shop_timeout(self, context, self.stock.error) end
        if op.kind ~= "shop_open" and not self.stock.error and not self.stock.mesos then
            return shop_timeout(self, context, "mesos_unavailable")
        end
    end
    self.receipt = nil
    if op.kind == "dismiss_notice" then
        if op.npc_id ~= 9000066 or job.notice_generation ~= result.scene_generation then return "notice_changed" end
        self.report.notice = result.reason or result.status
        if job.kind ~= "notice" then
            io_module.event(context, "agent/notice", {status = self.report.notice, npc_id = op.npc_id, request_id = job.id})
        end
        return
    end
    if op.kind == "teleport" then
        -- 交接结束后只走余程；明确拒绝时同样不能重复点击。
        job.no_teleport = true
        if job.kind == "follow_travel" and job.previous then job.previous.no_teleport = true end
        if result.status == "blocked" then
            -- 本趟排除传送。去店前可以改选其他商店，返程和指定移动保留原目的地。
            job.teleport_blocked = true
            io_module.event(context, "agent/teleport", {status = "blocked", from = result.map_id, to = op.destination})
            if job.kind == "supply" and not job.returning then
                job.target, job.npc, job.shop_permission, job.return_fare, job.approached = nil, nil, nil, nil, nil
            end
        elseif not result.ok then
            job.uncertain = result.status == "unknown" or result.reason == "management_disabled"
            return result.reason or "teleport_rejected"
        elseif result.map_id ~= op.destination then
            return "teleport_unconfirmed"
        end
        return
    end
    if job.kind ~= "supply" or job.npc ~= op.npc_id then return "invalid_supply_resume" end
    if op.kind == "shop_close" then
        if not result.ok then return result.reason or "shop_close_failed" end
        -- 新增实例和余额已核实，关店后结清购买。后续穿戴有自己的收据，不再占用交易。
        if job.purchased_ref then
            local reason = commerce.finish_purchase(self)
            if reason then return reason end
        end
        -- 只为扩格而关窗时没有订货。扩格完成或明确拒绝后都按现有容量重新选店。
        if not job.full_shop then restock.skip(self.cycle, {map_id = job.target, npc_id = job.npc}, "visited") end
        job.target, job.npc, job.approached, job.no_teleport = nil, nil, nil, nil
        return
    end
    if not self.stock or self.stock.error then return self.stock and self.stock.error or "supply_catalog_unavailable" end
    if op.kind == "shop_buy_equipment" then
        local reason = commerce.confirm_purchase(self, context, receipt)
        io_module.event(context, "agent/trade", {kind = op.kind, status = reason or result.status, item_id = op.item_id,
            slot = result.slot, count = 1, cost = op.unit_price})
        if reason then return reason end
    elseif op.kind == "shop_recharge" or op.kind == "shop_buy_group" then
        job.tx.slots_before = {}
        for slot, id, quantity in job.tx.groups_before:gmatch("(%d+):(%d+):(%d+);") do
            job.tx.slots_before[tonumber(slot)] = {item_id = tonumber(id), quantity = tonumber(quantity)}
        end
        job.tx.groups_before = nil
        self.cycle.character_id = job.tx.character_id
        self.cycle.pending, job.tx = job.tx, nil
        if not result.ok then
            restock.reject(self.cycle, result.reason)
            if op.kind == "shop_recharge" and result.reason == "shop_recharge_rejected" then
                -- 现场已确认没有点过充值行。切页、滚动、原槽等本端失败不能靠换城修复。
                job.recharge_blocked = result.cause or result.reason
                self.cycle.recharge_blocked = job.recharge_blocked
                io_module.event(context, "agent/trade", {kind = op.kind, status = "rejected", slot = op.slot,
                    item_id = op.item_id, reason = job.recharge_blocked})
            else
                job.close = true
            end
        else
            local ok, reason = restock.confirm(self.cycle, self.stock)
            if not ok then return reason end
            if op.kind == "shop_buy_group" then job.new_groups = self.cycle.new_groups end
        end
    elseif op.kind == "shop_open" and result.reason == "dialog_blocks_shop_open" and context.game.dialog.dialog_open then
        -- 在交接放键之后才弹出的窗口；宿主已确认没有发出开店动作。
        job.approached = nil
        return
    elseif op.kind ~= "shop_open" or not result.ok then
        return result.reason or "shop_open_failed"
    end
    self.live = result.shop
    if not self.live then return result.shop_error or "shop_unconfirmed" end
    if result.quote_error then job.weapon_issue = result.quote_error end
    job.shop_permission = nil -- 已经进店；每笔交易单独授权，不妨碍关店。
    self.shop_identity = {character = receipt.character_id, map = result.map_id, scene = result.scene_generation}
    local shop = op.kind == "shop_open" and selected_shop(self)
    if shop and shop.accepts and shop.accepts[1] then job.gear_checked = true end
end

local function supply_manuals(self, context)
    local p, job = self.stock, self.job
    local book = (not job or not job.manual_attempted) and (p.counts[2430033] or 0) > 0 and manuals.allowed(self.root, "redeem")
    local space = job and job.full_shop and not job.expand_attempted
    if not book and not space then return end
    -- 到店重选时，不按单店货单估计开书后的余量，和放键时的全局盘点保持一致。
    if job and job.target then
        p = supplies.plan(context.game, self.catalog, false, nil, nil, true, p.demand)
        p.return_fare = job.return_fare
    end
    return manuals.plan(self, context, p, true)
end

local function supply_step(self, context)
    local job, p, game = self.job, self.stock, context.game
    if job.service_error then return finish(self, context, job.service_error) end
    if not M.can_supply(self) then return finish(self, context, "supply_catalog_unavailable") end
    local view, window_error
    if self.live then
        self.report.supply = "shopping"
        view, window_error = trade.window(self, context)
        if window_error then return finish(self, context, window_error) end
        if not view or view.busy then return wait_shop(self, context, "shop_unconfirmed") end
        self.live.busy = view.busy
        observe(self, context, context.tick.time, view)
        p = self.stock
        if p.error == "inventory_unavailable" then return wait_shop(self, context, p.error) end
    end
    if not p or p.error then return finish(self, context, p and p.error or "supply_catalog_unavailable") end
    if job.equip_error then return finish(self, context, job.equip_error) end
    if job.purchased_ref and not job.target then
        if not job.equipped and not job.equip_skipped then return end -- 关店后由主控核实新购实例。
        job.purchased_ref, job.equipped, job.equip_skipped, job.sales_done = nil, nil, nil, true
        observe(self, context, context.tick.time)
        p = self.stock
        if p.error then return finish(self, context, p.error) end
    end
    -- 只为换装出发时，不为少一瓶药再跨城。换枪后缺弹或途中缺药则转入常规补给。
    if p.low or p.pressure then job.weapon_only = nil end
    local restocking = not job.weapon_only and config.enabled(self.root, "restock")
    if not job.manual_only and not job.returning and not self.live and not self.query then
        local handled, reason = discard.step(self, context)
        if reason then return finish(self, context, reason) end
        if handled then return end
    end
    local service = restocking and not job.target and not self.query and supply_manuals(self, context)
    if service then
        if service.kind == "redeem" then job.manual_attempted = true else job.expand_attempted = true end
        return handoff(self, context, service)
    end
    if job.full_shop and not job.target and not self.query then
        -- 关店后条件变化，无须或不能扩格时不重复关店。
        job.full_shop, job.expand_attempted = nil, true
    end
    -- 跟随只为宠物换药暂停，不拿未达采购目标但够用的库存当作出门理由。
    if job.manual_only then return finish(self, context, "complete") end
    local ammo = p.roles.ammo
    if ammo and ammo.family and not job.family then
        job.needs_groups, job.family, job.new_groups = true, ammo.family, ammo.missing_groups
        -- 先补药再换枪时，已去过的药店可能也是唯一弹药店。只在首次出现子弹需求时重选一次。
        if ammo.family == 233 and not ammo.safe then
            for _, shop in ipairs(self.catalog.sold[2330000] or {}) do
                local key = shop.map_id .. ":" .. shop.npc_id
                if job.visited[key] == "visited" then job.visited[key] = nil end
            end
        end
    end
    if job.needs_groups then
        if not ammo or job.family ~= ammo.family then return finish(self, context, "weapon_changed") end
        self.cycle.family, self.cycle.new_groups = job.family, job.new_groups
        self.cycle.character_id = p.character_id
    end
    if not job.target then
        local shop, reason
        if p.weapon_shop then job.weapon_target = p.evaluation.starter_weapon end
        -- 满包也可能去安全店图扩格、原槽充值或补入已有堆。
        local possible = restocking and p.free_slots == 0 and manuals.can_expand(self, context, p)
        for _, order in ipairs(restocking and p.orders or {}) do
            if order.kind == "recharge" or p.free_slots > 0 then possible = true; break end
            if order.kind == "buy" and order.stack_max then
                for _, row in pairs(p.slots) do
                    if row.item_id == order.item_id and row.quantity and row.quantity < order.stack_max then
                        possible = true
                        break
                    end
                end
            end
        end
        if commerce.needs_shop(self, p) or (possible and (p.mesos or 0) > 0 and not job.out_of_budget) then
            shop, reason = select_shop(self, context)
            if reason == "pending" then return end
            p = self.stock
        end
        if not shop then
            if reason and reason ~= "partial" and reason ~= "complete" then return finish(self, context, reason) end
            job.outcome = p.complete and "complete" or (p.safe_to_resume and "partial_safe" or "partial_unsafe")
            if job.weapon_target then
                if p.weapon_id == job.weapon_target or p.evaluation and p.evaluation.weapon_ready then
                    job.weapon_issue = nil
                else
                    job.weapon_issue = job.weapon_issue or self.report.trade_rejected or "weapon_not_equipped"
                    if job.outcome == "complete" then job.outcome = "partial_safe" end
                end
            end
            -- 不足安全量时只允许直达原城镇，抵达也不能恢复战斗或跟随。
            if not job.origin or game.world.map_id == job.origin or not p.safe_to_resume and not job.direct_town then
                return finish(self, context, job.outcome)
            end
            if not config.enabled(self.root, "return_trip") then return finish(self, context, "management_disabled") end
            job.returning, job.target = true, job.origin
            return
        end
        job.target, job.npc = shop.map_id, shop.npc_id
        -- 下一家店可能只有去程预算。尚未离开时仍保留本图已确认的直返选项。
        job.return_fare, job.quoted_here = nil, nil
        self.report.supply = "travel"
    end
    if game.world.map_id ~= job.target then return travel(self, context) end
    self.plan = nil
    if job.returning then return finish(self, context, job.outcome) end
    if not self.live then
        if job.origin and job.target ~= job.origin and not job.quoted_here and config.enabled(self.root, "return_trip") then
            local ok, reason = reserve_return(self, context)
            if reason == "pending" then return end
            if not ok then return finish(self, context, reason) end
        end
        -- 背包已有武器时只借用安全店图。换装后重算弹药，不开无用窗口，也不把该店记为已访问。
        if job.shop_permission == "equip" then
            if not job.before_shop_until then
                job.before_shop_until, self.gear.next_check = context.tick.time + 2, 0
                return
            end
            job.before_shop_until, job.target, job.npc, job.shop_permission = nil, nil, nil, nil
            if p.weapon_in_bag then return finish(self, context, "equip_unavailable") end
            return
        end
        local npc = shop_target(game, job.npc)
        if not npc or not npc.object_id or not npc.x or not npc.y then return finish(self, context, "npc_unavailable") end
        local c = game.character
        if (c.x - npc.x)^2 + (c.y - npc.y)^2 > 100^2 then
            if job.approached then return finish(self, context, "npc_out_of_range") end
            -- NPC 可能站在柜台上。选可在交互距离内落脚的平台，不要求角色跳上柜台。
            local scene = context.scene and context.scene.terrain
            local graph = movement_graph.build(scene, game.world.map_id)
            if not graph then return finish(self, context, "terrain_unavailable") end
            if not c.on_ground then return end
            if not c.movement then return finish(self, context, "movement_unavailable") end
            local from = terrain.platform_at(graph, c.x, c.y, graph.model.stand_height)
            local points = terrain.approach_points(graph, npc.x, npc.y, 100, 10)
            local platforms = {}
            for index in pairs(points) do platforms[index] = true end
            local path, reason, target = terrain.plan(graph, from, nil, {target_platforms=platforms,
                speed=c.movement.max_speed, max_jump_height=c.movement.max_jump_height, start_x=c.x,
                allow_overhead_drop=true, allow_walkoff_drop=true, action_penalty=0.75, current_attributes=true})
            if not path or not points[target] then return finish(self, context, reason or "npc_stand_unavailable") end
            job.approached = true
            return move(self, {target_kind = "point", x = points[target].x, y = points[target].y, tolerance = 10})
        end
        -- 野外不能开书时，等到店落地、问完回程价后再查，避免在商店已打开后才发现可兑换。
        if restocking and not job.manual_attempted and (p.counts[2430033] or 0) > 0 and manuals.allowed(self.root, "redeem") then
            if not c.on_ground and not c.on_rope then return end
            local op = supply_manuals(self, context)
            if op and op.kind == "redeem" then
                job.manual_attempted = true
                job.target, job.npc, job.shop_permission, job.approached, job.no_teleport = nil, nil, nil, nil, nil
                return handoff(self, context, op)
            end
        end
        -- 到店有升级时，最多等两秒让角色落地、背包解忙。没有升级或不安全就直接继续。
        if not job.before_shop_until and not context.handoff_idle and config.enabled(self.root, "equip") then
            job.before_shop_until, self.gear.next_check = context.tick.time + 2, 0
            return
        end
        job.before_shop_until = nil
        return handoff(self, context, {kind = "shop_open", npc_id = job.npc, object_id = npc.object_id})
    end
    local shop = selected_shop(self)
    if not shop then return finish(self, context, "shop_unconfirmed") end
    -- 单独清包或购装不会走 restock.step 的余额检查。
    if not restocking and not job.close and not p.mesos then return wait_shop(self, context, "mesos_unavailable") end
    local op, sale = commerce.order(self, shop, false)
    local tx = restocking and not op and not job.close and restock.step(self.cycle, p, shop, view,
        manuals.can_expand(self, context, p))
    if tx and tx.kind == "wait" then return wait_shop(self, context, tx.reason) end
    self.cycle.shop_wait = nil
    if tx and tx.kind == "expand" then
        job.full_shop = true
        return handoff(self, context, {kind = "shop_close", npc_id = job.npc})
    end
    if tx and tx.kind == "buy" then
        op = {kind = "shop_buy", npc_id = job.npc, item_id = tx.item_id,
            count = tx.count, unit_price = tx.cost // tx.count}
    end
    if op then
        local reason = trade.submit(self, context, op, view, sale)
        if reason then return finish(self, context, reason) end
        return
    end
    if tx and (tx.kind == "recharge" or tx.kind == "buy_group") then
        -- 原生终态有节点上限且会把数字键转成字符串。只携带同类组的紧凑快照。
        local groups = {}
        for slot, item in pairs(tx.slots_before) do
            if item.item_id // 10000 == job.family then
                if not item.quantity then return finish(self, context, "group_unavailable") end
                groups[#groups+1] = ("%d:%d:%d;"):format(slot, item.item_id, item.quantity)
            end
        end
        tx.groups_before, tx.slots_before = table.concat(groups), nil
        job.tx = tx
        return handoff(self, context, {kind = "shop_" .. tx.kind, npc_id = job.npc, item_id = tx.item_id,
            capacity = tx.target, cost = tx.cost, slot = tx.slot, quantity = tx.slot and tx.quantity_before or nil})
    end
    if tx and tx.kind == "hold" then return finish(self, context, tx.reason) end
    local purchase = commerce.order(self, shop, true, view)
    if purchase then return handoff(self, context, purchase) end
    for _, reason in pairs(self.cycle.reasons) do
        if reason == "insufficient_mesos" then job.out_of_budget = true end
    end
    job.close = nil
    return handoff(self, context, {kind = "shop_close", npc_id = job.npc})
end

local function prepare_wear(self, context)
    local wear, reason, missing = startup.resume_wear(self.job, context.game, pet.allowed(self.root, "pet_set") and 1 or 0)
    self.job.pet_missing = missing
    if not wear then return finish(self, context, reason or "active") end
    self.job.purchase = true
    return wear
end

local function check_pet(self, context, busy)
    local game = context.game
    local owned, id, slot = ownership(game.inventory)
    if self.receipt then
        if self.job.purchase then
            local next_op, reason = settle_pet(self, context)
            return next_op or finish(self, context, reason or "purchase_unconfirmed")
        end
        local receipt = self.receipt
        self.receipt = nil
        local op, result = receipt.operation, receipt.result
        if receipt.character_id ~= game.character.id or result.map_id ~= game.world.map_id
            or result.scene_generation ~= game.world.scene_generation then
            return finish(self, context, "pet_target_changed")
        end
        if op.item_id ~= id or op.slot ~= slot then return finish(self, context, "pet_target_changed") end
        if not result.ok or (result.status ~= "active" and result.status ~= "stored") then
            self.report.pet_cause = result.cause
            return finish(self, context, result.reason or "summon_unconfirmed")
        end
        if op.kind ~= "pet_check" and op.kind ~= "pet_login" and op.kind ~= "pet_summon" then
            return finish(self, context, "pet_target_changed")
        end
        if self.job.login_pet then
            local row = single_pet(game, self.job.login_pet)
            if not row then return finish(self, context, "pet_target_changed") end
            if row.active ~= (result.status == "active") then return finish(self, context, "summon_unconfirmed") end
        end
        if result.status == "active" then
            if self.job.previous then return finish(self, context, "active") end -- 续穿留给日常检查。
            self.job.login_pet = nil
            return prepare_wear(self, context)
        end
        if op.kind == "pet_summon" then return finish(self, context, "summon_unconfirmed") end
        local action = pet.step(self.pet, {owned = owned, pet_id = id, active = false})
        if action and action.kind == "summon" then
            return {kind = "pet_summon", item_id = id, slot = slot}
        end
        return finish(self, context, self.pet.reason)
    end
    local facts = game.character.pet_care
    local inspect_locker = not owned and facts and facts.character_id == game.character.id and facts.inventory_complete
        and facts.pets and #facts.pets == 0 and facts.active_count == 0
        and game.inventory.status == "ok" and game.inventory.checksums_valid
    if inspect_locker and not pet.allowed(self.root, "pet_set") then return end
    if (not inspect_locker and (not id or not slot)) or not context.agent_maintenance then
        pet.step(self.pet, {owned = owned})
        self.report.pet = self.pet.reason
        io_module.event(context, "agent/pet", {reason = self.pet.reason})
    elseif not busy and not game.world.dead and game.character.hp ~= 0
        and (not (game.dialog and game.dialog.dialog_open) or (context.agent_login and game.dialog.npc_id == 9010000))
        and not (game.shop and game.shop.open) then
        self.job = {kind = "pet", auto = true}
        if inspect_locker then
            self.job.purchase = true
            local op, reason = startup.begin(self.job, game, context.agent_login)
            return op or finish(self, context, reason)
        end
        -- 已有宠物可直接由本角色实时快照核对。不要为了只读检查先在野图移动或打开装备页。
        local row = single_pet(game)
        if row and not row.active then
            self.job.login_pet = login_pet(game, row)
        elseif row and not (game.dialog and game.dialog.dialog_open) then
            return prepare_wear(self, context)
        end
        return {kind = context.agent_login and "pet_login" or "pet_check", item_id = id, slot = slot}
    end
end

-- 在推进跟随前处理。跟随可以一直不结束，不能等请求消失或已追到目标才检查。
local function follow_pet(self, context, request)
    local target, game = request.login_pet, context.game
    if self.job or self.suppress or self.feeding or self.pet.done and not target or not game.world.ready then return end
    local row, missing = single_pet(game, target)
    local reason
    if not config.enabled(self.root, "pet") then
        if not target then return end
        reason = "management_disabled"
    elseif not row then
        if not target or missing then return end
        reason = "pet_target_changed"
    elseif row.active then
        reason = "active"
    else
        local op = {kind = "pet_summon", item_id = row.item_id, slot = row.slot}
        local window = {operation = op, character_id = game.character.id}
        request.login_pet, self.pet = nil, pet.new()
        return {kind = "start_pet", job = {kind = "pet", auto = true, login_pet = target or login_pet(game, row)},
            window = window}
    end
    request.login_pet = nil
    self.pet.done, self.pet.reason, self.report.pet = true, reason == "active" and "pet_fill_pending" or reason, reason
    self.restocked = reason == "active"
    io_module.event(context, "agent/pet", {status = reason, automatic = true})
end

-- 已经进店的日常只续穿。登录时因跟随或临时窗口让出的查箱，在安全空档按现物重算。
-- 新会话从首次观察重新计时，补给、领奖的交接不会让未决变成可重试。
local function check_wear(self, context, now)
    self.next_wear = now + 10
    local game = context.game
    local job = {kind = "pet", auto = true, purchase = true, upkeep = true}
    local buy = self.pet.reason == "pet_fill_pending" and (pet.allowed(self.root, "pet_set") and 1 or 0) or nil
    local op, status, missing = startup.resume_wear(job, game, buy)
    if status == "equipment_partial" or status == "ready" then
        self.report.pet_missing, self.pet.reason, self.report.pet = missing, status, status
    end
    if not op then return end
    local window = {operation = op, character_id = game.character.id}
    if not pet_refuge.confirm(window, context) then return end
    -- 有人正在看背包、装备或技能时不抢焦点；实际穿戴前宿主仍会核对全部窗口及遮挡。
    local ui = game.ui
    if not ui or ui.status ~= "ok" or not ui.windows then return end
    for _, win in ipairs(ui.windows) do
        local kind = win.vtables and win.vtables[1]
        if win.inventory or win.skills or kind == "0xb389e8" or kind == "0xb38a70" then return end
    end
    return {kind = "start_wear", job = job, window = window}
end

-- 探索任务可在传送已经成交、原脚本中心已退出后弹出说明页。它不是第二个目标。
-- 仅切换当前任务的执行步骤，不重发已经确认的跨图事务。按钮位置由宿主在放键后复核。
local function notice_page(dialog)
    return dialog.npc_id == 9000066 and dialog.dialog_type == 0 and dialog.script_dialog_open == false
        and dialog.registered_talk_count == 1 and dialog.focused_talk_dialog_open == true
        and dialog.choices and #dialog.choices == 0 and dialog.lines and #dialog.lines > 0
end

-- 传送步骤可以直接使用当前菜单；其他行程到确实需要操作时再报告阻塞。
function M.claim_menu(self, context)
    local job = self.job
    if job and job.target and job.target ~= context.game.world.map_id
        and (job.kind == "move" or job.kind == "supply" or job.kind == "follow_travel")
        and not (job.close_menu or job.no_teleport or job.teleport_blocked or self.child or self.scroll) then
        self.travel_menu = true
    end
end

function M.pause_route(self)
    if self.query then query.cancel(self.query); self.query = nil end
    self.plan, self.scroll, self.scroll_confirmed = nil, nil, nil
    if self.pet_window then self.pet_window.scroll = nil end
end

local function wait_dialog(self, context)
    local job, game, now = self.job, context.game, context.tick.time
    local dialog, world = game.dialog, game.world
    if self.travel_menu then return end
    if not (dialog and dialog.dialog_open) then job.close_menu = nil end
    local waiting = self.dialog_wait
    if waiting and (game.character.id ~= waiting.character or world.map_id ~= waiting.map
        or world.scene_generation ~= waiting.generation) then
        return finish(self, context, "dialog_scene_changed")
    end
    if not (dialog and dialog.dialog_open) then
        if waiting then
            self.dialog_wait, self.report.waiting_dialog = nil, nil
            observe(self, context, now)
        end
        if job.kind == "notice" then return finish(self, context, "dismissed") end
        return
    end
    if not waiting then
        M.pause_route(self)
        self.dialog_wait = {character = game.character.id, generation = world.scene_generation,
            map = world.map_id, since = now}
        self.report.waiting_dialog = dialog.npc_id or true
        waiting = self.dialog_wait
    end
    if not self.live and not (game.shop and game.shop.open) and notice_page(dialog)
        and job.notice_generation ~= world.scene_generation then
        job.notice_generation, self.notice_generation = world.scene_generation, world.scene_generation
        job.approached = nil
        return handoff(self, context, {kind = "dismiss_notice", npc_id = 9000066})
    end
    -- 无法辨认、存在选项或结束未确认时，只观察，不盲点、不无限占用原任务。
    if now - waiting.since >= 10 then
        local reason = self.report.notice
        if reason ~= "agent_notice_rejected" and reason ~= "agent_notice_unconfirmed" then reason = "dialog_timeout" end
        return finish(self, context, reason)
    end
    return {kind = "wait"}
end

-- 同拍先登记所有独立需求。等待只记需求，商店、实例和要买的数量不在这里预订。
function M.offer(self, context, world, request, busy)
    local now, game = context.tick.time, context.game
    self.busy = busy
    local queue, kind = self.pool, request and request.kind
    local revision = config.revision(self.root)
    if revision ~= self.revision then self.revision, self.next_check = revision, 0 end
    local observed = self.feeding or now >= self.next_check or self.restocked
    if observed then
        local hunting = kind == "hunt" and not busy and not self.suppress
        observe(self, context, now, nil, hunting and request.request_id or nil)
        self.next_check = now + 1
    end
    local dialog = game.dialog
    if not (dialog and dialog.dialog_open) then self.notice_generation = nil end
    local blocked = busy and "activity_busy" or self.suppress and "suppressed" or self.feeding and "feeding"
        or (game.world.dead or game.character.hp == 0) and "character_dead"
    local window = dialog and dialog.dialog_open or game.shop and game.shop.open
    local pet_enabled = config.enabled(self.root, "pet")
    if self.suppress and self.pet.reason == "pet_fill_pending" then
        self.pet.reason, self.report.pet = "cancelled", "cancelled"
    end
    local guide = context.agent_login and dialog and dialog.npc_id == 9010000
    local login = pet_enabled and not self.pet.done and not kind
    local facts = game.character.pet_care
    local locker = login and facts and facts.inventory_complete and facts.active_count == 0 and facts.pets
        and #facts.pets == 0 and not ownership(game.inventory)
    pool.update(queue, "pet", login, 45, blocked or window and not guide
        or locker and not pet.allowed(self.root, "pet_set") and "purchase_disabled")
    local follow_pet = kind == "follow" and (request.login_pet or pet_enabled and not self.pet.done)
    local waiting_pet
    if follow_pet and pet_enabled and not blocked and not window then
        local row, missing = single_pet(game, request.login_pet)
        if not row and (not request.login_pet or missing) then waiting_pet = "pet_unavailable"
        elseif row and not row.active and request.login_pet then
            local window = {operation = {kind = "pet_summon", item_id = row.item_id, slot = row.slot}, character_id = game.character.id}
            if not pet_refuge.can_resume(self, context, world, window) then waiting_pet = "waiting_safe" end
        end
    end
    pool.update(queue, "follow_pet", follow_pet, 45, blocked or window or waiting_pet)
    if pet_enabled and self.pet.done then self.next_wear = self.next_wear or now + 10 end
    local status = self.pet.reason
    local wearable = status == "active" or status == "ready" or status == "equipment_partial"
        or status == "pet_wear_rejected" or status == "pet_purchase_rejected" or status == "pet_fill_pending"
        or status == "wear_observed"
    pool.update(queue, "wear", pet_enabled and self.pet.done and wearable and now >= self.next_wear, pool.BACKGROUND, blocked or window)

    -- 三格只预警。真满、缺药或装备不合用时共用一次行程，不能让每次捡物都抢走战斗。
    local stock = self.stock
    if self.deferred_restock and (kind ~= "hunt" or not self.shortage or not stock.low
        or not stock.safe_to_resume or self.deferred_restock ~= (stock.pressure or "")) then self.deferred_restock = nil end
    local defer = kind == "hunt" and stock and stock.pressure and not stock.full_cleanup
        and not (stock.low and config.enabled(self.root, "restock") or stock.weapon_shop or stock.weapon_in_bag)
    self.report.cleanup_deferred = defer or nil
    local following = kind == "follow" and config.enabled(self.root, "restock") and M.can_supply(self)
    local op, for_pet
    if (observed or queue.goals.manuals) and not blocked and not self.trade_error and (not kind or following) then
        op, for_pet = manuals.plan(self, context, stock, following)
        if following and not for_pet then op = nil end
    end
    local clean_first = op and op.kind == "expand" and stock.consume_cleanup and stock.consume_cleanup ~= self.last_cleanup
    local needs = not self.deferred_restock and self.shortage and self.shortage ~= self.last_shortage
    local supply = M.can_supply(self) and (clean_first and (stock.mesos ~= nil or stock.discard)
        or needs and ((stock.mesos or 0) > 0 or stock.pressure or stock.weapon_in_bag
            or config.enabled(self.root, "restock") and supply_manuals(self, context)))
    pool.update(queue, "supply", supply, stock and stock.low and not stock.safe_to_resume and 20 or pool.NORMAL,
        blocked or window and "window_open" or self.trade_error or defer and not clean_first and "cleanup_deferred")
    -- 兑换会改变药栏选择。补给内部也先兑换；能先清包时不为扩格付费。
    pool.update(queue, "manuals", op and not clean_first, op and op.kind == "redeem" and 50 or 90, window)
    if self.suppress then self.suppress, self.last_shortage = nil, self.shortage end
    return op
end

function M.dispatch(self, context, request, goal, op)
    local id = goal.id
    if goal.owner == "medicine" then return daily.step(self, context, id) end
    pool.remove(self.pool, id)
    if id == "follow_pet" then return follow_pet(self, context, request) end
    if id == "pet" then
        local result = check_pet(self, context, false)
        if result and result.kind == "finish" then return result end
        if result then self.pet_window = {operation = result, character_id = context.game.character.id} end
    elseif id == "wear" then
        return check_wear(self, context, context.tick.time)
    elseif id == "supply" then
        return {kind = "start_supply"}
    elseif id == "manuals" then
        local trip = self.pool.goals.supply
        if op.kind == "redeem" and (request or trip and not trip.blocked and config.enabled(self.root, "restock")) then
            return {kind = "start_supply", manual_only = not trip or trip.blocked and true or nil}
        end
        self.job = {kind = op.kind, auto = true}
        return handoff(self, context, op)
    end
end

function M.step(self, context, status, scheduler)
    local now, game = context.tick.time, context.game
    if M.trading(self) then
        -- 等待成交时只盘点，不推进喂食、配置药栏或选购下一件。
        local has_pet = ownership(game.inventory)
        self.stock = supplies.plan(game, self.catalog, has_pet, nil, nil, nil, self.stock.demand)
        local poll = self.trade_fence.operation.kind == "drop_item" and discard.poll or trade.poll
        local done, reason = poll(self, context)
        if done and reason then
            game.player.stop("owned")
            return finish(self, context, reason)
        end
        return
    end
    local owner = self.shop_identity
    if owner and (not game.world.ready or owner.character ~= game.character.id or owner.map ~= game.world.map_id
        or owner.scene ~= game.world.scene_generation) then return finish(self, context, "trade_identity_changed") end
    if not game.world.ready or not game.character.id then
        if self.feeding then M.cancel_feed(self, context) end
        return
    end
    if self.job and self.job.kind == "gacha" then
        local reason = gacha.plan(self, context)
        if reason then return finish(self, context, reason) end
        return handoff(self, context, {kind = "gacha", pool = self.job.pool})
    end
    if self.job and self.child then
        if not M.allowed(self) then return finish(self, context, "management_disabled") end
        if not status or status.request_id ~= self.child.request_id then return end
        if status.state == "failed" and status.reason == "dialog_open" then
            -- movement 确认尚未触发门户才会交还。释放旧的接近点，从当前位置重新计算。
            self.job.approached, self.plan = nil, nil
        elseif status.state == "failed" or status.state == "cancelled" then
            -- 整段过门预算用尽且仍在原图，可结束这轮清包。途中或返程失败交回主控重新选路。
            local job, world = self.job, game.world
            local wait = context.state.agent_manager.suspended
            local previous = wait and wait.request
            if status.state == "failed" and status.reason == "portal_timeout" and self.child.target_kind == "crossing"
                and job.kind == "supply" and job.auto and not job.returning and previous and previous.kind == "hunt"
                and job.origin == world.map_id and previous.scene_generation == world.scene_generation
                and previous.character_id == game.character.id and config.enabled(self.root, "hunt")
                and not self.trade_fence and not self.trade_error and not self.shop_identity and not self.receipt then
                observe(self, context, now)
                if self.stock and not self.stock.error and self.stock.safe_to_resume then
                    job.travel_error = status.reason
                    return finish(self, context, "partial_safe")
                end
            end
            return finish(self, context, status.reason or status.state)
        elseif status.state ~= "done" then return end
        self.child = nil
    end
    local revision = config.revision(self.root)
    if revision ~= self.revision then
        self.revision, self.next_check = revision, 0
    end
    if not self.shop_identity and (self.feeding or now >= self.next_check or self.receipt or self.restocked
        or self.job and not self.stock) then
        observe(self, context, now)
        self.next_check = now + 1
        if self.feeding then return end
    end
    if self.pet_window and self.receipt then
        local reason = return_from_operation(self, context)
        if reason then return finish(self, context, reason) end
    end
    local pet_enabled = config.enabled(self.root, "pet")
    if not self.pet_window and not self.pet.done and self.job and self.job.kind == "pet"
        and (pet_enabled or self.receipt) then
        local result = check_pet(self, context, self.suppress)
        if result and result.kind == "finish" then return result end
        if result then self.pet_window = {operation = result, character_id = game.character.id} end
    end
    if self.pet_window then
        if not M.allowed(self) and not (self.pet_window.scroll and self.pet_window.scroll.sent) then
            return finish(self, context, "management_disabled")
        end
        -- 日常续穿只借用当前安全地面；不能因窗口或危险改变让旧任务无限等待或来回跑图。
        if self.job.upkeep and not pet_refuge.confirm(self.pet_window, context) then
            return finish(self, context, "pet_wear_rejected")
        end
        local dialog = game.dialog
        if dialog and dialog.dialog_open and notice_page(dialog) and not self.pet_window.scroll then
            -- 仅暂存尚未发出的下一步，不得重新处理商城成交回执。
            local result = wait_dialog(self, context)
            if self.handoff then
                self.job.pending_pet = self.pet_window.operation
                self.job.checked_exit = self.pet_window.checked_exit
                self.pet_window = nil
            end
            return result
        end
        local portal = pet_refuge.return_portal(self, context)
        if portal then return move(self, portal) end
        local ready, reason = pet_refuge.step(self, context, scheduler)
        if ready then return handoff(self, context, self.pet_window.operation) end
        local job, refuge = self.job, self.report.pet_refuge
        if job.login_pet and job.previous and pet_enabled and (reason == "management_disabled"
            or not reason and (refuge == "no_refuge" or refuge == "monster_unlocated"
                or game.character.on_rope and (refuge == "waiting_landing" or refuge == "clear"))) then
            -- 还没有派发召唤。让跟随带角色离开危险地面，只随最新目标传递原宠身份。
            job.previous.login_pet = job.login_pet
            return finish(self, context, "deferred")
        end
        if reason then return finish(self, context, reason) end
        return
    end
    if self.receipt and self.job.kind == "potion" then
        local receipt = self.receipt
        local op, result = receipt.operation, receipt.result
        local column = op.kind == "pet_hp" and "hp" or "mp"
        local confirmed = result.ok and result.status == "bound" and receipt.character_id == game.character.id
            and result.map_id == game.world.map_id and result.scene_generation == game.world.scene_generation
            and result.instance == op.instance and result.column == column and self.report["current_"..column.."_item"] == op.item_id
        if not confirmed and result.status ~= "rejected" then medicine.unconfirmed(self.medicine, self.job.request) end
        return finish(self, context, confirmed and "bound" or result.reason or "potion_unconfirmed")
    end
    if self.receipt then
        local reason = return_from_operation(self, context)
        if reason then return finish(self, context, reason) end
        if self.receipt then return end
    end
    local job = self.job
    if job and job.interrupt then
        if self.shop_identity then
            local view, reason = trade.window(self, context)
            if reason then return finish(self, context, reason) end
            if not view or view.busy then return wait_shop(self, context, "shop_unconfirmed") end
            return handoff(self, context, {kind = "shop_close", npc_id = job.npc})
        end
        return finish(self, context, job.interrupt)
    end
    if not job then return end
    if game.world.dead or game.character.hp == 0 then return finish(self, context, "character_dead") end
    if not (self.scroll and self.scroll.sent) and (not M.allowed(self)
        or self.scroll and not config.enabled(self.root, "scroll")) then
        return finish(self, context, "management_disabled")
    end
    if job.kind == "potion" then return handoff(self, context, job.request) end
    -- 已提交的用卷先确认落点和扣卷；未派发时可撤掉草稿，弹窗关闭后再规划。
    if self.scroll and (self.scroll.sent or not (game.dialog and game.dialog.dialog_open)) then
        if not self.scroll.sent and relocate(job, game.scene) then return finish(self, context, "relocate") end
        local phase, result = scroll.step(self.scroll, context)
        if self.scroll.sent then self.scroll_used = true end
        if phase == "failed" then return finish(self, context, result) end
        if phase ~= "confirmed" then return end
        io_module.event(context, "agent/scroll", {before = self.scroll.before, after = result, map_id = game.world.map_id})
        self.scroll, self.report.scrolls, self.next_check = nil, result, 0
        if not M.allowed(self) then return finish(self, context, "management_disabled") end
        if job.kind == "follow_travel" then return finish(self, context, "arrived") end
        self.scroll_confirmed = true
        if not (game.dialog and game.dialog.dialog_open) then return travel(self, context) end
    end
    -- 跟随只借用一个消费段。落图、被窗口打断或计划已撤销时交还找人，不能续走旧余程。
    if job.kind == "follow_travel" then
        if game.world.map_id == job.target then return finish(self, context, "arrived") end
        if not self.plan or game.dialog and game.dialog.dialog_open and not self.travel_menu then return finish(self, context, "relocate") end
    end
    if job.kind == "move" and game.world.map_id == job.target then return finish(self, context, "arrived") end
    local waiting = wait_dialog(self, context)
    if waiting then return waiting end
    if job.kind == "supply" then
        if self.trade_error then return finish(self, context, self.trade_error) end
        return supply_step(self, context)
    end
    if game.world.map_id == job.target then return finish(self, context, "arrived") end
    return travel(self, context)
end

return M
