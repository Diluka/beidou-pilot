"""普通商店：在调用方持有控制锁时切换货单，或逐槽确认一次充值。"""

from typing import cast

from . import ui
from .backend import Backend, ClientError, JsonObject
from .bot_management import bot_root, require_management
from .bridge import BridgeClient, require_input_idle
from .control_lease import require_maintenance, require_workflow_character
from .engines.inventory import InventorySnapshot
from .engines.shop import SHOP_VTABLES, ShopSnapshot
from .engines.ui import UISnapshot, UIWindow
from .recharge_quote import quotes
from .ui_workflow import Operation, Workflow


_SHOP = ["0xafe110", "0xafe0c4", "0xafe0c0"]
_QUESTION = ["0xb3bb24", "0xb3bad8", "0xb3bad4"]
_BASE = {2: (142, 15, 70, 19), 1000: (142, 35, 70, 19), 1001: (372, 35, 70, 19)}
_View = tuple[ShopSnapshot, UIWindow, list[UIWindow]]


def _controls(window: UIWindow) -> dict[int, tuple[int, int, int, int]]:
    buttons = window["buttons"]
    result = {
        b["control_id"]: (b["layout_x"], b["layout_y"], b["width"], b["height"])
        for b in buttons
        if b.get("enabled") is True
    }
    if len(result) != len(buttons):
        raise ClientError("control_changed", "商店按钮重复、不可用或状态未知。")
    return result


class _Session:
    def __init__(self, backend: Backend, npc_id: int) -> None:
        self.backend = backend
        self.bridge = BridgeClient(backend.root, backend.name, backend.instance)
        self.start = self.bridge.snapshot()
        character = self.start["character"]
        if not self.start["ready"] or not character or self.start["map_id"] is None:
            raise ClientError("character_unavailable", "充值前无法确认角色或地图。")
        self.cid = character["id"]
        require_workflow_character(self.cid)
        self.npc_id = npc_id
        self.shop_ref: str | None = None

    def check(self) -> None:
        require_input_idle(self.bridge, self.start["instance_id"], self.start["run_id"])
        state = self.bridge.snapshot()
        character = state["character"]
        if (
            not state["ready"]
            or not character
            or character["id"] != self.cid
            or any(state[k] != self.start[k] for k in ("pid", "instance_id", "run_id", "map_id", "scene_generation"))
        ):
            raise ClientError("identity_changed", "充值期间客户端、角色或场景已变化。")

    def read(self, domain: str, *args: str) -> JsonObject:
        data = self.backend.read(domain, *args)
        client = data.get("client")
        if (
            not isinstance(client, dict)
            or client.get("run_id") != self.start["run_id"]
            or data.get("instance_id") != self.start["instance_id"]
            or data.get("scene_generation") != self.start["scene_generation"]
            or data.get("unavailable") != []
        ):
            raise ClientError("observation_changed", f"充值所需的 {domain} 观察不可用或不属于原场景。")
        return data

    def assets(self) -> tuple[dict[int, tuple[int, int]], int]:
        inv = cast(InventorySnapshot, self.read("inventory", "--type", "2"))
        wallet = self.read("character")
        mesos = wallet.get("mesos")
        if (
            inv["native_values_valid"] is not True
            or wallet.get("character_id") != self.cid
            or wallet.get("mesos_checksum_valid") is not True
            or type(mesos) is not int
            or mesos < 0
        ):
            raise ClientError("assets_unavailable", "当前角色的消费栏或金币校验失败。")
        stacks: dict[int, tuple[int, int]] = {}
        for entry in inv["items"]:
            if entry["item_id"] // 10000 not in (207, 233):
                continue
            n, count = entry["slot"], entry["quantity"]
            if entry["inventory_type"] != 2 or n <= 0 or n in stacks or count is None or count < 0:
                raise ClientError("inventory_unavailable", "无法唯一确认可充值物品的原槽位和数量。")
            stacks[n] = (entry["item_id"], count)
        return stacks, mesos

    def view(self, *, question: bool = False, previous: list[UIWindow] | None = None) -> _View:
        shop = cast(ShopSnapshot, self.read("shop"))
        screen = cast(UISnapshot, self.read("ui"))
        window = shop["window"]
        windows = screen["windows"]
        dialog = screen["dialog"]
        focus = dialog["focused_window"]
        handler = dialog["keyboard_handler"]
        if (
            shop["open"] is not True
            or shop["npc_id"] != self.npc_id
            or shop["busy"] is not False
            or shop["quantity_dialog"] is not None
            or not window
            or not window.get("instance_ref")
            or (self.shop_ref and window["instance_ref"] != self.shop_ref)
            or window["vtables"] != _SHOP
            or (window["width"], window["height"]) != (463, 339)
            or not window["root_rect"]
            or [w for w in windows if w["vtables"] and w["vtables"][0] in SHOP_VTABLES] != [window]
            or not focus
            or focus["address"] != windows[-1]["address"]
            or focus["vtables"] != windows[-1]["vtables"]
            or focus["root_rect"] != windows[-1]["root_rect"]
            or any(
                dialog[k] is not False
                for k in ("script_dialog_open", "focused_talk_dialog_open", "registered_talk_dialog_open")
            )
        ):
            raise ClientError("shop_changed", "原店身份、窗口焦点或待处理交易状态不符。")
        self.shop_ref = window["instance_ref"]
        questions = [w for w in windows if w["vtables"] and w["vtables"][0] == _QUESTION[0]]
        # 点行后的旧帧仍是原店前台；仅等待弹窗时允许观察到这份无弹窗基线。
        if question and windows != previous:
            if (
                questions != [windows[-1]]
                or windows[-2] != window
                or not handler
                or handler["type_name"] != "CCtrlButton::IUIMsgHandler"
            ):
                raise ClientError("confirmation_missing", "未确认原店上的唯一充值弹窗与按钮焦点。")
        elif windows[-1] != window or questions:
            raise ClientError("shop_blocked", "商店被其他窗口遮挡或已有未决弹窗。")
        self.check()
        return shop, window, windows


def _verify_quote(backend: Backend, expected: JsonObject) -> None:
    # 卖出行 raw_price 是回收价，不是充值费。以角色当前技能和原槽存量重新计算。
    matching, _ = quotes(backend, target=(cast(int, expected["slot"]), cast(int, expected["item_id"])))
    if len(matching) != 1 or any(matching[0].get(k) != v for k, v in expected.items()):
        raise ClientError("quote_changed", "原槽数量、充满上限或充值费用不符。")


def _row(shop: ShopSnapshot, slot: int, item_id: int, quantity: int) -> tuple[int, int]:
    rows = [r for r in shop["sell_items"] if r["inventory_slot"] == slot]
    first = shop["sell_first_index"]
    if (
        shop["sell_tab_index"] != 1
        or len(rows) != 1
        or first is None
        or not 0 <= first <= max(0, len(shop["sell_items"]) - 5)
    ):
        raise ClientError("row_unavailable", "消费页没有唯一原槽位或滚动位置无效。")
    row = rows[0]
    index = row["index"]
    if (
        not 0 <= index < len(shop["sell_items"])
        or shop["sell_items"][index] != row
        or (row["inventory_type"], row["item_id"], row["quantity"]) != (2, item_id, quantity)
    ):
        raise ClientError("row_changed", "消费页目标行与原槽存量不符。")
    return index, first


def _buttons(window: UIWindow) -> dict[int, tuple[int, int, int, int]]:
    buttons = _controls(window)
    # 可见行固定五行；滚动时按钮会复用，控件数组顺序不代表背包或列表顺序。
    if any(buttons.get(k) != v for k, v in _BASE.items()) or any(
        not 2000 <= k < 2005 or buttons[k] != (404, 127 + 40 * (k - 2000), 35, 19)
        for k in buttons.keys() - _BASE.keys()
    ):
        raise ClientError("button_changed", "商店控件与实测的充值行布局不符。")
    return buttons


def reveal_equipment(backend: Backend, npc_id: int, item_id: int, result: JsonObject) -> None:
    """推荐页按等级过滤商品。只展开原店全部页，不选商品、不认定有货或成交。"""
    session = _Session(backend, npc_id)

    def visible(view: _View) -> bool:
        shop = view[0]
        return shop["buy_tab_index"] == 0 or any(row["item_id"] == item_id for row in shop["buy_items"])

    def select(view: _View) -> None:
        shop, window, _ = view
        if shop["buy_tab_index"] != 1 or _controls(window) != _BASE:
            raise ClientError("tab_unknown", "未确认原版商店的推荐页签布局。")
        require_management(bot_root(backend.root), "buy_equipment", "equip")
        ui.click_window(backend, window, 32, 107)

    node = Operation("shop_all_goods", session.view, visible, select, ("tab_unknown", "未确认切换到全部商品。"))
    result["tab_attempts"] = Workflow(result, session.check).ensure(node, attempts=2, wait=0.5).attempts


def _consume_tab(session: _Session) -> Operation[_View]:
    def select(view: _View) -> None:
        shop, window, _ = view
        if shop["sell_tab_index"] not in (0, 2, 3, 4):
            raise ClientError("tab_unknown", "未进入消费页。")
        if _controls(window) != _BASE or [t for t in shop["sell_tabs"] if t["index"] == 1] != [
            {"index": 1, "left": 51, "right": 84}
        ]:
            raise ClientError("tab_unknown", "未确认原版商店的消费页签布局。")
        ui.click_window(session.backend, window, 301, 107)

    return Operation(
        "shop_consume_tab",
        session.view,
        lambda v: v[0]["sell_tab_index"] == 1,
        select,
        ("tab_unknown", "未进入消费页。"),
    )


def recharge(
    backend: Backend, *, npc_id: int, item_id: int, slot: int, quantity: int, capacity: int, cost: int
) -> JsonObject:
    require_maintenance()
    expected: JsonObject = {"item_id": item_id, "slot": slot, "quantity": quantity, "capacity": capacity, "cost": cost}
    result: JsonObject = {"npc_id": npc_id, "item_id": item_id, "slot": slot, "quantity_before": quantity}
    session = None
    row_attempted = False
    try:
        session = _Session(backend, npc_id)
        result.update(
            character_id=session.cid,
            instance_id=session.start["instance_id"],
            run_id=session.start["run_id"],
            scene_generation=session.start["scene_generation"],
        )
        flow = Workflow(result, session.check)
        if npc_id <= 0 or item_id // 10000 not in (207, 233) or slot <= 0 or not 0 <= quantity < capacity or cost <= 0:
            raise ClientError("invalid_recharge", "只接受原槽未满且费用为正的飞镖或子弹。")
        # 卖完材料后仍在“其他”页，不能假定充值总是从刚开店的装备页开始。
        shop, _, _ = flow.ensure(_consume_tab(session)).state
        index, first = _row(shop, slot, item_id, quantity)
        # 每次只点一下实测的滚动箭头；卡住、跳行或重排行时不再点击。
        destination = min(index, max(first, index - 4))
        step = 1 if first < destination else -1
        scroll_error = ("scroll_changed", "消费页滚动结果不符。")

        def scroll(view: _View) -> None:
            if _row(view[0], slot, item_id, quantity) != (index, next_first - step):
                raise ClientError(*scroll_error)
            _buttons(view[1])
            ui.click_window(backend, view[1], 448, 316 if step == 1 else 132)

        for next_first in range(first + step, destination + step, step):
            flow.ensure(
                Operation(
                    "shop_scroll_row",
                    session.view,
                    lambda v: _row(v[0], slot, item_id, quantity) == (index, next_first),
                    scroll,
                    scroll_error,
                )
            )
        _verify_quote(backend, expected)
        before, money = session.assets()
        result["mesos_before"] = money
        if before.get(slot) != (item_id, quantity) or money < cost:
            raise ClientError("assets_changed", "充值原槽不符或金币不足。")
        button = 2000 + index - destination
        baseline: list[UIWindow] = []

        def open_question(view: _View) -> None:
            nonlocal row_attempted, baseline
            shop, window, baseline = view
            if _row(shop, slot, item_id, quantity) != (index, destination) or button not in _buttons(window):
                raise ClientError("button_unavailable", "未确认原槽对应的可见充值按钮。")
            row_attempted = True  # 从此刻起即使点击调用报错也不能证明未发送，禁止自动重放。
            ui.click_control(backend, window, button)

        flow.ensure(
            Operation(
                "shop_recharge_row",
                lambda: session.view(question=row_attempted, previous=baseline),
                lambda v: v[2][-1] != v[1],
                open_question,
                ("confirmation_missing", "未确认原店上的唯一充值弹窗与按钮焦点。"),
            ),
            attempts=1,
            wait=0.5,
        )

        target = {**before, slot: (item_id, capacity)}
        effect_error = ("effect_unknown", "未确认原槽充满、其他弹药原样及准确扣款。")

        submitted: UIWindow | None = None

        def observe_confirmation() -> tuple[UIWindow, bool]:
            if submitted is None:
                _verify_quote(backend, expected)
                if session.assets() != (before, money):
                    raise ClientError("assets_changed", "确认前弹药或余额已变化。")
                pending, _, windows = session.view(question=True)
                modal = windows[-1]
                if (
                    windows[:-1] != baseline
                    or not modal.get("instance_ref")
                    or modal["instance_ref"] in {w.get("instance_ref") for w in baseline}
                    or modal["vtables"] != _QUESTION
                    or (modal["width"], modal["height"]) != (506, 116)
                    or not modal["root_rect"]
                    or _controls(modal) != {6: (155, 86, 47, 19), 7: (205, 86, 47, 19)}
                    or _row(pending, slot, item_id, quantity) != (index, destination)
                    or pending["sell_selected_index"] != index
                ):
                    raise ClientError("confirmation_changed", "未能唯一确认本次原槽充值弹窗。")
                return modal, False
            after, balance = session.assets()
            session.check()
            if after not in (before, target) or balance not in (money, money - cost):
                raise ClientError(*effect_error)
            if after != target or balance != money - cost:
                return submitted, False
            done, window, _ = session.view()
            if _row(done, slot, item_id, capacity) != (index, destination) or button in _buttons(window):
                raise ClientError("shop_not_settled", "未确认原店充值按钮消失。")
            return submitted, True

        def confirm(state: tuple[UIWindow, bool]) -> None:
            nonlocal submitted
            submitted = state[0]
            ui.click_control(backend, submitted, 6)

        flow.ensure(
            Operation("shop_recharge_confirm", observe_confirmation, lambda state: state[1], confirm, effect_error),
            attempts=1,
            wait=2.0,
        )
        return {**result, "completed": True, "quantity_after": capacity, "mesos_after": money - cost}
    except ClientError as error:
        # 核价与库存读取期间也可能弹窗。只有新的无弹窗原店快照才允许上层按未提交收尾。
        if session is not None and not row_attempted:
            try:
                session.view()
            except ClientError as observation:
                result["observation_error"] = observation.code
            else:
                raise ClientError("shop_recharge_rejected", error.message, {**result, "cause": error.code}) from error
        raise ClientError(
            "shop_recharge_not_confirmed",
            "充值状态不明；请核对现场，不得重放。",
            {**result, "cause": error.code, "trade_result": "unknown"},
        ) from error
