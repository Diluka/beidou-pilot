"""原生打开脚本中心并按当前对话页选择菜单项。"""

import time
from typing import cast

from . import dialogs
from .backend import Backend, JsonObject
from .bridge import BridgeClient
from .errors import ClientError


SCRIPT_CENTER_NPC_ID = 9900001


def _dialog(backend: Backend) -> JsonObject:
    return cast(JsonObject, backend.read("dialog"))


def _script_center_dialog(dialog: JsonObject) -> bool:
    return dialog.get("dialog_open") is True and dialog.get("npc_id") == SCRIPT_CENTER_NPC_ID


def open_center(backend: Backend, *, bridge_timeout: float = 2.0, timeout: float = 20.0) -> JsonObject:
    """发送一次原生 MTS 入口请求并以后验对话页确认脚本中心已打开。"""
    BridgeClient(backend.root, backend.name, backend.instance).script_center("open", timeout=bridge_timeout)
    until = time.monotonic() + timeout
    while True:
        dialog = _dialog(backend)
        if _script_center_dialog(dialog):
            return {"status": "opened", "npc_id": SCRIPT_CENTER_NPC_ID, "dialog": dialog}
        if time.monotonic() >= until:
            raise ClientError("script_center_not_confirmed", "脚本中心对话页未出现，未自动重放。",
                              {"dialog": dialog})
        time.sleep(0.05)


def choose(backend: Backend, selector: str, *, bridge_timeout: float = 2.0,
           timeout: float = 20.0) -> JsonObject:
    """按当前脚本中心对话页选择一项，并以后验页面变化确认。"""
    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    before = _dialog(backend)
    if not _script_center_dialog(before):
        raise ClientError("no_dialog", "当前没有已识别的脚本中心对话。", {"dialog": before})
    choices = before.get("choices")
    if not isinstance(choices, list) or not choices:
        raise ClientError("choice_required", "当前脚本中心页面没有可选项。", {"dialog": before})
    target = dialogs.choose(cast(list[JsonObject], choices), selector)
    dialog_type = before.get("dialog_type")
    if type(dialog_type) is not int or dialog_type == 2:
        raise ClientError("input_required", "当前页面需要文本输入或页面类型未知，未发送选择。",
                          {"dialog_type": dialog_type})
    link_id = target.get("link_id")
    if type(link_id) is not int:
        raise ClientError("choice_required", "选项缺少可发送的编号，未发送选择。", {"choice": target})
    bridge.script_center("talk_more", dialog_type=dialog_type, choice=1, selection=link_id,
                         timeout=bridge_timeout)
    until = time.monotonic() + timeout
    while True:
        after = _dialog(backend)
        changed = (after.get("dialog_open") is not True
                   or after.get("npc_id") != SCRIPT_CENTER_NPC_ID
                   or after.get("dialog_type") != dialog_type
                   or after.get("lines") != before.get("lines")
                   or after.get("choices") != before.get("choices"))
        if changed:
            return {"status": "advanced", "choice": target, "before": before, "after": after}
        if time.monotonic() >= until:
            raise ClientError("script_center_not_confirmed", "选项已发送但页面未变化，未自动重放。",
                              {"choice": target, "dialog": after})
        time.sleep(0.05)


def click(backend: Backend, selector: str, *, bridge_timeout: float = 2.0,
          timeout: float = 20.0) -> JsonObject:
    """通过客户端窗口鼠标消息点击当前脚本中心对话页的选项。"""
    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    before = _dialog(backend)
    if not _script_center_dialog(before):
        raise ClientError("no_dialog", "当前没有已识别的脚本中心对话。", {"dialog": before})
    choices = before.get("choices")
    if not isinstance(choices, list) or not choices:
        raise ClientError("choice_required", "当前脚本中心页面没有可点击的选项。", {"dialog": before})
    target = dialogs.choose(cast(list[JsonObject], choices), selector)
    rect = target.get("game_rect")
    if (not isinstance(rect, dict)
            or any(type(rect.get(key)) is not int for key in ("left", "top", "right", "bottom"))):
        raise ClientError("layout_unavailable", "目标选项没有可用的游戏内矩形，未点击。", {"choice": target})
    x = (cast(int, rect["left"]) + cast(int, rect["right"])) // 2
    y = (cast(int, rect["top"]) + cast(int, rect["bottom"])) // 2
    bridge.script_center("click", x=x, y=y, timeout=bridge_timeout)
    until = time.monotonic() + timeout
    while True:
        after = _dialog(backend)
        changed = (after.get("dialog_open") is not True
                   or after.get("npc_id") != SCRIPT_CENTER_NPC_ID
                   or after.get("dialog_type") != before.get("dialog_type")
                   or after.get("lines") != before.get("lines")
                   or after.get("choices") != before.get("choices"))
        if changed:
            return {"status": "clicked", "target": target, "position": {"x": x, "y": y},
                    "before": before, "after": after}
        if time.monotonic() >= until:
            raise ClientError("script_center_not_confirmed", "点击已发送但页面未变化，未自动重放。",
                              {"target": target, "position": {"x": x, "y": y}, "dialog": after})
        time.sleep(0.05)
