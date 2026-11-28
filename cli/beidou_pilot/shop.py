"""以当前普通商店 UI 为依据读取商品，交易通过普通鼠键完成。"""

import time
from typing import Literal, cast

from .backend import Backend, ClientError, JsonObject
from .catalog import Catalog
from .engines.character import CharacterSnapshot
from .engines.desktop import Action
from .engines.shop import ShopSnapshot
from .items import read_inventory
from .ui import click_control, click_window


def read_shop(backend: Backend) -> JsonObject:
    snapshot = backend.read("shop")
    catalog = Catalog(backend.root)
    for side in ("buy_items", "sell_items"):
        for item in cast(list[JsonObject], snapshot[side]):
            item["name"] = catalog.item_name(cast(int, item["item_id"]))
    return snapshot


def close_shop(backend: Backend) -> JsonObject:
    snapshot = cast(ShopSnapshot, backend.read("shop"))
    if snapshot["unavailable"]:
        raise ClientError(
            "shop_unavailable", "当前商店状态不可用于确认关闭。", {"unavailable": snapshot["unavailable"]}
        )
    if not snapshot["open"]:
        _verify_shop_closed(backend)
        return {"closed": True, "already_closed": True, "changed": False, "quantity_cancelled": False}
    window = snapshot["window"]
    if window is None:
        raise ClientError("shop_window_unavailable", "当前商店窗口不能唯一确认。")
    prompt = snapshot["quantity_dialog"]
    if prompt is not None:
        click_control(backend, prompt["window"], 2)
        deadline = time.monotonic() + 1.2
        snapshot = cast(ShopSnapshot, backend.read("shop"))
        while snapshot["quantity_dialog"] is not None:
            if time.monotonic() >= deadline:
                raise ClientError("shop_quantity_cancel_not_confirmed", "数量框取消后仍未关闭，未继续退出商店。")
            time.sleep(0.1)
            snapshot = cast(ShopSnapshot, backend.read("shop"))
        if snapshot["unavailable"]:
            raise ClientError(
                "shop_unavailable", "取消数量框后商店状态不可用。", {"unavailable": snapshot["unavailable"]}
            )
    if snapshot["open"]:
        for attempt in range(3):
            current = snapshot["window"]
            if current is None or current["instance_ref"] != window["instance_ref"]:
                raise ClientError("shop_window_changed", "商店窗口变化，未继续退出。")
            if snapshot["quantity_dialog"] is not None:
                raise ClientError("shop_quantity_cancel_not_confirmed", "数量框仍在，未继续退出商店。")
            ui = backend.read("ui")
            windows = cast(list[JsonObject], ui["windows"])
            if ui["unavailable"] or not windows or windows[-1]["instance_ref"] != current["instance_ref"]:
                raise ClientError(
                    "shop_close_not_confirmed",
                    "商店不是可确认的顶层窗口，未继续退出。",
                    {"attempts": attempt, "shop": cast(JsonObject, snapshot), "ui": ui},
                )
            snapshot = cast(ShopSnapshot, backend.read("shop"))
            if snapshot["unavailable"]:
                raise ClientError(
                    "shop_unavailable", "退出前商店状态不可用。", {"unavailable": snapshot["unavailable"]}
                )
            if not snapshot["open"]:
                break
            current = snapshot["window"]
            if (
                current is None
                or current["instance_ref"] != window["instance_ref"]
                or snapshot["quantity_dialog"] is not None
            ):
                raise ClientError("shop_window_changed", "退出前商店窗口或数量框变化，未继续退出。")
            click_control(backend, current, 2)
            deadline = time.monotonic() + 1.2
            snapshot = cast(ShopSnapshot, backend.read("shop"))
            while snapshot["open"] and not snapshot["unavailable"] and time.monotonic() < deadline:
                time.sleep(0.1)
                snapshot = cast(ShopSnapshot, backend.read("shop"))
            if snapshot["unavailable"] or not snapshot["open"]:
                break
        if snapshot["open"] and not snapshot["unavailable"]:
            ui = backend.read("ui")
            raise ClientError(
                "shop_close_not_confirmed",
                "退出按钮重试后商店仍未关闭。",
                {"attempts": 3, "shop": cast(JsonObject, snapshot), "ui": ui},
            )
    if snapshot["unavailable"]:
        raise ClientError(
            "shop_unavailable", "退出商店后读数不可用，未确认关闭。", {"unavailable": snapshot["unavailable"]}
        )
    _verify_shop_closed(backend)
    return {"closed": True, "already_closed": False, "changed": True, "quantity_cancelled": prompt is not None}


def _verify_shop_closed(backend: Backend) -> None:
    # 商店领域与窗口链是独立采样；缺失或冲突时不能报告已关闭。
    ui = backend.read("ui")
    windows = cast(list[JsonObject], ui["windows"])
    shops = [window for window in windows if window.get("vtables") and window["vtables"][0] in {"0xaf0af8", "0xafe110"}]
    if ui["unavailable"] or not windows or any(not window.get("vtables") for window in windows) or shops:
        raise ClientError(
            "shop_close_not_confirmed",
            "商店窗口状态未确认；停止依赖移动的脚本，必要时关闭并重开客户端。",
            {"ui": ui, "remaining_shops": shops, "input_recovered": None},
        )


def buy(backend: Backend, item_id: int, count: int = 1) -> JsonObject:
    return _trade(backend, "buy", item_id, count)


def sell(backend: Backend, item_id: int, count: int = 1, slot: int | None = None) -> JsonObject:
    return _trade(backend, "sell", item_id, count, slot)


def _trade(
    backend: Backend, direction: Literal["buy", "sell"], item_id: int, count: int, slot: int | None = None
) -> JsonObject:
    if not 1 <= count <= 1000:
        raise ClientError("invalid_count", "单次交易数量须为 1 至 1000。")
    snapshot = cast(ShopSnapshot, backend.read("shop"))
    window = snapshot["window"]
    if not snapshot["open"] or window is None:
        raise ClientError("shop_closed", "请先正常打开普通 NPC 商店。")
    if snapshot["unavailable"] or window["vtables"][0] != "0xafe110":
        raise ClientError("shop_unavailable", "当前商店读数不可用于交易。", {"unavailable": snapshot["unavailable"]})
    if snapshot["busy"] or snapshot["quantity_dialog"] is not None:
        raise ClientError("shop_transaction_pending", "当前商店已有待处理的交易。")
    inventory_type = item_id // 1000000
    if inventory_type not in (1, 2, 3, 4):
        raise ClientError("shop_item_unsupported", "只支持普通装备、消费、设置和其他物品。")
    if direction == "sell" and snapshot["sell_tab_index"] != inventory_type - 1:
        tab = next((tab for tab in snapshot["sell_tabs"] if tab["index"] == inventory_type - 1), None)
        if tab is None:
            raise ClientError("shop_tab_unavailable", "当前商店没有可确认的目标库存页签。")
        click_window(backend, window, 235 + (tab["left"] + tab["right"]) // 2, 105)
        deadline = time.monotonic() + 1.2
        snapshot = cast(ShopSnapshot, backend.read("shop"))
        while snapshot["sell_tab_index"] != inventory_type - 1:
            if time.monotonic() >= deadline:
                raise ClientError("shop_tab_not_confirmed", "商店卖出页签切换未确认。")
            time.sleep(0.1)
            snapshot = cast(ShopSnapshot, backend.read("shop"))
    side = "buy_items" if direction == "buy" else "sell_items"
    matches = [
        item
        for item in snapshot[side]
        if item["item_id"] == item_id and (slot is None or item["inventory_slot"] == slot)
    ]
    if len(matches) != 1:
        raise ClientError(
            "shop_item_ambiguous" if matches else "shop_item_missing",
            "请按当前商店列表指定唯一物品；卖出多堆物品时指定库存槽位。",
            {"item_id": item_id, "slot": slot},
        )
    item = matches[0]
    price = item["unit_price"]
    if price is None or price < 0 or item["bundle_quantity"] > 1:
        raise ClientError("shop_price_unsupported", "当前商品涉及未覆盖的折扣、补充或成组交易。")
    if direction == "sell" and item["quantity"] < count:
        raise ClientError("insufficient_items", "选中库存槽位的数量不足。")
    wallet = cast(CharacterSnapshot, backend.read("character"))
    if not wallet["mesos_checksum_valid"] or wallet["mesos"] is None:
        raise ClientError("mesos_unavailable", "当前金币读数不可用。")
    money_before = wallet["mesos"]
    if direction == "buy" and money_before < price * count:
        raise ClientError("insufficient_mesos", "金币不足。", {"available": money_before, "required": price * count})
    inventory = read_inventory(backend, inventory_type)
    quantities = [entry["quantity"] for entry in inventory["items"] if entry["item_id"] == item_id]
    if any(quantity is None for quantity in quantities):
        raise ClientError("inventory_unavailable", "交易物品的库存数量未知。")
    quantity_before = sum(cast(list[int], quantities))
    if direction == "sell" and inventory_type == 1:
        matching = [entry for entry in inventory["items"] if entry.get("slot") == item["inventory_slot"]]
        if (
            count != 1
            or not isinstance(item["inventory_slot"], int)
            or len(matching) != 1
            or matching[0]["item_id"] != item_id
        ):
            raise ClientError("inventory_unavailable", "装备槽位或数量无法唯一核对，未提交交易。")
    index = item["index"]
    first_field = "buy_first_index" if direction == "buy" else "sell_first_index"
    selected_field = "buy_selected_index" if direction == "buy" else "sell_selected_index"
    x = 85 if direction == "buy" else 315
    for _ in range(len(snapshot[side]) + 1):
        first = snapshot[first_field]
        if first is None:
            raise ClientError("shop_layout_unavailable", "当前商店滚动位置未知。")
        if first <= index < first + 5:
            break
        previous = first
        click_window(backend, window, x, 140)
        backend.read("desktop", "scroll", "up" if index < first else "down", "--ticks", "1")
        snapshot = cast(ShopSnapshot, backend.read("shop"))
        if (
            snapshot["window"] is None
            or snapshot["window"]["address"] != window["address"]
            or snapshot[first_field] == previous
        ):
            raise ClientError("shop_scroll_not_confirmed", "商店列表滚动未确认，已停止交易。")
        window = snapshot["window"]
    first = snapshot[first_field]
    if first is None or not first <= index < first + 5:
        raise ClientError("shop_item_not_visible", "目标商品尚未进入可见行。")
    click_window(backend, window, x, 144 + (index - first) * 40)
    deadline = time.monotonic() + 1.2
    snapshot = cast(ShopSnapshot, backend.read("shop"))
    while snapshot[selected_field] != index:
        if time.monotonic() >= deadline:
            raise ClientError("shop_selection_timeout", "等待选中目标商品超时，已停止交易。")
        time.sleep(0.1)
        snapshot = cast(ShopSnapshot, backend.read("shop"))
    click_control(backend, window, 1000 if direction == "buy" else 1001)
    deadline = time.monotonic() + 1.2
    snapshot = cast(ShopSnapshot, backend.read("shop"))
    prompt = snapshot["quantity_dialog"]
    confirm_window = None
    while prompt is None:
        if direction == "sell" and inventory_type == 1 and count == 1:
            try:
                focused = backend.read("dialog").get("focused_window")
            except ClientError:
                focused = None
            if isinstance(focused, dict) and focused.get("width") == 506 and focused.get("height") == 116:
                buttons = focused.get("buttons")
                if isinstance(buttons, list) and sorted(b.get("control_id") for b in buttons) == [6, 7]:
                    confirm_window = focused
                    break
        if time.monotonic() >= deadline:
            details: JsonObject = {
                "direction": direction,
                "item_id": item_id,
                "count": count,
                "inventory_type": inventory_type,
                "inventory_slot": item["inventory_slot"],
                "quantity_before": quantity_before,
                "mesos_before": money_before,
                "shop_quote": price,
                "trade_result": "unknown",
            }
            if direction == "sell" and inventory_type == 1:
                try:
                    details["focused_window"] = backend.read("dialog").get("focused_window")
                except ClientError as error:
                    details["dialog_observation_error"] = error.code
            raise ClientError(
                "shop_quantity_dialog_timeout",
                "等待数量框超时，交易按钮可能已触发操作；请核对现场，勿重放交易。",
                details,
            )
        time.sleep(0.1)
        snapshot = cast(ShopSnapshot, backend.read("shop"))
        prompt = snapshot["quantity_dialog"]
    if confirm_window is not None:
        try:
            click_control(backend, confirm_window, 6)
        except ClientError as error:
            raise ClientError(
                "shop_trade_not_confirmed",
                "确认操作结果未知；请核对现场，勿重放交易。",
                {
                    "trade_result": "unknown",
                    "confirmation_window": confirm_window,
                    "cause": error.code,
                    "item_id": item_id,
                    "inventory_slot": item["inventory_slot"],
                    "quantity_before": quantity_before,
                    "mesos_before": money_before,
                },
            ) from error
    else:
        if not prompt["minimum"] <= count <= prompt["maximum"]:
            raise ClientError(
                "shop_quantity_out_of_range",
                "请求数量超出当前商店数量框范围。",
                {"minimum": prompt["minimum"], "maximum": prompt["maximum"]},
            )
        actions: list[Action] = [{"action": "hold", "keys": ["Control_L", "a"], "seconds": 0.06}]
        actions.extend({"action": "hold", "keys": [digit], "seconds": 0.06} for digit in str(count))
        actions.append({"action": "wait", "seconds": 0.1})
        backend.desktop(actions)
        snapshot = cast(ShopSnapshot, backend.read("shop"))
        typed = snapshot["quantity_dialog"]
        if typed is None or typed["window"]["address"] != prompt["window"]["address"] or typed["value"] != count:
            raise ClientError("shop_quantity_not_confirmed", "数量框实际值未等于请求数量，未提交交易。")
        click_control(backend, typed["window"], 1)
    expected_quantity = quantity_before + (count if direction == "buy" else -count)
    expected_money = money_before + (price * count if direction == "sell" else -price * count)
    deadline = time.monotonic() + 2
    while True:
        try:
            inventory = read_inventory(backend, inventory_type)
            wallet = cast(CharacterSnapshot, backend.read("character"))
        except ClientError as error:
            raise ClientError(
                "shop_trade_not_confirmed",
                "提交后观察失败；请核对现场，勿重放交易。",
                {
                    "trade_result": "unknown",
                    "item_id": item_id,
                    "inventory_slot": item["inventory_slot"],
                    "quantity_before": quantity_before,
                    "mesos_before": money_before,
                    "confirmation_window": confirm_window,
                    "cause": error.code,
                },
            ) from error
        quantities = [entry["quantity"] for entry in inventory["items"] if entry["item_id"] == item_id]
        if any(quantity is None for quantity in quantities):
            raise ClientError(
                "inventory_unavailable",
                "提交交易后库存数量未知；请核对现场，勿重放交易。",
                {
                    "trade_result": "unknown",
                    "item_id": item_id,
                    "inventory_slot": item["inventory_slot"],
                    "quantity_before": quantity_before,
                    "mesos_before": money_before,
                    "confirmation_window": confirm_window,
                },
            )
        quantity_after = sum(cast(list[int], quantities))
        money_after = wallet["mesos"] if wallet["mesos_checksum_valid"] else None
        slot_cleared = confirm_window is None or (
            isinstance(item["inventory_slot"], int)
            and all(isinstance(entry.get("slot"), int) for entry in inventory["items"])
            and not any(entry.get("slot") == item["inventory_slot"] for entry in inventory["items"])
        )
        if (
            quantity_after == expected_quantity and money_after == expected_money and slot_cleared
        ) or time.monotonic() >= deadline:
            break
        time.sleep(0.1)
    details: JsonObject = {
        "direction": direction,
        "item_id": item_id,
        "count": count,
        "shop_quote": price,
        "mesos_before": money_before,
        "mesos_after": money_after,
        "quantity_before": quantity_before,
        "quantity_after": quantity_after,
        "quantity_changed": quantity_after == expected_quantity,
        "actual_total_price": abs(money_after - money_before) if money_after is not None else None,
        "inventory_slot": item["inventory_slot"],
        "confirmation_window": confirm_window,
        "trade_result": "unknown",
        "slot_cleared": slot_cleared,
    }
    if quantity_after != expected_quantity or money_after != expected_money or not slot_cleared:
        raise ClientError(
            "shop_trade_not_confirmed", "交易提交后金币与库存未同时符合预期；请核对现场，勿重放交易。", details
        )
    details["completed"] = True
    details["trade_result"] = True
    return details
