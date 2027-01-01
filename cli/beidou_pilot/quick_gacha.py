"""执行主控已选定的单张高级快乐百宝券。原版选择地点即扣券，无第二次确认。"""

from collections import Counter
from dataclasses import dataclass
import time
from typing import cast

from . import ui
from .backend import Backend
from .engines.inventory import InventoryItem
from .engines.ui import UISnapshot, UIWindow
from .errors import ClientError, JsonObject
from .inventory_ui import InventoryWindow, open_inventory
from .quick_service import _closed, _run, _Service
from .ui_workflow import Operation, Workflow

_TICKET = 5451000
_MENU = ["0xb38f08", "0xb38ebc", "0xb38eb8"]
_WAIT = 4.0


@dataclass
class _Stock:
    items: Counter[int]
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
    free = {kind: capacities.get(str(kind), 0) for kind in range(1, 5)}
    items: Counter[int] = Counter()
    tickets = first = 0
    for row in cast(list[InventoryItem], report["items"]):
        kind, slot, item, n = row["inventory_type"], row["slot"], row["item_id"], row["quantity"]
        if item == _TICKET:
            if kind != 5 or not 1 <= slot <= capacities.get("5", 0) or not n or n < 0:
                raise ClientError("inventory_unavailable", "未确认百宝券原槽或数量。")
            tickets += n
            first = min(first or slot, slot)
        elif kind in free:
            free[kind] -= 1
            if n is not None:
                items[item] += n
    return _Stock(items, tickets, first, min(free.values()) <= 0)


def _available(service: _Service) -> None:
    actor = service.check()["character"]
    if not actor or actor["hp"] <= 0:
        raise ClientError("character_unavailable", "请确认角色已入图且存活。")


def _menu(backend: Backend) -> UIWindow | None:
    return next((win for win in ui.read_ui(backend)["windows"] if win["vtables"] == _MENU), None)


def _activate_menu(backend: Backend, menu: UIWindow) -> Operation[UISnapshot]:
    def focused(screen: UISnapshot) -> bool:
        focus = screen["dialog"]["focused_window"]
        return bool(focus and focus["address"] == menu["address"])

    def activate(screen: UISnapshot) -> None:
        current = next((win for win in screen["windows"] if win.get("instance_ref") == menu.get("instance_ref")), None)
        if not current:
            raise ClientError("gacha_menu_changed", "地点窗口已关闭。")
        ui.click_title(backend, screen, current, "gacha")

    return Operation(
        "ticket_activate",
        lambda: ui.read_ui(backend),
        focused,
        activate,
        ("gacha_layout_changed", "地点窗口未获得焦点。"),
    )


def _ticket_menu(service: _Service, bag: InventoryWindow, before: _Stock) -> Operation[UIWindow | None]:
    def open_ticket(_: UIWindow | None) -> None:
        current = _stock(service)
        if current.first != before.first or current.tickets != before.tickets:
            raise ClientError("inventory_changed", "双击前百宝券已变化。")
        bag.double_click(5, before.first)

    return Operation(
        "ticket_menu",
        lambda: _menu(service.backend),
        lambda win: win is not None,
        open_ticket,
        ("gacha_menu_missing", "未看到高级百宝券地点窗口。"),
    )


def _draw_ticket(service: _Service, menu: UIWindow, pool: int, before: _Stock) -> Operation[_Stock]:
    def select(current: _Stock) -> None:
        if current.tickets != before.tickets:
            raise ClientError("inventory_changed", "点选前券数已变化。")
        if current.full:
            raise ClientError("inventory_full", "背包已满。")
        selected = _menu(service.backend)
        if not selected or selected.get("instance_ref") != menu.get("instance_ref"):
            raise ClientError("gacha_menu_changed", "选中地点前原窗口已变化。")
        buttons = [b for b in selected["buttons"] if b["control_id"] == 2000 + pool]
        if len(buttons) != 1 or not buttons[0].get("enabled"):
            raise ClientError("gacha_layout_changed", "未找到可用的目标地点按钮。")
        service.sent = True
        ui.click_control(service.backend, selected, 2000 + pool)

    return Operation(
        "ticket_draw",
        lambda: _stock(service),
        lambda stock: service.sent and stock.tickets == before.tickets - 1,
        select,
        ("gacha_unconfirmed", "没有确认扣一张券，不重抽。"),
    )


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
        if not _closed(backend.read("dialog")) or backend.read("shop").get("open") is not False:
            raise ClientError("window_blocked", "已有对话或商店，未使用百宝券。")

        def before_input() -> None:
            _available(service)
            if time.time_ns() // 1_000_000 >= expires:
                raise ClientError("gacha_expired", "抽奖批次已过期，未使用百宝券。")

        flow = Workflow(service.result, before_input)
        menu = _menu(backend)
        existing_menu = menu is not None
        opened_bag = None
        try:
            if not menu:
                opening = flow.ensure(open_inventory(backend), attempts=2, wait=0.5)
                bag = opening.state
                assert bag is not None
                if opening.attempts:
                    opened_bag = bag
                flow.ensure(bag.activate(), attempts=2, wait=0.2)
                tab = flow.ensure(bag.select_tab(5), attempts=2, wait=0.3)
                slot = bag.reveal_slot(before.first)
                if not slot.reached(tab.state):
                    before_input()
                    bag.point_to_grid()
                    flow.ensure(slot, attempts=2, wait=0.2)
                menu = flow.ensure(_ticket_menu(service, bag, before), attempts=2, wait=_WAIT / 2).state
                assert menu is not None
                flow.ensure(bag.return_drag(5, before.first), wait=0.3)
            flow.ensure(_activate_menu(backend, menu), attempts=2, wait=0.3)
            # 选择地点会消费。仅发送一次，等待扣券；物品识别不决定是否再点。
            after = flow.ensure(_draw_ticket(service, menu, pool, before), wait=_WAIT).state
            service.result.update(remaining=after.tickets)
            increases = after.items - before.items
            deadline = time.monotonic() + _WAIT
            while not increases and time.monotonic() < deadline:
                time.sleep(0.05)
                try:
                    increases = _stock(service).items - before.items
                except ClientError as error:
                    service.result["prize_error"] = error.code
                    break
            if increases.total() == 1:
                service.result.update(item_id=next(iter(increases)), quantity=1)
            return "drawn"
        finally:
            # 只收起自己打开的窗口；收尾失败不推翻已观察到的扣券。
            try:
                service.check()
                if (
                    menu
                    and not existing_menu
                    and not service.sent
                    and _menu(backend) == menu
                    and backend.read("hotkeys").get("drag_object") is None
                ):
                    ui.click_control(backend, menu, 2000)
                if opened_bag and _closed(backend.read("dialog")) and not _menu(backend):
                    flow.ensure(opened_bag.close(), attempts=2, wait=0.5)
            except ClientError as error:
                service.result["cleanup_error"] = error.code

    result = _run(backend, request_id, single, module="gacha")
    if result["status"] == "duplicate":
        result.update(status="unknown", reason="duplicate")
    result.setdefault("pool", pool)
    return result
