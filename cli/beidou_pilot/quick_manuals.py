"""只执行已选定的一批指导书或一次消耗栏扩格。数量、时机和每日额度由主控决定。"""

import time
from typing import cast

from . import cashshop, ui
from .backend import Backend
from .bot_management import require_management
from .control_lease import require_workflow_character
from .engines.desktop import DesktopActions
from .engines.inventory import InventoryItem
from .errors import ClientError, JsonObject
from .quick_rewards import _BOOK
from .quick_service import _closed, _run, _Service, _text

# 中文 1.12 的金币和经验图标不投影文字。确认页显示单价、份数、总量，结果页只显示总量。
_ITEMS = {
    2000016: ("白色药水", 10),
    2000018: ("活力神水", 10),
    2050004: ("万能疗伤药", 1),
    4006001: ("召回石", 2),
    5451000: ("高级快乐百宝券", 1),
}
_REWARDS = (("", 1000), ("", 1000), ("点券", 10000), *_ITEMS.values())


def _listing(count: int, *, offer: bool = False) -> str:
    return "".join(
        f"{name}×{qty}×{count}份={qty * count}" if offer and count > 1 else f"{name}×{qty * count}"
        for name, qty in _REWARDS
    )


def _check_remote(service: _Service) -> None:
    try:
        last = int((service.bot_root / "remote-input").read_text(encoding="utf-8").strip())
    except FileNotFoundError:
        return
    except (OSError, ValueError) as error:
        raise ClientError("remote_input_unknown", "远控状态不可用。") from error
    if time.time() - last < 15:
        raise ClientError("remote_input_active", "有近期远控操作，未接管窗口。")


def _available(service: _Service) -> None:
    require_workflow_character(service.cid)
    require_management(service.bot_root, *service.modules)
    actor = service.check()["character"]
    if not actor or actor["hp"] <= 0 or not actor["on_ground"]:
        raise ClientError("character_unavailable", "角色未在地面站稳。")
    _check_remote(service)


def _stock(service: _Service, count: int = 0) -> tuple[dict[int, int], int]:
    report = service.backend.read("inventory", "--type", "2", "--type", "4", "--type", "5")
    service.check()
    if (
        report.get("native_values_valid") is not True
        or report.get("checksums_valid") is not True
        or report.get("unavailable") != []
        or report.get("instance_id") != service.source["instance_id"]
        or report.get("scene_generation") != service.source["scene_generation"]
        or cast(JsonObject, report["client"])["run_id"] != service.source["run_id"]
    ):
        raise ClientError("inventory_unavailable", "未确认原角色的消耗、其他和现金栏。")
    capacities = cast(dict[str, int], report["capacities"])
    free = {kind: capacities.get(str(kind), 0) for kind in (2, 4, 5)}
    totals = dict.fromkeys((_BOOK, *_ITEMS), 0)
    room = dict.fromkeys(_ITEMS, 0)
    slot = 0
    for row in cast(list[InventoryItem], report["items"]):
        kind, item, n = row["inventory_type"], row["item_id"], row["quantity"]
        if kind not in free or not 1 <= row["slot"] <= capacities.get(str(kind), 0):
            raise ClientError("inventory_unavailable", "未确认物品原槽。")
        free[kind] -= 1
        if item not in totals:
            continue
        if kind != item // 1000000 or not n or n < 0:
            raise ClientError("inventory_unavailable", "指导书或奖励物品数量不明。")
        totals[item] += n
        if item == _BOOK:
            slot = slot or row["slot"]
        else:
            room[item] += max(0, 100 - n)
    if count:
        if totals[_BOOK] < count:
            raise ClientError("manual_missing", "指导书数量不足。")
        # 脚本逐个 canHold，三种药却会共用消耗栏。不能预借扣书后才可能空出的格子。
        for item, (_, n) in _ITEMS.items():
            free[item // 1000000] -= (max(0, n * count - room[item]) + 99) // 100
        if min(free.values()) < 0:
            raise ClientError("inventory_full", "消耗、其他或现金栏无法容纳整批奖励。")
    return totals, slot


def _toggle_bag(service: _Service, ref: str | None = None) -> str:
    backend = service.backend
    service.check()
    spec = ui.WINDOWS["inventory"]
    bags = [w.get("instance_ref") for w in ui.read_ui(backend)["windows"] if w["vtables"][0] == spec.vtable]
    if bags != ([ref] if ref else []):
        raise ClientError("window_blocked", "背包不是本次打开的窗口，未切换。")
    bindings = cast(list[JsonObject], backend.read("hotkeys")["bindings"])
    if [(b["type"], b["id"]) for b in bindings if b["key"] == "i"] != [(4, 1)]:
        raise ClientError("inventory_key_changed", "背包键位已改变。")
    ui.focus_game(backend)
    # 主动点击抽奖不受远控时间限制，自动兑换指导书仍需让出窗口。
    if service.modules != ("gacha",):
        _check_remote(service)
    backend.desktop([{"action": "hold", "keys": ["i"], "seconds": 0.08}, {"action": "wait", "seconds": 0.25}])
    bags = [w.get("instance_ref") for w in ui.read_ui(backend)["windows"] if w["vtables"][0] == spec.vtable]
    if ref and not bags:
        return ref
    if not ref and len(bags) == 1 and bags[0]:
        return bags[0]
    raise ClientError("inventory_toggle_unconfirmed", "未确认背包开关结果，不重复按键。")


def _open_book(service: _Service, slot: int, ref: str) -> None:
    backend = service.backend
    win = ui.open_window(backend, "inventory")
    if win.get("instance_ref") != ref:
        raise ClientError("inventory_unavailable", "激活后背包已变化。")
    ui.click_window(backend, win, 54, 34)
    previous = 0
    while True:
        screen = ui.read_ui(backend)
        win = screen["windows"][-1] if screen["windows"] else None
        focus = screen["dialog"]["focused_window"]
        if not win or win.get("instance_ref") != ref or not focus or focus["address"] != win["address"]:
            raise ClientError("inventory_focus_changed", "当前背包失去焦点。")
        view, rect = win["inventory"], win["root_rect"]
        if not view or not rect or view["selected_type"] != 2 or view["expanded"] or view["first_slot"] <= previous:
            raise ClientError("inventory_layout_unverified", "未确认原版消耗栏与槽位。")
        index = slot - view["first_slot"]
        if 0 <= index < 24:
            break
        if index < 0:
            raise ClientError("manual_not_visible", "指导书不在当前页。")
        previous = view["first_slot"]
        ui.click_window(backend, win, 80, 90)
        backend.read("desktop", "scroll", "down", "--ticks", "1")
    _available(service)
    if _stock(service)[1] != slot or backend.read("hotkeys").get("drag_object") is not None:
        raise ClientError("manual_moved", "指导书槽位已变或鼠标正在拖动物品。")
    # 两次窗口消息不等于桌面双击；243 类物品不得走普通喝药入口。
    backend.desktop(
        [{"action": "double-click", "x": rect["left"] + 24 + index % 4 * 36, "y": rect["top"] + 66 + index // 4 * 34}]
    )


def redeem(backend: Backend, count: int, request_id: str | None) -> JsonObject:
    def exchange(service: _Service) -> str:
        _available(service)
        before, slot = _stock(service, count)
        home, mesos, cash = service.center()
        service.close(home)
        if mesos + 1000 * count > 2147483647 or cash + 10000 * count > 2147483647:
            raise ClientError("reward_overflow", "余额不足以完整接收奖励。")
        ref = _toggle_bag(service)
        owned = None
        try:
            _open_book(service, slot, ref)
            page = service.wait_page({"lines": []})
            expected = (
                f"传说只要能集齐1本北斗卫星指导书即可获得以下奖励：{_listing(1)}"
                f"你当前最多可以兑换{before[_BOOK]}份奖励，你想兑换多少份奖励？目前单次兑换上限：100份"
            )
            handler = page.get("keyboard_handler")
            if (
                page.get("dialog_type") != 2
                or page.get("choices") != []
                or _text(page) != expected
                or page.get("focused_talk_dialog_open") is not True
                or not isinstance(handler, dict)
                or handler.get("vtables") != ["0xaf2b5c"]
            ):
                raise ClientError("manual_prompt_changed", "未确认指导书份数输入页。", {"lines": page.get("lines")})
            owned = page
            _available(service)
            # 默认选中可兑最大份数（最多三位）。输入是否生效只能由下一页的明细证明。
            actions: DesktopActions = [
                {"action": "hold", "keys": [key], "seconds": 0.07}
                for key in ("BackSpace", "BackSpace", "BackSpace", *str(count))
            ]
            backend.desktop(actions)
            _available(service)
            service.click(page, button=1)
            owned = None
            offer = service.wait_page(page)
            text = f"即将兑换{count}份以下奖励：{_listing(count, offer=True)}是否使用北斗卫星指导书×{count}本进行兑换？"
            if offer.get("dialog_type") != 1 or offer.get("choices") != [] or not _text(offer).startswith("即将兑换"):
                raise ClientError("manual_offer_changed", "未确认指导书兑换页。")
            owned = offer
            if _text(offer) != text:
                raise ClientError("manual_offer_changed", "份数或奖励不符，未兑换。", {"lines": offer["lines"]})
            if _stock(service, count) != (before, slot) or service.mesos() != mesos:
                raise ClientError("manual_stock_changed", "确认前库存或金币已变化。")
            _available(service)
            receipt = service.submit_reward(offer)
            owned = None
            _check_remote(service)
            if receipt["dialog_type"] != 0 or receipt["choices"]:
                raise ClientError("manual_receipt_changed", "未确认兑换结果页。")
            if _text(receipt).startswith("背包空间不足，无法兑换以下物品："):
                service.close(receipt)
                if _stock(service)[0] == before:
                    service.result.update(reason="inventory_full")
                    return "rejected"
            if _text(receipt) != _listing(count):
                raise ClientError("manual_receipt_changed", "兑换结果清单不符。", {"lines": receipt["lines"]})
            service.close(receipt)
        except ClientError:
            # 通用窗口恢复不处理输入页和付款页。只在明确尚未提交时结束同一张已核实的页。
            if owned and not service.sent:
                _check_remote(service)
                service.close(owned, verified=True)
            raise
        finally:
            if _closed(backend.read("dialog")) and any(
                w.get("instance_ref") == ref for w in ui.read_ui(backend)["windows"]
            ):
                _toggle_bag(service, ref)
        time.sleep(0.6)  # 原版对话冷却，结束以后再开首页核实点券。
        home, new_mesos, new_cash = service.center()
        service.close(home)
        after, _ = _stock(service)
        delta = {str(item): after[item] - n for item, n in before.items()}
        service.result.update(count=count, items=delta, mesos=new_mesos - mesos, credit=new_cash - cash)
        if (
            delta != {str(_BOOK): -count, **{str(k): v * count for k, (_, v) in _ITEMS.items()}}
            or new_mesos - mesos != count * 1000
            or new_cash - cash != count * 10000
        ):
            raise ClientError("manual_mismatch", "扣书、五项物品或余额增量不符，不重发。")
        return "claimed"

    return _run(backend, request_id, exchange, module="manuals", reward="manuals")


def expand(backend: Backend, capacity: int, request_id: str | None) -> JsonObject:
    def purchase(service: _Service) -> str:
        service.modules += ("cash",)
        _available(service)
        if capacity > 88 or cashshop._capacity(backend, 2) != capacity:
            raise ClientError("capacity_changed", "扩格前消耗栏容量已变或已达上限。")
        if not _closed(backend.read("dialog")) or backend.read("shop").get("open") is not False:
            raise ClientError("window_blocked", "对话或商店未关闭。")

        def guard(page: JsonObject, phase: str) -> None:
            _check_remote(service)
            service.check(arrival=True)
            locker = page.get("locker")
            if not isinstance(locker, dict) or locker.get("character_id") != service.cid:
                raise ClientError("identity_changed", "未确认原角色的商城。")
            if phase in ("buy", "confirm"):
                require_management(service.bot_root, *service.modules)
            if phase == "confirm":
                if cashshop._capacity(backend, 2) != capacity:
                    raise ClientError("capacity_changed", "确认前目标栏位容量发生变化。")
                _check_remote(service)
                service.sent = True

        try:
            report = cashshop.expand(backend, "use", dry_run=False, keep_open=True, guard=guard)
        finally:
            _check_remote(service)
            cashshop.close_shop(backend, before_exit=lambda page: guard(page, "exit"))
        state = service.check(arrival=True)
        if (
            not state["ready"]
            or state["map_id"] != service.source["map_id"]
            or not state["character"]
            or cashshop._capacity(backend, 2) != capacity + 8
        ):
            raise ClientError("capacity_unconfirmed", "退店后未确认原地图和消耗栏增加 8 格。")
        service.result.update(capacity_before=capacity, capacity_after=capacity + 8, price=report["price"])
        return "claimed"

    return _run(backend, request_id, purchase, module="expand")
