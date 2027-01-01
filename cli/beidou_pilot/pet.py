"""单宠登录核对。召唤是开关操作，只有识别到收起状态才可双击。"""

from dataclasses import dataclass
import hashlib
import os
import subprocess
import sys
import time

from . import dialogs, ui, window_ui
from .backend import Backend, ClientError, JsonObject
from .bridge import BridgeClient, require_input_idle
from .control_lease import TOKEN_ENV, require_maintenance, require_workflow_character
from .engines.dialog import DialogRect
from .engines.ui import UIWindow
from .inventory_ui import InventoryWindow, double_click_slot, open_inventory
from .items import read_inventory
from .ui_workflow import Operation, Outcome, Workflow


_EQUIP, _PANEL, _BAG = "0xb389e8", "0xb38a70", "0xb39108"
# V17 宠物装备窗右下三个空装饰格，出战、收起各实测一次。保持空格原样才能认出；
# 装饰已穿戴、窗口遮挡或渲染不同均返回未知，不把未命中当作收起。
_STATES = {
    "d935b7674da5b48e227df69304fdd9b615c4e5b78ef5470731f36ccd747491b0": True,
    "98d5b63ccaab5f7a6af60d3da4a79414e4ce3ece3a8f7916e600c1dc24f78e9f": False,
}


@dataclass(frozen=True)
class _CashView:
    window: UIWindow
    rect: DialogRect
    first: int
    tab: int
    focused: bool


def _indicator(panel: UIWindow) -> bool | None:
    rect = panel["root_rect"]
    if not rect or rect["left"] < 0 or rect["top"] < 0:
        return None
    geometry = f"65x65+{rect['left'] + 79}+{rect['top'] + 77}"
    try:
        image = subprocess.run(
            ["import", "-silent", "-window", "root", "-crop", geometry, "-depth", "8", "rgb:-"],
            env=dict(os.environ, DISPLAY=":97"),
            capture_output=True,
            check=True,
            timeout=2,
        ).stdout
    except (OSError, subprocess.SubprocessError) as error:
        raise ClientError("pet_indicator_unavailable", "宠物装备栏画面不可读。") from error
    if len(image) != 65 * 65 * 3:
        return None
    right = b"".join(image[(i * 65 + 33) * 3 : (i + 1) * 65 * 3] for i in range(32))
    return _STATES.get(hashlib.sha256(right + image[33 * 65 * 3 :]).hexdigest())


def _window(backend: Backend, marker: str) -> UIWindow | None:
    windows = [w for w in ui.read_ui(backend)["windows"] if w["vtables"][0] == marker]
    if not windows:
        return None
    window = windows[0]
    size = {_EQUIP: (175, 304), _PANEL: (177, 181), _BAG: (175, 289)}
    if len(windows) != 1 or not window.get("instance_ref") or (window["width"], window["height"]) != size[marker]:
        raise ClientError("pet_window_changed", "无法确认唯一的原版宠物操作窗口。")
    return window


def check_login_guide(backend: Backend) -> None:
    require_maintenance()
    if not os.environ.get(TOKEN_ENV):
        raise ClientError("pet_window_blocked", "登录核验仅由主控交接。")
    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    source = bridge.snapshot()
    actor = source["character"]
    if not actor or not source["ready"]:
        raise ClientError("pet_preflight_failed", "提示页尚未绑定角色。")
    require_workflow_character(actor["id"])

    def check() -> None:
        require_input_idle(bridge, source["instance_id"], source["run_id"])
        state = bridge.snapshot()
        if (
            not state["ready"]
            or not state["character"]
            or state["character"]["id"] != actor["id"]
            or any(state[k] != source[k] for k in ("pid", "instance_id", "run_id", "map_id", "scene_generation"))
        ):
            raise ClientError("pet_scene_changed", "登录核对期间场景已变化。")

    flow = Workflow({}, check)
    check()
    # 1 级角色每次登录都可能停在同一张基础操作提示页，不能把它当作普通弹窗一律确认。
    # 开始自动交接时原生可能刚入图，提示页和按钮稍后才登记。等待稳定页面，不重放关闭。
    until = time.monotonic() + 2
    guide = backend.read("dialog")
    while time.monotonic() < until:
        if guide.get("dialog_open") is True:
            if guide.get("npc_id") != 9010000:
                raise ClientError("pet_window_blocked", "登录时存在其他对话，未操作。")
            buttons = guide.get("buttons")
            if (
                guide.get("focused_talk_dialog_open")
                and guide.get("registered_talk_count") == 1
                and isinstance(buttons, list)
                and any(b.get("control_id") == 2 and b.get("layout_y") for b in buttons)
            ):
                break
        time.sleep(0.1)
        check()
        guide = backend.read("dialog")

    # 首次读到提示时窗口还可能在滑动；初读只绑定页面，不锁住移动中的按钮坐标。
    # act 在选中按钮和真正点击前分别调用校验。两次实际命中矩形须一致。
    button_rect = None

    def verify_guide(page: JsonObject) -> None:
        nonlocal button_rect
        check()
        if (
            page.get("npc_id") != 9010000
            or page.get("dialog_type") != 0
            or page.get("lines") != [" 冒险岛ONLINE 基本操作法"]
            or page.get("choices") != []
            or page.get("focused_talk_dialog_open") is not True
            or page.get("registered_talk_count") != 1
            or not page.get("dialog_address")
            or page.get("dialog_address") != guide.get("dialog_address")
        ):
            raise ClientError("pet_window_blocked", "当前不是已核实的登录操作提示页，未关闭。")

        # 大图入场镜头仍在平移，uncalibrated_vector_x/y 会跟着变化。只认实际命中的结束按钮矩形。
        buttons = [b.get("root_rect") for b in page["buttons"] if b["control_id"] == 2]
        if len(buttons) != 1 or not buttons[0] or (button_rect is not None and button_rect != buttons[0]):
            raise ClientError("pet_window_blocked", "登录提示的结束按钮已变化，未点击。")
        button_rect = buttons[0]

    if guide.get("dialog_open") is True:
        # 已能读到按钮不表示登录过渡已经放开输入。与脚本中心同样先等过 NPC 冷却，
        # 再由 act 两次核对同一张页面和已定位的结束按钮，绝不重复点击。
        time.sleep(0.6)
        flow.ensure(
            Operation(
                "pet_login_guide_close",
                lambda: backend.read("dialog"),
                lambda page: page.get("registered_talk_count") == 0,
                lambda _: dialogs.act(backend, "end", before_dispatch=verify_guide),
                ("pet_guide_not_closed", "未确认登录提示已关闭，不继续召唤。"),
            ),
            wait=1.5,
        )


def inspect_pet(
    backend: Backend, item_id: int, slot: int, *, summon: bool, login: bool = False, instance: int | None = None
) -> JsonObject:
    require_maintenance()
    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    source = bridge.snapshot()
    actor = source["character"]
    if not actor or not source["ready"] or item_id // 10000 != 500 or item_id in (5000028, 5000047) or slot < 1:
        raise ClientError("pet_target_invalid", "未确认角色或可直接出战的宠物。")
    require_workflow_character(actor["id"])

    def check() -> None:
        require_input_idle(bridge, source["instance_id"], source["run_id"])
        current = bridge.snapshot()
        character = current["character"]
        if (
            not current["ready"]
            or not character
            or character["id"] != actor["id"]
            or any(current[k] != source[k] for k in ("pid", "instance_id", "run_id", "map_id", "scene_generation"))
        ):
            raise ClientError("pet_scene_changed", "宠物操作期间角色或场景已变化。")

    def verify_slot() -> None:
        check()
        inventory = read_inventory(backend, 5)
        pets = [
            (i["item_id"], i["slot"])
            for i in inventory["items"]
            if i["inventory_type"] == 5 and i["item_id"] // 10000 == 500
        ]
        if (
            inventory.get("checksums_valid") is not True
            or inventory.get("scene_generation") != source["scene_generation"]
            or inventory.get("instance_id") != source["instance_id"]
            or pets != [(item_id, slot)]
        ):
            raise ClientError("pet_target_changed", "无法确认现金栏中的唯一原宠物。")

    def equip_key(current: UIWindow | None) -> None:
        if current and current.get("instance_ref") != equip["instance_ref"]:
            raise ClientError("pet_window_changed", "装备窗已被替换，不关闭。")
        bindings = backend.read("hotkeys")["bindings"]
        if [(b["type"], b["id"]) for b in bindings if b["key"] == "e"] != [(4, 0)]:
            raise ClientError("pet_key_changed", "原版装备或背包键位已改变，未按键。")
        backend.desktop([{"action": "hold", "keys": ["e"], "seconds": 0.08}])

    original_instance = str(instance) if instance is not None else None

    def read_active(report: JsonObject | None = None) -> bool | None:
        nonlocal original_instance
        # 先用本次完整登录和后续出战快照。旧版桥没有该字段时才使用已校准的空装饰格。
        if report is None:
            report = backend.read("character")
        if "pet_care" in report:
            facts = report["pet_care"]
            if (
                not isinstance(facts, dict)
                or facts.get("character_id") != actor["id"]
                or report.get("instance_id") != source["instance_id"]
                or report.get("scene_generation") != source["scene_generation"]
                or facts.get("inventory_complete") is not True
                or not isinstance(facts.get("pets"), list)
                or len(facts["pets"]) != 1
            ):
                return None
            row = facts["pets"][0]
            if (
                not isinstance(row, dict)
                or row.get("item_id") != item_id
                or row.get("slot") != slot
                or not row.get("instance")
                or type(row.get("active")) is not bool
                or facts.get("active_count") != int(row["active"])
                or (original_instance and row["instance"] != original_instance)
            ):
                return None
            original_instance = row["instance"]
            return row["active"]
        if original_instance is not None:
            return None  # 旧桥的装饰格不能证明是交接指定的实例。
        panel = _window(backend, _PANEL)
        if not panel or {b["control_id"] for b in panel["buttons"]} != {2000, 2001, 2002, 2003}:
            return None
        # 首次展开时，原生可能仍报告滑出动画途中的子窗横坐标，即使画面已不再移动。
        # V17 实测装备窗与宠物窗底部对齐、边框重叠 3 像素。只从父窗定位只读采样，不据此点击。
        parent = _window(backend, _EQUIP)
        if not parent or not equip or parent.get("instance_ref") != equip.get("instance_ref"):
            return None
        anchor = parent["root_rect"]
        if not anchor or not panel["root_rect"] or anchor["bottom"] != panel["root_rect"]["bottom"]:
            return None
        sample = {**panel, "root_rect": {**panel["root_rect"], "left": anchor["right"] - 3}}
        value = _indicator(sample)
        if (
            value is None
            or parent != _window(backend, _EQUIP)
            or panel != _window(backend, _PANEL)
            or _indicator(sample) != value
        ):
            return None
        return value

    flow = Workflow({}, check)

    def focus_game() -> None:
        try:
            flow.ensure(window_ui.focus_game(backend))
        except ClientError as error:
            if error.code not in ("dialog_open", "shop_open", "scene_unavailable", "ui_blocked", "ui_unavailable"):
                raise
            raise ClientError(
                "pet_focus_blocked", "无法安全操作宠物窗口，未尝试召唤。", {**error.details, "reason": error.code}
            ) from error

    def cash_view() -> _CashView:
        check()
        screen = ui.read_ui(backend)
        win = screen["windows"][-1] if screen["windows"] else None
        if not win or win.get("instance_ref") != bag.ref or win["address"] != opened["address"]:
            raise ClientError("pet_slot_unavailable", "原背包不在最前，未双击。", {"cause": "bag_obscured"})
        view, rect, focus = win["inventory"], win["root_rect"], screen["dialog"]["focused_window"]
        if not rect or not view or view["expanded"] or not 1 <= view["first_slot"] <= 96:
            raise ClientError("pet_slot_unavailable", "无法确认普通背包布局，未双击。", {"cause": "bag_layout"})
        focused = bool(focus and focus["address"] == win["address"])
        handler = screen["dialog"].get("keyboard_handler")
        if not focused and not (
            focus and focus["vtables"][0] == "0xb3f13c" and handler and handler["type_name"] == "CWndMan::IUIMsgHandler"
        ):
            raise ClientError("pet_slot_unavailable", "原背包失去焦点，未双击。", {"cause": "focus_changed"})
        return _CashView(win, rect.copy(), view["first_slot"], view["selected_type"], focused)

    def select_cash(view: _CashView) -> None:
        if not view.focused:
            raise ClientError("pet_slot_unavailable", "原背包失去焦点，未切页。", {"cause": "focus_changed"})
        ui.click_window(backend, view.window, 155, 34)

    def scroll(view: _CashView) -> None:
        if not view.focused or view.tab != 5:
            raise ClientError("pet_slot_unavailable", "现金页失去焦点，未滚动。", {"cause": "cash_tab"})
        backend.read("desktop", "scroll", "up" if slot < view.first else "down", "--ticks", "1")

    def visible(view: _CashView) -> bool:
        return 0 <= slot - view.first < 24

    def activate_bag() -> None:
        try:
            flow.ensure(bag.activate(), wait=0.2)
        except ClientError as error:
            if error.code != "inventory_focus_changed":
                raise
            raise ClientError(
                "pet_slot_unavailable", "原背包失去焦点，未双击。", {**error.details, "cause": "focus_changed"}
            ) from error

    def cash_slot() -> tuple[_CashView, bool | None]:
        # 切页、滚动都可能把焦点交回场景。整次定位只允许额外激活一次，不重开背包。
        activate_bag()
        tab = Operation(
            "pet_cash_tab",
            cash_view,
            lambda view: view.tab == 5,
            select_cash,
            ("pet_slot_unavailable", "未确认切到现金页，未双击。"),
        )
        try:
            current = flow.ensure(tab, wait=0.1).state
        except ClientError as error:
            if error.code == "pet_slot_unavailable":
                error.details.setdefault("cause", "cash_tab")
            raise
        refocused = pointed = False
        while True:
            if not current.focused:
                if refocused:
                    raise ClientError("pet_slot_unavailable", "原背包失去焦点，未双击。", {"cause": "focus_changed"})
                activate_bag()
                refocused = True
                current = cash_view()
                continue
            if current.tab != 5:
                raise ClientError("pet_slot_unavailable", "现金页已变化，未双击。", {"cause": "cash_tab"})
            if visible(current):
                verify_slot()
                active = read_active()
                confirmed = cash_view()
                if not confirmed.focused:
                    current = confirmed
                    continue
                if confirmed.tab != 5 or (confirmed.rect, confirmed.first) != (current.rect, current.first):
                    raise ClientError(
                        "pet_slot_unavailable", "双击前现金页或位置已变化，未双击。", {"cause": "slot_changed"}
                    )
                return confirmed, active
            if not pointed:
                check()
                bag.point_to_grid()
                pointed = True
            # 现金页会记住滚动位置。每次只滚一行，确认接近目标后才决定是否继续。
            first = current.first
            step = Operation(
                "pet_cash_scroll",
                cash_view,
                lambda v: visible(v) or slot < v.first < first or first < v.first < slot,
                scroll,
                ("pet_slot_unavailable", "未确认现金页滚向原槽，未双击。"),
            )
            try:
                current = flow.ensure(step, wait=0.2).state
            except ClientError as error:
                if error.code == "pet_slot_unavailable":
                    error.details.setdefault("cause", "scroll_unconfirmed")
                raise

    def summon_once(active: bool | None) -> None:
        if active is not False:
            raise ClientError("pet_state_changed", "无法再次确认收起状态，不切换出战。")
        double_click_slot(backend, target.rect, slot - target.first)

    def expand_panel(_: UIWindow | None) -> None:
        parent = _window(backend, _EQUIP)
        if not parent or parent.get("instance_ref") != equip["instance_ref"]:
            raise ClientError("pet_window_changed", "宠物装备窗已变化。")
        if not any(b["enabled"] and b["control_id"] == 3002 for b in parent["buttons"]):
            raise ClientError("pet_window_missing", "未识别宠物装备按钮。")
        ui.click_control(backend, parent, 3002)

    # 只读预检尚未提交任何动作。已有装备窗或背包（包括展开布局）一律不接管。
    try:
        verify_slot()
        windows = ui.read_ui(backend)["windows"]
    except ClientError as error:
        raise ClientError(
            "pet_preflight_failed", "出战前无法核实原宠物或窗口，未操作。", {"reason": error.code}
        ) from error
    if any(w["vtables"][0] in (_EQUIP, _PANEL, _BAG) for w in windows):
        raise ClientError("pet_window_blocked", "已有装备窗或背包，未接管外部窗口。")
    if login:
        if summon:
            raise ClientError("pet_window_blocked", "登录核验不能同时召唤。")
        check_login_guide(backend)
    equip = None
    bag: InventoryWindow | None = None
    changed = False
    try:
        # 原生快照可核验时无需开装备窗。只有旧桥缺字段且未绑定实例才需要读空装饰格。
        report = backend.read("character")
        active = read_active(report) if "pet_care" in report else None
        if original_instance is None and "pet_care" not in report:
            focus_game()
            opening = flow.ensure(
                Operation(
                    "pet_equipment_open",
                    lambda: _window(backend, _EQUIP),
                    bool,
                    equip_key,
                    ("pet_window_missing", "未能打开角色装备窗。"),
                ),
                wait=0.25,
            )
            if not opening.attempts:
                raise ClientError("pet_window_blocked", "已有装备窗，未接管外部窗口。")
            equip = opening.state
            assert equip is not None
            flow.ensure(
                Operation(
                    "pet_panel_open",
                    lambda: _window(backend, _PANEL),
                    bool,
                    expand_panel,
                    ("pet_window_missing", "未能打开宠物装备窗。"),
                ),
                wait=0.25,
            )
        # 原生窗口登记后布局仍可能移动，状态不明只重读，不再点击展开按钮。
        if active is None:
            try:
                active = flow.wait_for(
                    "pet_state",
                    read_active,
                    lambda value: value is not None,
                    wait=1.5,
                    interval=0.1,
                    failure=("pet_state_unknown", "未能核实宠物出战状态。"),
                )
            except ClientError as error:
                if error.code != "pet_state_unknown":
                    raise
        if active is False and summon:
            focus_game()
            try:
                inventory = flow.ensure(open_inventory(backend), wait=0.25)
            except ClientError as error:
                if error.code == "inventory_key_changed":
                    raise ClientError("pet_key_changed", error.message, error.details) from error
                if error.code == "inventory_toggle_unconfirmed":
                    raise ClientError("pet_window_missing", "未能打开背包。", error.details) from error
                raise
            if not inventory.attempts:
                raise ClientError("pet_window_blocked", "已有背包，未接管外部窗口。")
            opened = _window(backend, _BAG)
            if not opened or not inventory.state or opened["instance_ref"] != inventory.state.ref:
                raise ClientError("pet_window_changed", "背包窗口已变化。")
            bag = inventory.state
            target, active = cash_slot()
            try:
                outcome = flow.ensure(
                    Operation(
                        "pet_summon",
                        read_active,
                        lambda value: value is True,
                        summon_once,
                        ("pet_summon_unconfirmed", "未确认原宠物出战，不重放。"),
                    ),
                    initial=Outcome(active, 0),
                    wait=3,
                )
                active, changed = outcome.state, bool(outcome.attempts)
            except ClientError as error:
                if error.code != "pet_summon_unconfirmed":
                    raise
                active, changed = None, True
        verify_slot()
    finally:
        primary = sys.exception()
        try:
            for original, marker in ((bag.ref if bag else None, _BAG), (equip and equip["instance_ref"], _EQUIP)):
                if not original:
                    continue
                current = _window(backend, marker)
                if not current or current.get("instance_ref") != original:
                    raise ClientError("pet_window_changed", "宠物操作窗口已被替换，不继续操作。")
                flow.ensure(window_ui.focus_game(backend))
                if marker == _BAG:
                    flow.ensure(bag.close(), wait=0.25)
                else:
                    flow.ensure(
                        Operation(
                            "pet_equipment_close",
                            lambda: _window(backend, _EQUIP),
                            lambda win: not win,
                            equip_key,
                            ("pet_close_unconfirmed", "未确认原窗口关闭，不重新操作。"),
                        ),
                        wait=0.25,
                    )
        except ClientError as error:
            if not isinstance(primary, ClientError):
                raise
            primary.details["cleanup_error"] = error.code
    check()
    return {
        "status": "active" if active else "stored" if active is False else "unconfirmed",
        "item_id": item_id,
        "slot": slot,
        "character_id": actor["id"],
        "changed": changed,
        **flow.result,
    }
