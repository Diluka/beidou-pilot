"""读取真实快捷键绑定，并通过普通拖动绑定物品或技能。"""

from collections.abc import Callable
from typing import cast

from . import ui, window_ui
from .backend import Backend, ClientError, JsonObject
from .engines.character import CharacterSnapshot
from .engines.hotkeys import Binding, BindingKind, HotkeysSnapshot, QuickSlot
from .engines.ui import SkillsView, UIWindow
from .items import prepare_slot, read_inventory
from .ui_workflow import Operation, Workflow


BINDING_TYPES: dict[BindingKind, int] = {"skill": 1, "item": 2}
SkillPage = tuple[UIWindow, SkillsView]
SourcePoint = Callable[[], tuple[int, int]]


def read_hotkeys(backend: Backend) -> HotkeysSnapshot:
    snapshot = cast(HotkeysSnapshot, backend.read("hotkeys"))
    if snapshot["unavailable"]:
        raise ClientError("hotkeys_unavailable", "当前快捷键读数不可用。", {"unavailable": snapshot["unavailable"]})
    return snapshot


def bind_item(backend: Backend, item_id: int, key: str) -> JsonObject:
    return _bind(backend, "item", item_id, key)


def bind_skill(backend: Backend, skill_id: int, key: str) -> JsonObject:
    return _bind(backend, "skill", skill_id, key)


def _item_source(flow: Workflow, backend: Backend, identifier: int) -> SourcePoint:
    # CDraggableItem::MapFuncKey 原生白名单(0x4F3C59)，203回城卷会直接拒绝。
    if (
        identifier // 10000 not in {200, 201, 202, 205, 212, 221, 226, 227, 236, 238, 245}
        and identifier // 1000 != 2109
        and identifier != 2100067
    ):
        raise ClientError(
            "native_item_not_bindable",
            "本客户端原生不允许将该物品映射到快捷键，请从背包使用。",
            {
                "item_id": identifier,
                "category": identifier // 10000,
                "rule": "CDraggableItem::MapFuncKey consumption whitelist",
            },
        )
    inventory = read_inventory(backend, 2)
    item = next((entry for entry in inventory["items"] if entry["item_id"] == identifier), None)
    if item is None:
        raise ClientError("item_missing", "消费背包中没有该物品。", {"item_id": identifier})
    slot = item["slot"]
    bag = prepare_slot(flow, backend, 2, slot)

    def point() -> tuple[int, int]:
        current = read_inventory(backend, 2)
        if not any(entry["slot"] == slot and entry["item_id"] == identifier for entry in current["items"]):
            raise ClientError("inventory_changed", "消费背包来源已变化，未执行绑定。")
        return bag.point(2, slot)

    return point


def _skill_tab(backend: Backend, observe: Callable[[], SkillPage], tab: int) -> Operation[SkillPage]:
    return Operation(
        "skill_tab",
        observe,
        lambda page: page[1]["selected_tab"] == tab,
        lambda page: ui.click_window(backend, page[0], 19 + tab * 35, 34),
        ("skill_tab_not_confirmed", "未确认技能页切换。"),
    )


def _skill_scroll(backend: Backend, observe: Callable[[], SkillPage], first: int, down: bool) -> Operation[SkillPage]:
    def scroll(_: SkillPage) -> None:
        backend.read("desktop", "scroll", "down" if down else "up", "--ticks", "1")

    return Operation(
        "skill_scroll",
        observe,
        lambda page: page[1]["first_index"] > first if down else page[1]["first_index"] < first,
        scroll,
        ("skill_scroll_not_confirmed", "技能列表滚动未确认，已停止绑定。"),
    )


def _skill_row(skills: SkillsView, identifier: int) -> int:
    if identifier not in skills["ids"]:
        raise ClientError("skill_not_in_ui", "当前角色技能页没有该技能。", {"skill_id": identifier})
    return skills["ids"].index(identifier) - skills["first_index"]


def _skill_source(flow: Workflow, backend: Backend, identifier: int) -> SourcePoint:
    learned = cast(CharacterSnapshot, backend.read("character"))
    if not learned["skills_complete"]:
        raise ClientError("skills_unavailable", "当前已学技能记录不完整。")
    skill = learned["skills"].get(str(identifier))
    if skill is None or skill["level"] < 1:
        raise ClientError("skill_not_learned", "当前角色尚未学会该技能。", {"skill_id": identifier})

    opening = window_ui.open_window(backend, "skills")
    if opening.observe() is None:
        flow.ensure(window_ui.focus_game(backend), wait=0.3)
    window = flow.ensure(opening, attempts=2, wait=0.5).state
    assert window is not None
    active = window_ui.activate_window(backend, "skills", window["instance_ref"])
    flow.ensure(active, attempts=2, wait=0.2)

    def observe() -> SkillPage:
        current = active.observe()
        if current is None or current["skills"] is None:
            raise ClientError("skills_ui_unavailable", "当前技能窗口列表不可用。")
        return current, current["skills"]

    window, skills = observe()
    initial_tab = skills["selected_tab"]
    for tab in range(skills["tab_count"]):
        if identifier in skills["ids"]:
            break
        if tab != initial_tab:
            window, skills = flow.ensure(_skill_tab(backend, observe, tab), attempts=2, wait=0.3).state

    row = _skill_row(skills, identifier)
    if not 0 <= row < 4:
        flow.once("skill_scroll", lambda: ui.click_window(backend, window, 100, 130))
        for _ in range(len(skills["ids"])):
            scroll = _skill_scroll(backend, observe, skills["first_index"], row >= 4)
            window, skills = flow.ensure(scroll, wait=0.3).state
            row = _skill_row(skills, identifier)
            if 0 <= row < 4:
                break
        else:
            raise ClientError("skill_not_visible", "目标技能尚未滚入可见行。", {"skill_id": identifier})

    def point() -> tuple[int, int]:
        current, page = observe()
        rect = current["root_rect"]
        row = _skill_row(page, identifier)
        if rect is None or not 0 <= row < 4:
            raise ClientError("skill_not_visible", "目标技能不在可见行。", {"skill_id": identifier})
        # CUISkill 原生严格图标命中矩形 (10,102)-(42,134)，每行下移40。
        return rect["left"] + 26, rect["top"] + 118 + row * 40

    return point


def _quickslot(snapshot: HotkeysSnapshot, key: str) -> QuickSlot:
    aliases = {
        "shift": "Shift_L",
        "ctrl": "Control_L",
        "control": "Control_L",
        "alt": "Alt_L",
        "pgup": "Prior",
        "pageup": "Prior",
        "pgdn": "Next",
        "pagedown": "Next",
        "ins": "Insert",
        "del": "Delete",
    }
    name = aliases.get(key.casefold(), key)
    target = next(
        (slot for slot in snapshot["quickslots"] if slot["key"] and slot["key"].casefold() == name.casefold()), None
    )
    if target is None:
        raise ClientError("hotkey_not_in_quickbar", "目标键尚未在当前快捷栏中定位。", {"key": key})
    return target


def _binding(snapshot: HotkeysSnapshot, code: int) -> Binding:
    current = next((entry for entry in snapshot["bindings"] if entry["key_code"] == code), None)
    if current is None:
        raise ClientError("hotkeys_unavailable", "当前快捷键绑定记录不可用。", {"key_code": code})
    return current


def _matches(state: HotkeysSnapshot, code: int, kind: BindingKind, identifier: int) -> bool:
    current = _binding(state, code)
    return current["type"] == BINDING_TYPES[kind] and current["id"] == identifier


def _ready(state: HotkeysSnapshot) -> None:
    if state["drag_object"] is not None:
        raise ClientError(
            "hotkey_drag_pending",
            "鼠标仍持有上次拖起的对象，请先正常落下或取消。",
            {"drag_object": state["drag_object"]},
        )
    if not state["quickslots_open"]:
        raise ClientError("quickbar_closed", "当前快捷栏已经收起，请先展开快捷栏。")


def _drag_binding(
    backend: Backend, target: QuickSlot, kind: BindingKind, identifier: int, source: SourcePoint, details: JsonObject
) -> Operation[HotkeysSnapshot]:
    """只从已可见的来源拖动一次，不开窗、切页或滚动。"""
    code = target["key_code"]
    name = target["key"]
    assert name is not None

    def observe() -> HotkeysSnapshot:
        state = read_hotkeys(backend)
        current = _binding(state, code)
        details.update(type_after=current["type"], id_after=current["id"], drag_object=state["drag_object"])
        return state

    def drag(_: HotkeysSnapshot) -> None:
        source_x, source_y = source()
        status = next((entry for entry in ui.read_ui(backend)["windows"] if entry["vtables"][0] == "0xb3ba80"), None)
        if status is None or status["root_rect"] is None:
            raise ClientError("quickbar_position_unavailable", "当前快捷栏或来源窗口根坐标不可用。")
        # 确认来源后按最新快捷栏布局找键，原点和格位必须来自同一次观察。
        state = read_hotkeys(backend)
        _ready(state)
        slot = _quickslot(state, name)
        if slot["key_code"] != code:
            raise ClientError("hotkey_not_in_quickbar", "目标键位已变化，未执行绑定。", {"key": name})
        target_x = status["root_rect"]["left"] + state["origin_x"] + slot["local_x"] + 16
        target_y = status["root_rect"]["top"] + state["origin_y"] + slot["local_y"] + 16
        details.update(source={"x": source_x, "y": source_y}, target={"x": target_x, "y": target_y})
        backend.desktop(
            [{"action": "drag", "from_x": source_x, "from_y": source_y, "to_x": target_x, "to_y": target_y}]
        )

    return Operation(
        "hotkey_bind",
        observe,
        lambda state: _matches(state, code, kind, identifier) and state["drag_object"] is None,
        drag,
        ("hotkey_bind_not_confirmed", "普通拖动后未在客户端键位表确认目标绑定。"),
    )


def _bind(backend: Backend, kind: BindingKind, identifier: int, key: str) -> JsonObject:
    snapshot = read_hotkeys(backend)
    target = _quickslot(snapshot, key)
    code = target["key_code"]
    result: JsonObject = {
        "kind": kind,
        "id": identifier,
        "key": target["key"],
        "key_code": code,
        "bound": True,
        "changed": False,
    }
    if _matches(snapshot, code, kind, identifier):
        return result

    def before_input() -> None:
        window_ui.check_dialog(ui.read_ui(backend))
        _ready(read_hotkeys(backend))

    _ready(snapshot)
    flow = Workflow(result, before_input)
    source = (_item_source if kind == "item" else _skill_source)(flow, backend, identifier)
    details: JsonObject = {"kind": kind, "id": identifier, "key": target["key"]}
    binding = _drag_binding(backend, target, kind, identifier, source, details)
    previous = _binding(snapshot, code)
    try:
        # 原版切页后的首次拖放有时没有生效。只在键位仍为原值、鼠标已释放时重试。
        outcome = flow.ensure(
            binding,
            wait=1.4,
            attempts=2,
            retry_if=lambda state: state["drag_object"] is None and _binding(state, code) == previous,
        )
    except ClientError as error:
        if error.code == "hotkey_bind_not_confirmed":
            error.details.update(details)
        raise
    if outcome.attempts:
        result.update(changed=True, previous_type=previous["type"], previous_id=previous["id"])
    return result
