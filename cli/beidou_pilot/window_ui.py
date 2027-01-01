"""普通窗口的单步操作。恢复键盘焦点、按键开窗、激活窗口分别由调用方安排。"""

from typing import cast

from . import ui
from .backend import Backend, ClientError
from .engines.ui import UISnapshot, UIWindow
from .errors import JsonObject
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


def press_window_key(backend: Backend, name: ui.WindowName) -> None:
    # 原版能回执 Win32 键消息却不开窗。复用宠物和开书已经验证的真实按下/释放手势。
    key = ui.WINDOWS[name].key
    bindings = cast(list[JsonObject], backend.read("hotkeys")["bindings"])
    expected = {"inventory": 1, "stats": 2, "skills": 3}[name]
    if [(b["type"], b["id"]) for b in bindings if b["key"] == key] != [(4, expected)]:
        raise ClientError(f"{name}_key_changed", f"窗口快捷键 {key.upper()} 的绑定已改变。")
    backend.desktop([{"action": "hold", "keys": [key], "seconds": 0.08}])


def open_window(backend: Backend, name: ui.WindowName) -> Operation[UIWindow | None]:
    def read() -> UIWindow | None:
        screen = ui.read_ui(backend)
        check_dialog(screen)
        return current_window(screen, name)

    def press(_: UIWindow | None) -> None:
        press_window_key(backend, name)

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
