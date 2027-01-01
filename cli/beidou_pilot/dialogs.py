"""原生打开 NPC，并按客户端当前正文、选项与投影坐标处理对话页。"""

import json
import os
import time
from collections.abc import Callable
from typing import cast

from . import win32_input
from .backend import Backend, ClientError, JsonObject
from .snapshot import BUTTONS, collect
from .bridge import BridgeClient, require_input_idle
from .control_lease import CHARACTER_ENV, TOKEN_ENV, require_maintenance
from .ui_workflow import Operation, Workflow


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
    geometry = stage.get("game_geometry")
    if not isinstance(geometry, dict):
        raise ClientError("game_geometry_unavailable", "无法核对游戏窗口位置，未发送点击。")
    x = (cast(int, rect["left"]) + cast(int, rect["right"])) // 2
    y = (cast(int, rect["top"]) + cast(int, rect["bottom"])) // 2
    if not (
        cast(int, geometry["x"]) <= x < cast(int, geometry["x"]) + cast(int, geometry["width"])
        and cast(int, geometry["y"]) <= y < cast(int, geometry["y"]) + cast(int, geometry["height"])
    ):
        raise ClientError("target_offscreen", "目标当前不在游戏窗口内，未发送点击。", {"rect": rect})
    if before_dispatch is not None:
        before_dispatch()
    win32_input.click_root(backend, x, y)
    return {"input": "win32_window_message"}


def act(
    backend: Backend,
    action: str,
    selector: str | None = None,
    before_dispatch: Callable[[JsonObject], None] | None = None,
) -> JsonObject:
    target = _dispatch(backend, backend.read("dialog"), action, selector, before_dispatch)
    return {"action": action, "target": target, "dialog": backend.read("dialog"), "state": backend.read("observe")}


def _dispatch(
    backend: Backend,
    raw: JsonObject,
    action: str,
    selector: str | None = None,
    before_dispatch: Callable[[JsonObject], None] | None = None,
) -> JsonObject:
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
    return target


def _confirmed_closed(page: JsonObject) -> bool:
    # 无 CUITalk 和采样中窗口引用变化都可能返回 null，需三个来源与登记数共同确认。
    return (
        "dialog_open" in page
        and (page["dialog_open"] is False or page["dialog_open"] is None)
        and page.get("script_dialog_open") is False
        and page.get("focused_talk_dialog_open") is False
        and page.get("registered_talk_dialog_open") is False
        and type(page.get("registered_talk_count")) is int
        and page["registered_talk_count"] == 0
        and page.get("dialog_address") is None
        and page.get("npc_id") is None
        and page.get("dialog_type") is None
    )


def dismiss_notice(backend: Backend, npc_id: int | None) -> JsonObject:
    """只结束主控交接时遇到的探索说明页，派发一次后只观察。"""
    attempted = False
    try:
        require_maintenance()
        cid = backend.runtime.character_id
        token = os.environ.get(TOKEN_ENV)
        if npc_id != 9000066 or not cid or cid <= 0 or not token or os.environ.get(CHARACTER_ENV) != str(cid):
            raise ClientError("notice_target_invalid", "缺少原角色的主控交接或目标不是探索说明页。")
        try:
            lease = json.loads(backend.paths.control_lease.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise ClientError("lease_unavailable", "无法核实主控交接租约。") from error
        bridge = BridgeClient(backend.root, backend.name, backend.instance)
        source = bridge.snapshot()
        if (
            not isinstance(lease, dict)
            or lease.get("owner") != "supply"
            or lease.get("sender") != "agent-operation"
            or lease.get("token") != token
            or lease.get("run_id") != source["run_id"]
            or lease.get("instance_id") != source["instance_id"]
            or source["run_id"] != backend.runtime.run_id
            or not source["ready"]
            or not source["character"]
            or source["character"]["id"] != cid
        ):
            raise ClientError("notice_identity_changed", "任务说明页不属于原主控交接的实例或角色。")

        def confirmed_closed(page: JsonObject) -> bool:
            shop = backend.read("shop")
            require_input_idle(bridge, source["instance_id"], source["run_id"])
            state = bridge.snapshot()
            if (
                not state["ready"]
                or not state["character"]
                or state["character"]["id"] != cid
                or any(state[k] != source[k] for k in ("pid", "instance_id", "run_id", "map_id", "scene_generation"))
                or shop.get("open") is not False
                or shop.get("quantity_dialog") is not None
            ):
                raise ClientError("notice_scene_changed", "角色、场景已变化或有商店占用。")
            for view in (page, shop):
                client = view.get("client")
                if (
                    not isinstance(client, dict)
                    or client.get("run_id") != source["run_id"]
                    or view.get("instance_id") != source["instance_id"]
                    or view.get("scene_generation") != source["scene_generation"]
                    or view.get("unavailable") != []
                ):
                    raise ClientError("notice_observation_changed", "对话或商店观察不完整或不属于当前场景。")
            return _confirmed_closed(page)

        result: JsonObject = {"npc_id": npc_id, "character_id": cid}
        original = backend.read("dialog")
        lines = original.get("lines")
        target = None

        def verify_page(page: JsonObject) -> JsonObject:
            focus = page.get("focused_window")
            buttons = page.get("buttons")
            if (
                page.get("dialog_open") is not True
                or page.get("script_dialog_open") is not False
                or page.get("focused_talk_dialog_open") is not True
                or page.get("registered_talk_dialog_open") is not True
                or type(page.get("registered_talk_count")) is not int
                or page["registered_talk_count"] != 1
                or page.get("npc_id") != npc_id
                or type(page.get("dialog_type")) is not int
                or page["dialog_type"] != 0
                or page.get("choices") != []
                or page.get("lines") != lines
                or page.get("dialog_address") != original["dialog_address"]
                or not isinstance(focus, dict)
                or focus.get("address") != original["dialog_address"]
                or focus.get("type_name") != "CUITalk"
                or not isinstance(buttons, list)
                or len(buttons) != 2
                or not all(isinstance(b, dict) and type(b.get("control_id")) is int for b in buttons)
                or {b["control_id"] for b in buttons} != {1, 2}
            ):
                raise ClientError("notice_changed", "未确认同一张唯一聚焦的无选项探索说明页。")
            return next(b for b in buttons if b["control_id"] == 2)

        def verify(page: JsonObject) -> None:
            nonlocal target, attempted
            if confirmed_closed(page):
                raise ClientError("no_dialog", "任务说明页已关闭。")
            end = verify_page(page)
            rect = end.get("root_rect")
            if (
                end.get("click_validation") != "verified-observed-case"
                or not isinstance(rect, dict)
                or not all(type(rect.get(k)) is int for k in ("left", "right", "top", "bottom"))
                or rect["left"] >= rect["right"]
                or rect["top"] >= rect["bottom"]
                or (target is not None and rect != target)
            ):
                raise ClientError("notice_layout_changed", "说明页的结束按钮无法确认或仍在移动。")
            # 选定控件、派发前各核验一次。第二次通过后，回执丢失不再视为未派发。
            attempted = target is not None
            target = rect

        def observe_notice() -> JsonObject | None:
            page = backend.read("dialog") if attempted else original
            if confirmed_closed(page):
                return None
            if attempted and page.get("dialog_address") != original["dialog_address"]:
                raise ClientError("notice_not_closed", "未确认说明页关闭。")
            return page

        def before_end() -> None:
            if (
                original.get("npc_id") != npc_id
                or not isinstance(original.get("dialog_address"), str)
                or not original["dialog_address"]
                or not isinstance(lines, list)
                or not lines
                or not all(isinstance(line, str) and line.strip() for line in lines)
            ):
                raise ClientError("notice_unrecognized", "未确认任务说明页的来源和正文。")
            verify_page(original)
            time.sleep(0.6)  # 保留原版窗口滑入的稳定时间，随后重新选定并复核结束按钮。

        def end_notice(_: JsonObject | None) -> None:
            _dispatch(backend, backend.read("dialog"), "end", before_dispatch=verify)

        flow = Workflow(result, before_end)
        closing = Operation(
            "notice_end",
            observe_notice,
            lambda page: page is None,
            end_notice,
            ("notice_not_closed", "未确认说明页关闭。"),
        )
        try:
            outcome = flow.ensure(closing, wait=1.5, observe_on_error=())
        except ClientError as error:
            if not attempted and error.code == "no_dialog" and confirmed_closed(backend.read("dialog")):
                return {"npc_id": npc_id, "character_id": cid, "status": "already_closed"}
            raise
        return {**result, "status": "dismissed" if outcome.attempts else "already_closed"}
    except ClientError as error:
        details: JsonObject = {"cause": error.code}
        if "workflow" in error.details:
            details["workflow"] = error.details["workflow"]
        if attempted and error.code not in ("win32_input_rejected", "win32_input_pending", "game_geometry_unavailable"):
            raise ClientError("agent_notice_unconfirmed", "结束说明页结果未知，勿重放。", details) from error
        raise ClientError("agent_notice_rejected", error.message, details) from error


def advance(backend: Backend, *, accept: bool = False, seconds: float = 20) -> JsonObject:
    deadline = time.monotonic() + seconds
    pages: list[JsonObject] = []
    flow = Workflow({}, lambda: None)

    def observe_page() -> JsonObject:
        nonlocal current
        current = backend.read("dialog")
        return current

    def known(page: JsonObject) -> bool:
        return page["dialog_open"] is True or _confirmed_closed(page)

    def resolve(page: JsonObject) -> JsonObject:
        if known(page):
            return page
        return flow.wait_for(
            "dialog_observe",
            observe_page,
            known,
            wait=max(0, deadline - time.monotonic()),
            failure=("dialog_not_confirmed", "未确认当前对话页或窗口关闭，勿重放。"),
        )

    def original_invalidated(page: JsonObject) -> bool:
        return (
            page["dialog_open"] is not True
            or bool(page["choices"])
            or any(page[key] != original[key] for key in ("npc_id", "dialog_type", "lines"))
        )

    def turn(page: JsonObject) -> None:
        _dispatch(backend, page, action)

    current = backend.read("dialog")
    while time.monotonic() < deadline:
        if _confirmed_closed(current):
            return {"status": "closed", "pages": pages, "state": backend.read("observe")}
        if current["dialog_open"] is not True:
            current = resolve(current)
            continue
        if current["choices"]:
            return {"status": "choice_required", "pages": pages, "dialog": current}
        kind = current["dialog_type"]
        if kind == 1 and not accept:
            return {"status": "confirmation_required", "pages": pages, "dialog": current}
        if kind not in (0, 1):
            return {"status": "input_required", "pages": pages, "dialog": current}
        action = "yes" if kind == 1 else "next"
        original = current
        entry = {"npc_id": original["npc_id"], "lines": original["lines"]}
        node = Operation(
            f"dialog_{action}", observe_page, original_invalidated, turn, ("dialog_unchanged", "对话正文未变。")
        )
        try:
            outcome = flow.ensure(node, observe_on_error=())
        except ClientError as error:
            if error.code == "dialog_unchanged":
                return {"status": "unchanged", "pages": [*pages, entry], "dialog": current}
            raise
        # 窗口切换的空帧也会使原按钮失效。先等可判定的页面，再判断这次输入有无进展。
        current = resolve(outcome.state)
        if outcome.attempts:
            pages.append(entry)
            if not original_invalidated(current):
                return {"status": "unchanged", "pages": pages, "dialog": current}
    return {"status": "budget_reached", "pages": pages, "dialog": current}


def talk(backend: Backend, selector: str, before_dispatch: Callable[[], None] | None = None) -> JsonObject:
    state = collect(backend, all_entities=True)
    npc = choose(cast(list[JsonObject], state.get("npcs", [])), selector, "name")
    current = cast(JsonObject, state["dialog"])
    baseline_refs: set[str] | None = None
    request: JsonObject | None = None
    transport_error: ClientError | None = None
    transport_sent = False
    bridge: BridgeClient | None = None

    def publish(_: JsonObject | None) -> None:
        nonlocal bridge, request, transport_sent, transport_error
        bridge = BridgeClient(backend.root, backend.name, backend.instance)
        try:
            request = bridge.npc_talk(
                cast(int, npc["object_id"]), cast(int, npc["template_id"]), cast(int, npc["x"]), cast(int, npc["y"])
            )
            transport_sent = True
        except ClientError as error:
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

    def window_state() -> JsonObject | None:
        nonlocal baseline_refs
        if request is None:
            if current["open"]:
                if current["npc_id"] == npc["template_id"]:
                    return {"status": "already_open", "dialog": current}
                raise ClientError("dialog_blocks_talk", "请先结束当前NPC对话。", {"dialog": current})
            existing_shop = backend.read("shop")
            if existing_shop.get("open"):
                if existing_shop.get("npc_id") == npc["template_id"]:
                    return {"status": "already_open", "npc": npc, "shop": existing_shop}
                raise ClientError("shop_blocks_talk", "请先退出当前商店再与另一NPC交互。")
            baseline_windows = backend.read("ui").get("windows")
            if isinstance(baseline_windows, list):
                baseline_refs = {
                    window["instance_ref"]
                    for window in baseline_windows
                    if isinstance(window, dict) and isinstance(window.get("instance_ref"), str)
                }
            return None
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
                    assert bridge is not None
                    current_bridge = observe(bridge.snapshot, candidates[0])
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
        return None

    flow = Workflow({}, before_dispatch or (lambda: None))
    opening = Operation(
        "npc_talk",
        window_state,
        lambda result: result is not None,
        publish,
        ("talk_not_confirmed", "未确认目标 NPC 对话或商店；请核对现场，勿重放。"),
    )
    try:
        result = flow.ensure(opening, wait=2.0).state
    except ClientError as error:
        if error.code == "talk_not_confirmed" and "talk_result" not in error.details:
            error.details.update(
                talk_result="unknown",
                npc=npc,
                request=request,
                transport_error=transport_error.code if transport_error is not None else None,
            )
        raise
    assert result is not None
    return result
