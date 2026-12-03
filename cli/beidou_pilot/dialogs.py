"""原生打开 NPC，并按客户端当前正文、选项与投影坐标处理对话页。"""

import os
import time
from collections.abc import Callable
from typing import cast

from . import win32_input
from .backend import Backend, ClientError, JsonObject
from .snapshot import BUTTONS, collect
from .bridge import BridgeClient
from .workflow_window import INTERACTION_ENV, require_interaction_window


TASK_DIALOG_PROXY = 9010000
DUIY_CUSTOM_WINDOW_TEMPLATE = 9010009
DUIY_CUSTOM_WINDOW_VTABLES = ("0xafd0c4", "0xafd078", "0xafd074")
DUIY_CUSTOM_WINDOW_CONTROLS = frozenset({2000, 2030, 2031, 2032})


def choose(values: list[JsonObject], selector: str, field: str = "text") -> JsonObject:
    exact = [v for v in values if str(v.get(field, "")).strip() == selector.strip() or v.get("ref") == selector]
    if not exact and selector.isdecimal():
        exact = [v for v in values if v.get("link_id") == int(selector) or v.get("template_id") == int(selector)]
    if not exact:
        exact = [v for v in values if selector in str(v.get(field, ""))]
    if len(exact) != 1:
        raise ClientError(
            "ambiguous_target" if exact else "target_not_found",
            "请按当前快照中的文字、ID或引用指定唯一目标。",
            {"selector": selector, "candidates": values},
        )
    return exact[0]


def click_rect(
    backend: Backend, rect: JsonObject | None, before_dispatch: Callable[[], None] | None = None
) -> JsonObject:
    if rect is None:
        raise ClientError("layout_unavailable", "当前目标没有可用的屏幕矩形，请重新 snapshot。")
    stage = backend.read("stage")
    geometry = cast(JsonObject, stage["game_geometry"])
    x = (cast(int, rect["left"]) + cast(int, rect["right"])) // 2
    y = (cast(int, rect["top"]) + cast(int, rect["bottom"])) // 2
    if not (
        cast(int, geometry["x"]) <= x < cast(int, geometry["x"]) + cast(int, geometry["width"])
        and cast(int, geometry["y"]) <= y < cast(int, geometry["y"]) + cast(int, geometry["height"])
    ):
        raise ClientError("target_offscreen", "目标当前不在游戏窗口内，未发送点击。", {"rect": rect})
    if before_dispatch is not None:
        before_dispatch()
    if INTERACTION_ENV in os.environ:
        require_interaction_window(BridgeClient(backend.root, backend.name, backend.instance).snapshot(), "quest")
    win32_input.click_root(backend, x, y)
    return {"input": "win32_window_message"}


def act(
    backend: Backend,
    action: str,
    selector: str | None = None,
    before_dispatch: Callable[[JsonObject], None] | None = None,
) -> JsonObject:
    raw = backend.read("dialog")
    if raw["dialog_open"] is not True:
        raise ClientError("no_dialog", "当前没有已识别的NPC对话。")
    if before_dispatch is not None:
        before_dispatch(raw)
    dialog: JsonObject = {
        "open": raw["dialog_open"],
        "choices": raw["choices"],
        "buttons": [
            {**a, "action": BUTTONS.get(cast(int, a["control_id"]), str(a["control_id"]))}
            for a in cast(list[JsonObject], raw["buttons"])
        ],
    }
    if selector and selector.startswith("@"):
        snapshot = collect(backend, all_entities=True)
        dialog = cast(JsonObject, snapshot["dialog"])
    if action == "select":
        target = choose(cast(list[JsonObject], dialog["choices"]), cast(str, selector))
    else:
        candidates = cast(list[JsonObject], dialog["buttons"])
        if action == "next" and dialog["choices"]:
            raise ClientError(
                "choice_required", "当前需要选择菜单项，请使用 dialog select。", {"choices": dialog["choices"]}
            )
        target = next((a for a in candidates if a["action"] == action), None)
        if target is None and action == "next":
            target = next((a for a in candidates if a["action"] == "confirm"), None)
        if target is None:
            raise ClientError("button_not_available", "当前页没有该按钮。", {"action": action, "buttons": candidates})
    click_rect(
        backend,
        cast(JsonObject | None, target["root_rect"]),
        before_dispatch=(None if before_dispatch is None else lambda: before_dispatch(backend.read("dialog"))),
    )
    return {"action": action, "target": target, "dialog": backend.read("dialog"), "state": backend.read("observe")}


def advance(backend: Backend, *, accept: bool = False, seconds: float = 20) -> JsonObject:
    deadline = time.monotonic() + seconds
    pages: list[JsonObject] = []
    while time.monotonic() < deadline:
        d = backend.read("dialog")
        if d["dialog_open"] is not True:
            return {"status": "closed", "pages": pages, "state": backend.read("observe")}
        if d["choices"]:
            return {"status": "choice_required", "pages": pages, "dialog": d}
        kind = d["dialog_type"]
        if kind == 1 and not accept:
            return {"status": "confirmation_required", "pages": pages, "dialog": d}
        if kind not in (0, 1):
            return {"status": "input_required", "pages": pages, "dialog": d}
        pages.append({"npc_id": d["npc_id"], "lines": d["lines"]})
        result = act(backend, "yes" if kind == 1 else "next")
        after = cast(JsonObject, result["dialog"])
        if [after["npc_id"], after["dialog_type"], after["lines"]] == [d["npc_id"], d["dialog_type"], d["lines"]]:
            return {"status": "unchanged", "pages": pages, "dialog": after}
    return {"status": "budget_reached", "pages": pages, "dialog": backend.read("dialog")}


def talk(backend: Backend, selector: str, before_dispatch: Callable[[], None] | None = None) -> JsonObject:
    state = collect(backend, all_entities=True)
    npc = choose(cast(list[JsonObject], state.get("npcs", [])), selector, "name")
    current = cast(JsonObject, state["dialog"])
    if current["open"]:
        if current["npc_id"] == npc["template_id"]:
            return {"status": "already_open", "dialog": current}
        raise ClientError("dialog_blocks_talk", "请先结束当前NPC对话。", {"dialog": current})
    existing_shop = backend.read("shop")
    if existing_shop.get("open"):
        if existing_shop.get("npc_id") == npc["template_id"]:
            return {"status": "already_open", "npc": npc, "shop": existing_shop}
        raise ClientError("shop_blocks_talk", "请先退出当前商店再与另一NPC交互。")
    baseline_ui = backend.read("ui")
    baseline_windows = baseline_ui.get("windows")
    baseline_refs = (
        {
            window["instance_ref"]
            for window in baseline_windows
            if isinstance(window, dict) and isinstance(window.get("instance_ref"), str)
        }
        if isinstance(baseline_windows, list)
        else None
    )
    if before_dispatch is not None:
        before_dispatch()
    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    transport_error: ClientError | None = None
    transport_sent = False
    try:
        request = bridge.npc_talk(
            cast(int, npc["object_id"]), cast(int, npc["template_id"]), cast(int, npc["x"]), cast(int, npc["y"])
        )
        transport_sent = True
    except ClientError as error:
        if error.code == "npc_talk_rejected":
            raise
        if error.code not in {"npc_talk_publish_failed", "npc_talk_not_confirmed"}:
            raise
        request = error.details
        transport_error = error

    def observe(read: Callable[[], JsonObject], candidate: JsonObject | None) -> JsonObject:
        try:
            return read()
        except ClientError as error:
            if not transport_sent:
                raise
            raise ClientError(
                "talk_not_confirmed",
                "原生调用已发送，但窗口观察失败；结果未知，勿重放。",
                {
                    "talk_result": "unknown",
                    "npc": npc,
                    "request": request,
                    "observation_error": {
                        "code": error.code,
                        "message": error.message,
                        "details": error.details,
                    },
                    "observed_candidate": candidate,
                },
            ) from error

    deadline = time.monotonic() + 2.0
    while True:
        d = observe(lambda: backend.read("dialog"), None)
        if d.get("dialog_open") is True:
            if d.get("npc_id") == npc["template_id"]:
                return {"status": "opened", "npc": npc, "dialog": d, "request": request}
            if d.get("npc_id") == TASK_DIALOG_PROXY and d.get("focused_talk_dialog_open") is True:
                return {"status": "opened", "npc": npc, "dialog": d, "dialog_npc_proxy": True, "request": request}
            raise ClientError(
                "talk_not_confirmed",
                "原生调用后打开了其他 NPC 对话；请核对现场，勿重放。",
                {"talk_result": "unknown", "npc": npc, "dialog": d, "request": request},
            )
        shop = observe(lambda: backend.read("shop"), {"dialog": d})
        if shop.get("open"):
            if shop.get("npc_id") == npc["template_id"]:
                return {"status": "shop_opened", "npc": npc, "shop": shop, "request": request}
            raise ClientError(
                "talk_not_confirmed",
                "原生调用后打开了其他 NPC 商店；请核对现场，勿重放。",
                {"talk_result": "unknown", "npc": npc, "shop": shop, "request": request},
            )
        if transport_sent and baseline_refs is not None and npc.get("template_id") == DUIY_CUSTOM_WINDOW_TEMPLATE:
            ui = observe(lambda: backend.read("ui"), {"dialog": d, "shop": shop})
            windows = ui.get("windows")
            ui_dialog = ui.get("dialog")
            if isinstance(windows, list) and isinstance(ui_dialog, dict):
                focused = ui_dialog.get("focused_window")
                handler = ui_dialog.get("keyboard_handler")
                candidates: list[JsonObject] = []
                new_window_count = 0
                for raw_window in windows:
                    if not isinstance(raw_window, dict):
                        continue
                    window = cast(JsonObject, raw_window)
                    window_ref = window.get("instance_ref")
                    buttons = window.get("buttons")
                    vtables = window.get("vtables")
                    control_ids = (
                        {button.get("control_id") for button in buttons if isinstance(button, dict)}
                        if isinstance(buttons, list)
                        else set()
                    )
                    if not isinstance(window_ref, str) or window_ref in baseline_refs:
                        continue
                    new_window_count += 1
                    if (
                        not isinstance(vtables, list)
                        or tuple(vtables) != DUIY_CUSTOM_WINDOW_VTABLES
                        or window.get("width") != 290
                        or window.get("height") != 541
                        or not DUIY_CUSTOM_WINDOW_CONTROLS.issubset(control_ids)
                        or not isinstance(focused, dict)
                        or not isinstance(handler, dict)
                    ):
                        continue
                    focus_ref = focused.get("instance_ref")
                    handler_ref = handler.get("instance_ref")
                    focus_matches = (
                        focus_ref == window_ref
                        if isinstance(focus_ref, str)
                        else (
                            isinstance(focused.get("address"), str) and focused.get("address") == window.get("address")
                        )
                    )
                    handler_address_matches = False
                    window_address = window.get("address")
                    handler_address = handler.get("address")
                    if isinstance(window_address, str) and isinstance(handler_address, str):
                        try:
                            handler_address_matches = int(handler_address, 16) == int(window_address, 16) + 4
                        except ValueError:
                            handler_address_matches = False
                    handler_matches = (
                        (handler_ref is None or handler_ref == window_ref)
                        and handler.get("vtables") == ["0xafd078"]
                        and handler_address_matches
                    )
                    if focus_matches and handler_matches:
                        candidates.append(window)
                if new_window_count == 1 and len(candidates) == 1:
                    current_bridge = observe(lambda: bridge.snapshot(), candidates[0])
                    character = current_bridge.get("character")
                    same_identity = (
                        current_bridge.get("instance_id") == request.get("instance_id")
                        and current_bridge.get("run_id") == request.get("run_id")
                        and current_bridge.get("pid") == request.get("pid")
                        and current_bridge.get("scene_generation") == request.get("scene_generation")
                        and isinstance(character, dict)
                        and character.get("id") == request.get("character_id")
                    )
                    if not same_identity:
                        raise ClientError(
                            "talk_not_confirmed",
                            "原生调用后客户端身份或场景已变化；自定义 NPC 窗口结果未知，勿重放。",
                            {"talk_result": "unknown", "npc": npc, "window": candidates[0], "request": request},
                        )
                    return {
                        "status": "npc_window_opened",
                        "npc": npc,
                        "window": candidates[0],
                        "request": request,
                    }
        if time.monotonic() >= deadline:
            raise ClientError(
                "talk_not_confirmed",
                "未确认目标 NPC 对话或商店；请核对现场，勿重放。",
                {
                    "talk_result": "unknown",
                    "npc": npc,
                    "request": request,
                    "transport_error": transport_error.code if transport_error is not None else None,
                },
            )
        time.sleep(0.05)
