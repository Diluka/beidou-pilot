"""独立脚本中心入口：打开、选项和坐标点击各自按当前页面核实效果。"""

from collections.abc import Callable
from typing import cast

from . import dialogs
from .backend import Backend, JsonObject
from .bridge import BridgeClient
from .errors import ClientError
from .ui_workflow import Operation, Outcome, Workflow

SCRIPT_CENTER_NPC_ID = 9900001


def _script_center_dialog(dialog: JsonObject) -> bool:
    return dialog.get("dialog_open") is True and dialog.get("npc_id") == SCRIPT_CENTER_NPC_ID


def open_center(backend: Backend, *, bridge_timeout: float = 2.0, timeout: float = 20.0) -> JsonObject:
    def open_once(_: JsonObject) -> None:
        BridgeClient(backend.root, backend.name, backend.instance).script_center("open", timeout=bridge_timeout)

    def observe() -> JsonObject:
        nonlocal current
        current = backend.read("dialog")
        return current

    current: JsonObject = {}
    operation = Operation(
        "center_open",
        observe,
        _script_center_dialog,
        open_once,
        ("script_center_not_confirmed", "脚本中心对话页未出现，未自动重放。"),
    )
    try:
        dialog = Workflow({}, lambda: None).ensure(operation, wait=timeout).state
    except ClientError as error:
        if error.code == "script_center_not_confirmed":
            error.details.setdefault("dialog", current)
        raise
    return {"status": "opened", "npc_id": SCRIPT_CENTER_NPC_ID, "dialog": dialog}


def _selection(backend: Backend, selector: str) -> tuple[JsonObject, JsonObject]:
    before = backend.read("dialog")
    if not _script_center_dialog(before):
        raise ClientError("no_dialog", "当前没有已识别的脚本中心对话。", {"dialog": before})
    choices = before.get("choices")
    if not isinstance(choices, list) or not choices:
        raise ClientError("choice_required", "当前脚本中心页面没有可选项。", {"dialog": before})
    return before, dialogs.choose(cast(list[JsonObject], choices), selector)


def _advance(
    backend: Backend,
    step: str,
    before: JsonObject,
    send: Callable[[JsonObject], None],
    timeout: float,
    details: JsonObject,
) -> JsonObject:
    current = before

    def observe() -> JsonObject:
        nonlocal current
        current = backend.read("dialog")
        return current

    def changed(after: JsonObject) -> bool:
        if after.get("dialog_open") is None:
            return dialogs._confirmed_closed(after)
        return not _script_center_dialog(after) or any(
            after.get(key) != before.get(key) for key in ("dialog_type", "lines", "choices")
        )

    node = Operation(
        step, observe, changed, send, ("script_center_not_confirmed", "选项已发送但页面未变化，未自动重放。")
    )
    try:
        return Workflow({}, lambda: None).ensure(node, initial=Outcome(before, 0), wait=timeout).state
    except ClientError as error:
        if error.code == "script_center_not_confirmed":
            error.details.update(details, dialog=current)
        raise


def choose(backend: Backend, selector: str, *, bridge_timeout: float = 2.0, timeout: float = 20.0) -> JsonObject:
    before, target = _selection(backend, selector)
    dialog_type = before.get("dialog_type")
    if type(dialog_type) is not int or dialog_type == 2:
        raise ClientError(
            "input_required", "当前页面需要文本输入或页面类型未知，未发送选择。", {"dialog_type": dialog_type}
        )
    link_id = target.get("link_id")
    if type(link_id) is not int:
        raise ClientError("choice_required", "选项缺少可发送的编号，未发送选择。", {"choice": target})

    def send(_: JsonObject) -> None:
        bridge = BridgeClient(backend.root, backend.name, backend.instance)
        bridge.script_center("talk_more", dialog_type=dialog_type, choice=1, selection=link_id, timeout=bridge_timeout)

    after = _advance(backend, "center_choose", before, send, timeout, {"choice": target})
    return {"status": "advanced", "choice": target, "before": before, "after": after}


def click(backend: Backend, selector: str, *, bridge_timeout: float = 2.0, timeout: float = 20.0) -> JsonObject:
    before, target = _selection(backend, selector)
    rect = target.get("game_rect")
    if not isinstance(rect, dict) or any(type(rect.get(key)) is not int for key in ("left", "top", "right", "bottom")):
        raise ClientError("layout_unavailable", "目标选项没有可用的游戏内矩形，未点击。", {"choice": target})
    x = (cast(int, rect["left"]) + cast(int, rect["right"])) // 2
    y = (cast(int, rect["top"]) + cast(int, rect["bottom"])) // 2

    def send(_: JsonObject) -> None:
        BridgeClient(backend.root, backend.name, backend.instance).script_center(
            "click", x=x, y=y, timeout=bridge_timeout
        )

    position: JsonObject = {"x": x, "y": y}
    after = _advance(backend, "center_click", before, send, timeout, {"target": target, "position": position})
    return {"status": "clicked", "target": target, "position": position, "before": before, "after": after}
