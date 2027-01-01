"""执行主控已选定的单张高级快乐百宝券。原版选择地点即扣券，无第二次确认。"""

from dataclasses import dataclass
import time
from typing import cast

from . import ui
from .backend import Backend
from .engines.inventory import InventoryItem
from .engines.ui import UIWindow
from .errors import ClientError, JsonObject
from .quick_manuals import _check_remote, _toggle_bag
from .quick_service import _closed, _run, _Service

_TICKET = 5451000
_MENU = ["0xb38f08", "0xb38ebc", "0xb38eb8"]
# V17 地点编号按控件而非行列排序。最后两行中的左右地点并不相邻。
_BUTTONS = {
    2000: (227, 8, 12, 12),
    2001: (15, 113, 103, 18),
    2002: (128, 113, 103, 18),
    2003: (15, 134, 103, 18),
    2004: (128, 134, 103, 18),
    2005: (128, 155, 103, 18),
    2006: (15, 176, 103, 18),
    2007: (15, 197, 103, 18),
    2008: (128, 197, 103, 18),
    2009: (128, 176, 103, 18),
    2010: (15, 155, 103, 18),
}
_WAIT = 4.0


@dataclass
class _Stock:
    slots: dict[tuple[int, int], tuple[int, int]]
    tickets: int
    first: int
    full: bool


def _stock(service: _Service) -> _Stock:
    report = service.backend.read(
        "inventory", "--type", "1", "--type", "2", "--type", "3", "--type", "4", "--type", "5"
    )
    service.check()
    if (
        report.get("native_values_valid") is not True
        or report.get("checksums_valid") is not True
        or report.get("unavailable") != []
        or report.get("instance_id") != service.source["instance_id"]
        or report.get("scene_generation") != service.source["scene_generation"]
        or cast(JsonObject, report["client"])["run_id"] != service.source["run_id"]
    ):
        raise ClientError("inventory_unavailable", "不能确认同一角色五栏库存。")
    capacities = cast(dict[str, int], report["capacities"])
    free = {kind: capacities.get(str(kind), 0) for kind in range(1, 6)}
    slots = {}
    tickets = first = 0
    for row in cast(list[InventoryItem], report["items"]):
        kind, slot, item, n = row["inventory_type"], row["slot"], row["item_id"], row["quantity"]
        if kind == 5 and item != _TICKET:
            continue  # 其他现金物品不参与扣券和发奖，例如原版宠物没有堆叠数量。
        if (
            kind != item // 1_000_000
            or not 1 <= slot <= capacities.get(str(kind), 0)
            or (kind, slot) in slots
            or n is None
            or n < 0
            or (kind == 5 and not n)
        ):
            raise ClientError("inventory_unavailable", "未确认物品原槽或数量。")
        free[kind] -= 1
        slots[kind, slot] = item, n
        if kind == 5:
            tickets += n
            first = min(first or slot, slot)
    return _Stock(slots, tickets, first, any(free[kind] <= 0 for kind in range(1, 5)))


def _prize(before: _Stock, after: _Stock) -> int | None:
    # 分槽比对，不比较跨帧会变化的原生引用。旧堆 +1 和同号新开一格都可确认。
    if after.tickets != before.tickets - 1:
        return None
    ticket = (5, before.first)
    changes = {s for s in before.slots.keys() | after.slots.keys() if before.slots.get(s) != after.slots.get(s)}
    if ticket not in changes or len(changes) != 2:
        return None
    changes.remove(ticket)
    key = changes.pop()
    if key[0] == 5 or key not in after.slots:
        return None
    item, n = after.slots[key]
    if before.slots.get(key, (item, 0)) == (item, n - 1):
        return item
    return None


def _available(service: _Service) -> None:
    actor = service.check()["character"]
    if not actor or actor["hp"] <= 0 or not actor["on_ground"]:
        raise ClientError("character_unavailable", "请在地面站稳后抽奖。")
    _check_remote(service)


def _open_ticket(service: _Service, bag: str, before: _Stock) -> None:
    backend = service.backend
    win = ui.open_window(backend, "inventory")
    if win.get("instance_ref") != bag:
        raise ClientError("inventory_unavailable", "激活后背包已变化。")
    _available(service)
    if not win["inventory"] or win["inventory"]["selected_type"] != 5:
        ui.click_window(backend, win, 156, 34)
        time.sleep(0.1)
    previous = None
    while True:
        screen = ui.read_ui(backend)
        win = screen["windows"][-1] if screen["windows"] else None
        focus = screen["dialog"]["focused_window"]
        if not win or win.get("instance_ref") != bag or not focus or focus["address"] != win["address"]:
            raise ClientError("inventory_focus_changed", "现金栏不在前台。")
        view, rect = win["inventory"], win["root_rect"]
        if not view or not rect or view["selected_type"] != 5 or view["expanded"] or view["first_slot"] < 1:
            raise ClientError("inventory_layout_unverified", "未确认原版现金栏布局。")
        index = before.first - view["first_slot"]
        if 0 <= index < 24:
            break
        _available(service)
        if previous is None:
            ui.click_window(backend, win, 150, 90)  # 把光标放在物品之间，仅滚动本次打开的背包。
        elif abs(index) >= abs(previous):
            raise ClientError("ticket_not_visible", "未确认现金页滚向原槽。")
        previous = index
        backend.read("desktop", "scroll", "up" if index < 0 else "down", "--ticks", "1")
    if _stock(service) != before or backend.read("hotkeys").get("drag_object") is not None:
        raise ClientError("inventory_changed", "双击前库存已变化或正在拖动物品。")
    _available(service)
    screen = ui.read_ui(backend)
    focus = screen["dialog"]["focused_window"]
    if not screen["windows"] or screen["windows"][-1] != win or not focus or focus["address"] != win["address"]:
        raise ClientError("inventory_focus_changed", "双击前现金栏已变化。")
    backend.desktop(
        [{"action": "double-click", "x": rect["left"] + 24 + index % 4 * 36, "y": rect["top"] + 66 + index // 4 * 34}]
    )


def _menu(backend: Backend) -> UIWindow | None:
    screen = ui.read_ui(backend)
    windows = screen["windows"]
    matches = [win for win in windows if win["vtables"][0] == _MENU[0]]
    if not matches:
        return None
    menu = matches[0]
    focus = screen["dialog"]["focused_window"]
    buttons = {b["control_id"]: (b["layout_x"], b["layout_y"], b["width"], b["height"]) for b in menu["buttons"]}
    if (
        len(matches) != 1
        or windows[-1] != menu
        or not menu.get("instance_ref")
        or menu["vtables"] != _MENU
        or not menu["root_rect"]
        or (menu["width"], menu["height"]) != (246, 235)
        or not focus
        or focus["address"] != menu["address"]
        or len(menu["buttons"]) != len(_BUTTONS)
        or buttons != _BUTTONS
        or not all(b.get("enabled") is True for b in menu["buttons"])
    ):
        raise ClientError("gacha_layout_changed", "未确认唯一聚焦的高级百宝券地点窗口及全部按钮。")
    return menu


def draw(backend: Backend, pool: int, request_id: str) -> JsonObject:
    def single(service: _Service) -> str:
        service.result.update(pool=pool)
        script = service.source["script"]
        assert script is not None  # _Service.bind 已确认当前主控和操作种类。
        handoff = cast(JsonObject, script["return_value"])
        resume = cast(JsonObject, handoff["resume"])
        expires = resume.get("expires_ms")
        if type(expires) is not int or time.time_ns() // 1_000_000 >= expires:
            raise ClientError("gacha_expired", "抽奖批次已过期，未使用百宝券。")
        if (
            type(pool) is not int
            or not 1 <= pool <= 10
            or handoff["operation"] != {"kind": "gacha", "pool": pool}
            or resume.get("pool") != pool
            or handoff.get("character_id") != service.cid
            or handoff.get("map_id") != service.source["map_id"]
            or handoff.get("scene_generation") != service.source["scene_generation"]
        ):
            raise ClientError("gacha_handoff_invalid", "地点或场景与本次交接不符。")
        before = _stock(service)
        service.result.update(tickets_before=before.tickets)
        if not before.tickets:
            raise ClientError("insufficient_tickets", "没有高级快乐百宝券。")
        if before.full:
            raise ClientError("inventory_full", "装备、消耗、设置、其他栏各需一个空位。")
        if resume.get("tickets_before") != before.tickets:
            raise ClientError("inventory_changed", "交接后券数变化。")
        _available(service)
        if (
            _menu(backend) is not None
            or not _closed(backend.read("dialog"))
            or backend.read("shop").get("open") is not False
        ):
            raise ClientError("window_blocked", "已有窗口，未使用百宝券。")
        bag = _toggle_bag(service)
        menu = None
        try:
            _open_ticket(service, bag, before)
            deadline = time.monotonic() + _WAIT
            while (menu := _menu(backend)) is None:
                if time.monotonic() >= deadline:
                    raise ClientError("gacha_menu_missing", "未看到高级百宝券地点窗口。")
                time.sleep(0.05)
            if _stock(service) != before:
                raise ClientError("inventory_changed", "抽奖前库存已变化。")
            _available(service)
            if _menu(backend) != menu:
                raise ClientError("gacha_menu_changed", "选中地点前原窗口已变化。")
            if time.time_ns() // 1_000_000 >= expires:
                raise ClientError("gacha_expired", "抽奖批次已过期，未使用百宝券。")
            service.sent = True
            ui.click_control(backend, menu, 2000 + pool)
            deadline = time.monotonic() + _WAIT
            while True:
                after = _stock(service)
                prize = _prize(before, after)
                if prize and _menu(backend) is None:
                    service.result.update(remaining=after.tickets, item_id=prize, quantity=1)
                    return "drawn"
                if time.monotonic() >= deadline:
                    raise ClientError("gacha_unconfirmed", "未同时确认扣一张券、唯一奖品到账和地点窗口关闭，不重抽。")
                time.sleep(0.05)
        finally:
            _check_remote(service)
            service.check()
            if menu and not service.sent and _menu(backend) == menu:
                ui.click_control(backend, menu, 2000)
            windows = ui.read_ui(backend)["windows"]
            if windows and windows[-1].get("instance_ref") == bag and _closed(backend.read("dialog")):
                _toggle_bag(service, bag)

    result = _run(backend, request_id, single, module="gacha")
    if result["status"] == "duplicate":
        result.update(status="unknown", reason="duplicate")
    result.setdefault("pool", pool)
    return result
