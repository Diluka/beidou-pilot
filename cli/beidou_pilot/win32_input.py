"""用客户端窗口消息执行游戏内点击和按键，替代桌面键鼠注入。"""

from typing import cast

from .backend import Backend, JsonObject
from .bridge import BridgeClient
from .errors import ClientError


def _game_origin(backend: Backend) -> tuple[int, int]:
    stage = cast(JsonObject, backend.read("stage"))
    geometry = stage.get("game_geometry")
    if not isinstance(geometry, dict) or type(geometry.get("x")) is not int or type(geometry.get("y")) is not int:
        raise ClientError("game_geometry_unavailable", "游戏窗口位置不可用，未发送 Win32 输入。", {"stage": stage})
    return cast(int, geometry["x"]), cast(int, geometry["y"])


def click_game(backend: Backend, x: int, y: int, *, timeout: float = 2.0) -> JsonObject:
    """按游戏客户区坐标点击，桥用窗口消息走客户端完整点击分发。"""
    if type(x) is not int or type(y) is not int or not 0 <= x <= 8191 or not 0 <= y <= 8191:
        raise ClientError("invalid_win32_click", "游戏内点击坐标无效。", {"x": x, "y": y})
    return BridgeClient(backend.root, backend.name, backend.instance).win32_input("click", x=x, y=y, timeout=timeout)


def click_root(backend: Backend, root_x: int, root_y: int, *, timeout: float = 2.0) -> JsonObject:
    """按屏幕坐标点击游戏内目标，换算为游戏客户区坐标后走窗口消息。"""
    if type(root_x) is not int or type(root_y) is not int:
        raise ClientError("invalid_win32_click", "点击坐标必须为整数。")
    origin_x, origin_y = _game_origin(backend)
    return click_game(backend, root_x - origin_x, root_y - origin_y, timeout=timeout)


def cashshop_click(backend: Backend, x: int, y: int, *, timeout: float = 2.0) -> JsonObject:
    """按游戏客户区坐标点击现金商城；调用方负责用商城观察确认窗口在场。"""
    if type(x) is not int or type(y) is not int or not 0 <= x <= 8191 or not 0 <= y <= 8191:
        raise ClientError("invalid_win32_click", "游戏内点击坐标无效。", {"x": x, "y": y})
    return BridgeClient(backend.root, backend.name, backend.instance).win32_input(
        "click", x=x, y=y, timeout=timeout, cash_shop=True
    )


def cashshop_key(backend: Backend, vk: int, *, timeout: float = 2.0) -> JsonObject:
    """向现金商城发送一次按下并释放按键；调用方负责确认商城窗口在场。"""
    return key(backend, vk, timeout=timeout, cash_shop=True)


def key(backend: Backend, vk: int, *, timeout: float = 2.0, cash_shop: bool = False) -> JsonObject:
    """按下并释放一个游戏内按键，走客户端键盘消息。"""
    if type(vk) is not int or not 0 <= vk <= 255:
        raise ClientError("invalid_win32_key", "按键虚拟码无效。", {"vk": vk})
    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    # 按下回执丢失时仍要释放；只有确认已发送释放，工作流才可按实际页面判断是否继续。
    lost = None
    try:
        bridge.win32_input("key", key=vk, down=1, timeout=timeout, cash_shop=cash_shop)
    except ClientError as error:
        if error.code != "win32_input_not_confirmed":
            raise
        lost = error
    try:
        released = bridge.win32_input("key", key=vk, down=0, timeout=timeout, cash_shop=cash_shop)
    except ClientError as error:
        raise ClientError(
            "win32_key_release_unconfirmed", "按键释放未确认，未自动重放。", {"vk": vk, "reason": error.code}
        ) from error
    if lost:
        raise lost
    return released
