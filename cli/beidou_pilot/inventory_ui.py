"""普通背包的操作节点。无业务选择、循环、等待或自动跳转。"""

from dataclasses import dataclass
from typing import Literal, cast

from . import ui, window_ui
from .backend import Backend, ClientError, JsonObject
from .engines.dialog import DialogRect
from .engines.ui import InventoryView, UISnapshot, UIWindow
from .ui_workflow import Operation

_TAB_X = {1: 19, 2: 54, 5: 156}


def _window(screen: UISnapshot) -> UIWindow | None:
    return next((w for w in screen["windows"] if w["vtables"][0] == ui.WINDOWS["inventory"].vtable), None)


def _press_key(backend: Backend) -> None:
    bindings = cast(list[JsonObject], backend.read("hotkeys")["bindings"])
    if [(b["type"], b["id"]) for b in bindings if b["key"] == "i"] != [(4, 1)]:
        raise ClientError("inventory_key_changed", "背包键位已改变。")
    backend.desktop([{"action": "hold", "keys": ["i"], "seconds": 0.08}])


def open_inventory(backend: Backend, *, win32: bool = False) -> Operation["InventoryWindow | None"]:
    """只要求窗口存在。已打开时不切页、不改焦点。"""

    native = window_ui.open_window(backend, "inventory") if win32 else None

    def read() -> InventoryWindow | None:
        win = native.observe() if native else _window(ui.read_ui(backend))
        if not win:
            return None
        if not win.get("instance_ref"):
            raise ClientError("inventory_unavailable", "未确认背包窗口。")
        return InventoryWindow(backend, win["instance_ref"])

    return Operation(
        "inventory_open",
        read,
        lambda win: win is not None,
        lambda _: native.perform(None) if native else _press_key(backend),
        ("inventory_toggle_unconfirmed", "未确认已打开背包。"),
    )


def double_click_slot(backend: Backend, rect: DialogRect, index: int) -> None:
    """对已由调用方定位的普通背包格投递一次真实桌面双击。"""
    backend.desktop(
        [{"action": "double-click", "x": rect["left"] + 24 + index % 4 * 36, "y": rect["top"] + 66 + index // 4 * 34}]
    )


@dataclass(frozen=True)
class InventoryWindow:
    backend: Backend
    ref: str

    def _current(self) -> tuple[UISnapshot, UIWindow]:
        screen = ui.read_ui(self.backend)
        win = _window(screen)
        if not win or win.get("instance_ref") != self.ref:
            raise ClientError("inventory_focus_changed", "背包窗口已变化。")
        return screen, win

    @staticmethod
    def _active(state: tuple[UISnapshot, UIWindow]) -> bool:
        screen, win = state
        focus = screen["dialog"]["focused_window"]
        return screen["windows"][-1] == win and bool(focus and focus["address"] == win["address"])

    def activate(self) -> Operation[tuple[UISnapshot, UIWindow]]:
        def click(state: tuple[UISnapshot, UIWindow]) -> None:
            ui.click_title(self.backend, *state, "inventory")

        return Operation(
            "inventory_activate", self._current, self._active, click, ("inventory_focus_changed", "背包未取得焦点。")
        )

    def _front(self) -> tuple[UIWindow, InventoryView]:
        screen, win = self._current()
        if not self._active((screen, win)):
            raise ClientError("inventory_focus_changed", "背包不在前台。")
        view = win["inventory"]
        if not view or view["expanded"] or view["first_slot"] < 1:
            raise ClientError("inventory_layout_unverified", "未确认普通背包布局。")
        return win, view

    def select_tab(self, tab: Literal[1, 2, 5]) -> Operation[tuple[UIWindow, InventoryView]]:
        return Operation(
            "inventory_tab",
            self._front,
            lambda state: state[1]["selected_type"] == tab,
            lambda state: ui.click_window(self.backend, state[0], _TAB_X[tab], 34),
            ("inventory_tab_not_confirmed", "未能切换到指定背包栏。"),
        )

    def point_to_grid(self) -> None:
        """将光标定位到格间，不滚动、不使用道具。"""
        win, _ = self._front()
        ui.click_window(self.backend, win, 150, 90)

    def reveal_slot(self, slot: int) -> Operation[tuple[UIWindow, InventoryView]]:
        def scroll(state: tuple[UIWindow, InventoryView]) -> None:
            _, view = state
            index = slot - view["first_slot"]
            # 普通背包每行四格，只滚动当前栏。
            ticks = (max(-index, index - 23) + 3) // 4
            self.backend.read("desktop", "scroll", "up" if index < 0 else "down", "--ticks", str(ticks))

        return Operation(
            "inventory_scroll",
            self._front,
            lambda state: 0 <= slot - state[1]["first_slot"] < 24,
            scroll,
            ("inventory_slot_not_visible", "背包未滚动到目标格。"),
        )

    def _slot(self, tab: int, slot: int) -> tuple[UIWindow, DialogRect, int]:
        win, view = self._front()
        rect = win["root_rect"]
        index = slot - view["first_slot"]
        if not rect or view["selected_type"] != tab or not 0 <= index < 24:
            raise ClientError("inventory_slot_not_visible", "背包目标格不在当前页。")
        return win, rect, index

    def point(self, tab: int, slot: int) -> tuple[int, int]:
        _, rect, index = self._slot(tab, slot)
        return rect["left"] + 24 + index % 4 * 36, rect["top"] + 66 + index // 4 * 34

    def double_click(self, tab: int, slot: int, *, win32: bool = False) -> None:
        """只双击一次可见格，不切页、不滚动；效果由具体物品的工作流确认。"""
        if self.backend.read("hotkeys").get("drag_object") is not None:
            raise ClientError("inventory_changed", "鼠标正在拖动物品。")
        win, rect, index = self._slot(tab, slot)
        if win32:
            ui.click_window(self.backend, win, 24 + index % 4 * 36, 66 + index // 4 * 34, double=True)
        else:
            double_click_slot(self.backend, rect, index)

    def return_drag(self, tab: int, slot: int) -> Operation[bool]:
        """双击后原版仍拖着刚才的物品时，单击原槽放回。"""

        def released() -> bool:
            drag = self.backend.read("hotkeys").get("drag_object")
            if drag is None:
                return True
            if not isinstance(drag, dict) or drag.get("inventory_type") != tab or drag.get("slot") != slot:
                raise ClientError("inventory_changed", "鼠标正在拖动其他物品。")
            return False

        def put_back(_: bool) -> None:
            x, y = self.point(tab, slot)
            self.backend.desktop([{"action": "click", "x": x, "y": y}])

        return Operation("inventory_return", released, bool, put_back, ("inventory_dragged", "物品仍挂在鼠标上。"))

    def close(self) -> Operation[UIWindow | None]:
        return Operation(
            "inventory_close",
            lambda: _window(ui.read_ui(self.backend)),
            lambda win: not win or win.get("instance_ref") != self.ref,
            lambda _: _press_key(self.backend),
            ("inventory_toggle_unconfirmed", "未确认背包已关闭。"),
        )
