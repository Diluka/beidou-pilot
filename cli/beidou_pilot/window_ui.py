"""普通窗口的单步操作。恢复键盘焦点、按键开窗、激活窗口分别由调用方安排。"""

from . import ui, win32_input
from .backend import Backend, ClientError
from .engines.ui import UISnapshot, UIWindow
from .ui_workflow import Operation


def focus_game(backend: Backend) -> Operation[bool]:
    def focus(_: bool) -> None:
        ui.click_scene(backend, ui.read_ui(backend))

    return Operation(
        "game_focus",
        lambda: ui.game_focused(ui.read_ui(backend)),
        bool,
        focus,
        ("game_focus_blocked", "游戏键盘焦点仍未恢复。"),
    )


def current_window(screen: UISnapshot, name: ui.WindowName) -> UIWindow | None:
    spec = ui.WINDOWS[name]
    matches = [win for win in screen["windows"] if win["vtables"][0] == spec.vtable]
    if not matches:
        return None
    if len(matches) != 1:
        raise ClientError("ui_window_ambiguous", "未能唯一确认目标窗口。", {"window": name})
    win = matches[0]
    if (win["width"], win["height"]) != (spec.width, spec.height) or not win["root_rect"]:
        raise ClientError("ui_layout_changed", "窗口布局与已校准版本不符。", {"window": name})
    return win


def check_dialog(screen: UISnapshot) -> None:
    if any(
        screen["dialog"][key] is not False
        for key in (
            "script_dialog_open",
            "focused_talk_dialog_open",
            "registered_talk_dialog_open",
        )
    ):
        raise ClientError("dialog_open", "先处理当前 NPC 对话，再操作游戏窗口。")


def open_window(backend: Backend, name: ui.WindowName) -> Operation[UIWindow | None]:
    def read() -> UIWindow | None:
        screen = ui.read_ui(backend)
        check_dialog(screen)
        return current_window(screen, name)

    def press(_: UIWindow | None) -> None:
        win32_input.key(backend, ui.KEY_CODES[ui.WINDOWS[name].key])

    return Operation(
        f"{name}_open", read, lambda win: win is not None, press, ("ui_window_missing", "未打开目标窗口。")
    )


def activate_window(backend: Backend, name: ui.WindowName, ref: str) -> Operation[UIWindow | None]:
    def current(screen: UISnapshot) -> UIWindow:
        win = current_window(screen, name)
        if not win or win.get("instance_ref") != ref:
            raise ClientError("ui_window_missing", "原窗口已关闭或更换。", {"window": name})
        return win

    def focused() -> UIWindow | None:
        screen = ui.read_ui(backend)
        win = current(screen)
        focus = screen["dialog"]["focused_window"]
        return win if focus and focus["address"] == win["address"] else None

    def click(_: UIWindow | None) -> None:
        screen = ui.read_ui(backend)
        ui.click_title(backend, screen, current(screen), name)

    return Operation(
        f"{name}_activate",
        focused,
        lambda win: win is not None,
        click,
        ("ui_activation_failed", "未确认目标窗口已取得焦点。"),
    )
