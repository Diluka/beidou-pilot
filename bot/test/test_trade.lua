-- 不启动主控，独立核对市场报价和跨会话交易凭证。
local trade = require("lib.trade")
for name in pairs(package.loaded) do
    assert(not name:match("^lib%.supply") and not name:match("^lib%.equipment") and not name:match("^lib%.agent"), name)
end

local id = 1002033
local row = {item_id = id, bundle_quantity = 1, unit_price = 500}
local live = {buy_items = {row}}
local function quote()
    return trade.quote(live, {kind = "buy", item_id = id}, trade.listing(live))
end
assert(quote() == 500)
live.buy_items[2] = row
assert(select(2, quote()) == "ambiguous_quote")
live.buy_items[2], row.bundle_quantity = nil, 2
assert(select(2, quote()) == "unsupported_bundle")
row.bundle_quantity, row.unit_price = 1, 0
assert(select(2, quote()) == "price_unavailable")

local fence = {session = 8, character = 42, mesos = 1500,
    operation = {kind = "shop_buy_equipment", item_id = id, unit_price = 500}}
local response = {previous_session = 8, character_id = 42,
    operation = {kind = "shop_buy_equipment", item_id = id, unit_price = 500},
    result = {ok = true, slot = 2, fingerprint = "hat", object_ref = "new"}}
local item = {item_id = id, slot = 2, equipment = {instance_fingerprint = "hat", object_ref = "old"}}
local function confirm(mesos)
    return trade.confirm_purchase(fence, response, mesos, {items = {item}})
end
assert(confirm(1000) == "purchase_unconfirmed")
item.equipment.object_ref = "new"
assert(confirm(1500) == "wallet_unconfirmed")
assert(not confirm(1000))
response.operation.unit_price = 400
assert(confirm(1100) == "trade_receipt_mismatch")
response.operation.unit_price, response.previous_session = 500, 9
assert(confirm(1000) == "trade_receipt_mismatch")
response.previous_session, response.result = 8, {ok = false, status = "unknown"}
assert(confirm(1500) == "trade_unconfirmed")
response.result.status = "rejected"
assert(not confirm(1500))
print("trade: ok")
