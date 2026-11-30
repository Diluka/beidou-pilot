"""原生打开 NPC，并按客户端当前正文、选项与投影坐标处理对话页。"""

import time
from collections.abc import Callable
from typing import cast

from .backend import Backend, ClientError, JsonObject
from .snapshot import BUTTONS, collect
from .bridge import BridgeClient


DIALOG_NPC_PROXIES = frozenset({(1032001, 9010000)})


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
    return backend.desktop([{"action": "click", "x": x, "y": y}, {"action": "wait", "seconds": 0.4}])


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
    if before_dispatch is not None:
        before_dispatch()
    transport_error: ClientError | None = None
    try:
        request = BridgeClient(backend.root, backend.name, backend.instance).npc_talk(
            cast(int, npc["object_id"]), cast(int, npc["template_id"]), cast(int, npc["x"]), cast(int, npc["y"])
        )
    except ClientError as error:
        if error.code == "npc_talk_rejected":
            raise
        if error.code not in {"npc_talk_publish_failed", "npc_talk_not_confirmed"}:
            raise
        request = error.details
        transport_error = error
    deadline = time.monotonic() + 2.0
    while True:
        d = backend.read("dialog")
        if d.get("dialog_open") is True:
            if d.get("npc_id") == npc["template_id"]:
                return {"status": "opened", "npc": npc, "dialog": d, "request": request}
            proxy = (npc["template_id"], d.get("npc_id"))
            if proxy in DIALOG_NPC_PROXIES and d.get("focused_talk_dialog_open") is True:
                return {"status": "opened", "npc": npc, "dialog": d, "dialog_npc_proxy": True, "request": request}
            raise ClientError(
                "talk_not_confirmed",
                "原生调用后打开了其他 NPC 对话；请核对现场，勿重放。",
                {"talk_result": "unknown", "npc": npc, "dialog": d, "request": request},
            )
        shop = backend.read("shop")
        if shop.get("open"):
            if shop.get("npc_id") == npc["template_id"]:
                return {"status": "shop_opened", "npc": npc, "shop": shop, "request": request}
            raise ClientError(
                "talk_not_confirmed",
                "原生调用后打开了其他 NPC 商店；请核对现场，勿重放。",
                {"talk_result": "unknown", "npc": npc, "shop": shop, "request": request},
            )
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
