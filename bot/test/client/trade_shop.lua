-- 正式维护包的商店交易闭环：shop_open 交接后的真实 shop_trade 成交与拒绝不重放。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

local catalog = table.concat({
    "3\t2120000\t3\t1",
    "2000001\t100\t0\t150\t0\t0\t0",
    "2000003\t100\t0\t0\t150\t0\t0",
    "2060000\t2000\t0\t0\t0\t0\t0",
    "100\t11\t1\t3\t2000001\t2000003\t2060000\t2",
    "ok\t42\t100000\t0\t0\t0\t0",
}, "\n") .. "\n"

local function run(mode)
    local c = Client.new()
    c:write("agent-supply.tsv", catalog)
    local chat = mode == "chat" or mode == "chat_idle"
    if chat or mode == "long_wait" then
        c:manage("restock", "chat", "party")
        c:allow("whisper")
    elseif mode == "returning" then
        c:manage("restock", "return_trip", "paid_travel")
    else
        c:manage("restock")
    end
    c.world.map_id, c.world.scene_generation = 100, 7
    c.character.job, c.character.mesos, c.character.mesos_checksum_valid = 300, 9000, true
    c.character.str, c.character.dex, c.character.int, c.character.luk = 30, 30, 4, 4
    c.inventory.status, c.inventory.capacities = "ok", { ["2"] = 24, ["4"] = 24 }
    c.inventory.equipped, c.inventory.unavailable = { { slot = -11, item_id = 1452000 } }, {}
    c.inventory.items = {
        { inventory_type = 2, slot = 1, item_id = 2000001, quantity = 1 },
        { inventory_type = 4, slot = 1, item_id = 4000016, quantity = 200 },
    }
    c.scene.npcs = { { template_id = 11, object_id = 55, x = 10, y = 100 } }
    c.shop = {
        status = "ok",
        open = true,
        npc_id = 11,
        busy = false,
        buy_tab_index = 0,
        window = { instance_ref = "0x500:0xaa:0x0" },
        unavailable = {},
        buy_items = {
            { index = 0, item_id = 2060000, unit_price = 1, raw_price = 1, bundle_quantity = 1 },
            { index = 1, item_id = 2000001, unit_price = 160, raw_price = 160, bundle_quantity = 1 },
        },
    }
    if mode == "long_wait" then
        c:start(true)
        c:advance(300)
        local sent = os.time() * 1000
        c.inbox = {
            { id = "supply1", sender = "Alice", channel = "whisper", text = "#补给", bytes = 5, created_ms = sent },
        }
        c:advance(300)
        c:tick(301000)
        assert(not c:read("supply/slot1.request") and c:count("whisper") == 0)
        local late = c:command("stop", { created_ms = sent - 1 })
        c.shop.open = false
        local request = c:wait(function() return c:read("supply/slot1.request") end)
        assert(c:read("queue/rejected/" .. late) == "rejected=superseded\n")
        assert(request:find("id=supply1\n", 1, true) and request:find("sender=Alice\n", 1, true))
        assert(tonumber(request:match("created_ms=(%d+)")) == os.time() * 1000 and os.time() * 1000 - sent > 300000)
        assert(c:expect("whisper").text:find("补给请求已受理", 1, true))
        return
    end
    c:allow("shop_trade")
    local live = {
        npc_id = 11,
        open = true,
        busy = false,
        buy_tab_index = 0,
        window_ref = "0x500:0xaa:0x0",
        buy_items = c.shop.buy_items,
    }
    local job = ("b"):rep(32)
    local resume = { kind = "supply", id = job, target = 100, npc = 11, pet_reason = "absent" }
    if mode == "takeover" or mode == "returning" then
        resume.id, resume.auto, resume.origin, resume.return_fare = nil, true, 200, 100
        resume.quoted_here, resume.direct_town = true, true
        resume.previous = { kind = "navigate", request_id = "old-route", command_id = "old-move" }
    end
    if mode == "returning" then
        -- 已在回程中转站落地，新补给按现图找店，不能沿用旧终态或继续向原图 200 走。
        c.shop.open = false
        resume.returning, resume.target, resume.npc, resume.outcome = true, 200, nil, "partial_safe"
        c:start({
            agent_maintenance = true,
            agent_resume = {
                character_id = 42,
                previous_session = string.rep("a", 32),
                operation = { kind = "teleport", destination = 100 },
                resume = resume,
                result = { ok = true, scene_generation = 7, map_id = 100 },
            },
        })
        local supply = c:command("supply")
        local route = c:wait(function() return c:read("agent-routes.request") end)
        assert(route:match("\tbatch\t100\n$"), route)
        assert(c:read("queue/done/" .. supply) == "ok\n" and not c:read("queue/move-results/" .. supply))
        assert(c:read("queue/move-results/old-move") == "rejected=superseded\n")
        return
    end
    c:start({
        agent_maintenance = true,
        agent_resume = {
            character_id = 42,
            previous_session = string.rep("a", 32),
            operation = { kind = "shop_open", npc_id = 11 },
            resume = resume,
            result = { ok = true, scene_generation = 7, map_id = 100, shop = live },
        },
    })
    if mode == "wallet_gap" or mode == "wallet_timeout" then
        c.character.mesos_checksum_valid = false
        c:advance(mode == "wallet_gap" and 20 or 2100)
        assert(c:count("shop_trade") == 0 and not c:read("agent-trade.receipt.lua"))
        c.character.mesos_checksum_valid = true
        if mode == "wallet_timeout" then
            c:advance(200)
            assert(c:count("shop_trade") == 0 and c:read("events.jsonl"):find("mesos_unavailable"))
            return
        end
    end
    local trade = c:expect("shop_trade")
    assert(trade.item_id == 2060000 and trade.count > 0 and trade.price == 1)
    local pending = assert(c:read("agent-trade.receipt.lua"), "派发前必须先落交易收据")
    if mode == "window_gap" or mode == "window_changed" or mode == "window_timeout" or mode == "window_late" then
        c:feedback(trade, { dispatched = true, shop_quote = 1, session_id = c.id })
        c.shop.status = "unavailable"
        c:advance(100)
        assert(c:read("agent-trade.receipt.lua") == pending and not c:read("agent-operation.request"))
        c.inventory.items[3] = { inventory_type = 2, slot = 3, item_id = trade.item_id, quantity = trade.count }
        c.character.mesos = c.character.mesos - trade.count * trade.price
        if mode == "window_timeout" then
            c:advance(1940)
            assert(c:read("events.jsonl"):find("trade_unconfirmed"))
        end
        c.shop.status = "ok"
        if mode == "window_changed" then c.shop.window.instance_ref = "0x501:0xbb:0x0" end
        if mode == "window_late" then
            c:tick(2000)
        else
            c:advance(100)
        end
        assert(c:count("shop_trade") == 1)
        -- 即使跨过等待期限，首个恢复拍有同窗、派发、原价、库存和钱包双证就可核对原单。
        if mode == "window_gap" or mode == "window_late" then
            assert(not c:read("agent-trade.receipt.lua") and c:read("events.jsonl"):find('"status":"bought"'))
        else
            assert(c:read("agent-trade.receipt.lua") == pending and not c:read("agent-operation.request"))
            local reason = mode == "window_changed" and "shop_window_changed" or "trade_unconfirmed"
            assert(c:read("events.jsonl"):find(reason))
        end
    elseif mode == "takeover" then
        local supply = c:command("supply")
        c:advance(200)
        assert(c:read("queue/done/" .. supply) == "ok\n")
        assert(c:read("queue/move-results/old-move") == "rejected=superseded\n")
        assert(c:read("agent-trade.receipt.lua") == pending and c:count("shop_trade") == 1)
        c:feedback(trade, { effect = "rejected", reason = "shop_item_changed", session_id = c.id })
        c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
        local close = c:session(c.id).return_value
        assert(close.operation.kind == "shop_close" and c:count("shop_trade") == 1)
        local next_job = close.resume
        assert(next_job.id == supply and not next_job.auto and not next_job.previous)
        assert(
            not next_job.origin and not next_job.return_fare and not next_job.quoted_here and not next_job.direct_town
        )
    elseif mode == "reject" then
        c:feedback(trade, { effect = "rejected", reason = "shop_item_changed", session_id = c.id })
        c:advance(100)
        assert(c:count("shop_trade") == 1, "拒绝后不能重放同一笔")
        assert(not c:read("agent-trade.receipt.lua"), "拒绝回执后必须撤下收据")
    elseif mode == "stop" or mode == "stop_unknown" then
        c:feedback(trade, { dispatched = true, shop_quote = 1, session_id = c.id })
        c.inventory.items[#c.inventory.items + 1] =
            { inventory_type = 2, slot = 3, item_id = trade.item_id, quantity = trade.count }
        local stop = c:command("stop", { session_id = c.id, character_id = 42 })
        c:advance(500)
        assert(c:read("state.json"):find('"pending_command_id":"' .. stop .. '"'))
        assert(c:read("state.json"):find('"activity":{"kind":"maintenance","phase":"paused"}', 1, true))
        assert(not c:read("queue/done/" .. stop) and not c:read("queue/rejected/" .. stop))
        assert(not c:session(c.id).control_released and c:read("agent-trade.receipt.lua") == pending)
        if mode == "stop" then
            c.character.mesos = c.character.mesos - trade.count * trade.price
            assert(c:expect("release").token == trade.token)
            assert(not c:read("queue/done/" .. stop), "撤槽提交不能代替放键确认")
            c:wait(function() return c:read("queue/done/" .. stop) == "ok\n" end)
            assert(c:session(c.id).control_released and not c:read("agent-trade.receipt.lua"))
            c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
            assert(c:session(c.id).return_value.operation.kind == "shop_close")
        else
            c:advance(2200)
            assert(c:read("queue/rejected/" .. stop) == "rejected=trade_unconfirmed\n")
            assert(not c:read("queue/done/" .. stop) and not c:read("agent-operation.request"))
            assert(c:read("agent-trade.receipt.lua") == pending)
        end
        assert(c:count("shop_trade") == 1)
    elseif mode == "unknown" then
        c:feedback(trade, { dispatched = true, shop_quote = 1, session_id = c.id })
        -- 定向停手不拥有补给作业，不能撤销在途交易。
        local stop = c:command("stop", { if_request_id = job, session_id = c.id, character_id = c.character.id })
        c:advance(300)
        assert(c:read("queue/rejected/" .. stop) == "rejected=target_changed\n")
        c:advance(2200)
        assert(c:count("shop_trade") == 1, "未确认超时不能重放同一笔")
        assert(c:read("agent-trade.receipt.lua") == pending, "未确认必须保留收据防止重放")
        assert(c:read("state.json"):find("trade_unconfirmed", 1, true), "必须报告未确认")
    else
        c:feedback(trade, { dispatched = true, shop_quote = 1, session_id = c.id })
        c.inventory.items[#c.inventory.items + 1] =
            { inventory_type = 2, slot = 3, item_id = trade.item_id, quantity = trade.count }
        local move
        if chat then
            move = "follow1"
            c.inbox = {
                {
                    id = move,
                    sender = "Alice",
                    channel = "whisper",
                    text = "#跟随",
                    bytes = 5,
                    created_ms = os.time() * 1000,
                },
            }
        elseif mode == "interrupt" or mode == "idle" then
            c.scene.npcs[2] = { template_id = 12, object_id = 57, name = "东", x = 95, y = 100 }
            local stop
            if mode == "idle" then
                stop = c:command("stop", { created_ms = 1 })
                c:advance(100)
                assert(not c:read("queue/done/" .. stop))
            end
            move = c:command("move", {
                id = ("c"):rep(32),
                created_ms = 2,
                move_kind = "npc",
                target = "东",
                map_id = 100,
                scene_generation = 7,
            })
            if stop then
                c:advance(100)
                assert(c:read("queue/rejected/" .. stop) == "rejected=superseded\n")
            end
        end
        c:advance(500)
        assert(
            c:read("agent-trade.receipt.lua") == pending and c:count("shop_trade") == 1,
            "钱包未变，不能结算"
        )
        if move then
            assert(not c:read("agent-operation.request") and not c:read("queue/done/" .. move))
            assert(c:read("state.json"):find('"pending_command_id":"' .. move .. '"'))
            local stale = c:command("stop", { if_request_id = job, session_id = c.id, character_id = 42 })
            c:advance(200)
            assert(c:read("queue/rejected/" .. stale) == "rejected=target_changed\n")
        end
        c.character.mesos = c.character.mesos - trade.count * trade.price
        c:advance(100)
        assert(c:count("shop_trade") == 1, "成功回执后不能重放同一笔")
        assert(not c:read("agent-trade.receipt.lua"), "成功回执后必须撤下收据")
        if move then
            c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
            local session = c:session(c.id)
            local close = session.return_value
            assert(session.control_released and close.done and close.command_handoff)
            assert(close.operation.kind == "shop_close" and close.operation.npc_id == 11)
            assert(c:count("shop_trade") == 1 and c:read("events.jsonl"):find('"status":"bought"'))
            if chat then
                assert(c:count("whisper") == 0 and close.resume.pending_chat.id == move and not close.resume.pending_id)
                c.scene.players = { { character_id = 15, name = "Alice", x = 95, y = 100 } }
            end
            if mode == "idle" or mode == "chat_idle" then
                -- 关店结果不明时，宿主仅交还接令身份。不能恢复补给或在窗口仍开着时移动。
                c:start({
                    agent_maintenance = true,
                    handoff_idle = "shop_close",
                    handoff_from = c.id,
                    handoff_intake = {
                        pending_id = close.resume.pending_id,
                        pending_chat = close.resume.pending_chat,
                        last_command_ms = close.resume.last_command_ms,
                    },
                })
                c:advance(500)
                assert(not c:read("queue/rejected/" .. move) and not c:read("queue/done/" .. move))
                assert(c:count("whisper") == 0)
                c.shop.open = false
            else
                c.shop.open = false
                close.previous_session = c.id
                close.result = { ok = true, map_id = 100, scene_generation = 7 }
                if mode == "interrupt" then mock_native.delay_read(BOT_ROOT .. "/lib/agent/manager.lua") end
                c:start({ agent_maintenance = true, agent_resume = close, handoff_from = c.id })
                if mode == "interrupt" then assert(c:session(c.id).tick.session_profile.initialization_us >= 300000) end
            end
            c:allow("move")
            assert(c:expect("move").keys[1] == "right")
            assert(c:count("shop_trade") == 1)
            if chat then
                assert(
                    c:count("whisper") == 1 and c:expect("whisper").text:find("跟随请求已受理：Alice", 1, true)
                )
            else
                assert(c:read("queue/done/" .. move) == "ok\n")
            end
            assert(not c:read("state.json"):find("pending_command_id"))
            if mode == "interrupt" then assert(c:read("events.jsonl"):find('"status":"superseded"')) end
        end
    end
    assert(#pending > 0)
end

run("success")
run("wallet_gap")
run("wallet_timeout")
run("window_gap")
run("window_changed")
run("window_timeout")
run("window_late")
run("reject")
run("unknown")
run("interrupt")
run("idle")
run("takeover")
run("returning")
run("stop")
run("stop_unknown")
run("chat")
run("chat_idle")
run("long_wait")
