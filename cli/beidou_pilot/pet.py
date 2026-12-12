"""开发服单宠登录核对。召唤是开关操作，只有识别到收起状态才可双击。"""

import hashlib
import os
import subprocess
import time

from . import dialogs, ui
from .backend import Backend, ClientError, JsonObject
from .bridge import BridgeClient, require_input_idle
from .control_lease import TOKEN_ENV, require_workflow_character
from .engines.ui import UIWindow
from .items import read_inventory


_EQUIP, _PANEL, _BAG = "0xb389e8", "0xb38a70", "0xb39108"
# V17 宠物装备窗右下三个空装饰格，出战、收起各实测一次。保持空格原样才能认出；
# 装饰已穿戴、窗口遮挡或渲染不同均返回未知，不把未命中当作收起。
_STATES = {
    "d935b7674da5b48e227df69304fdd9b615c4e5b78ef5470731f36ccd747491b0": True,
    "98d5b63ccaab5f7a6af60d3da4a79414e4ce3ece3a8f7916e600c1dc24f78e9f": False,
}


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
    if os.environ.get("BEIDOU_WORKBENCH_ENV") != "dev" or not os.environ.get(TOKEN_ENV):
        raise ClientError("pet_window_blocked", "登录核验仅由开发服主控交接。")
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
        dialogs.act(backend, "end", before_dispatch=verify_guide)
        until = time.monotonic() + 1.5
        while backend.read("dialog").get("registered_talk_count") != 0:
            if time.monotonic() >= until:
                raise ClientError("pet_guide_not_closed", "未确认登录提示已关闭，不继续召唤。")
            time.sleep(0.1)


def inspect_pet(backend: Backend, item_id: int, slot: int, *, summon: bool, login: bool = False) -> JsonObject:
    if os.environ.get("BEIDOU_WORKBENCH_ENV") != "dev":
        raise ClientError("unsupported_capability", "单宠出战核验只适用于开发服。")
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

    def toggle(key: str, expected: int) -> None:
        check()
        bindings = backend.read("hotkeys")["bindings"]
        if [(b["type"], b["id"]) for b in bindings if b["key"] == key] != [(4, expected)]:
            raise ClientError("pet_key_changed", "原版装备或背包键位已改变，未按键。")
        ui.focus_game(backend)
        backend.desktop([{"action": "hold", "keys": [key], "seconds": 0.08}, {"action": "wait", "seconds": 0.25}])

    original_instance = None

    def read_active() -> bool | None:
        nonlocal original_instance
        # 先用本次完整登录和后续出战快照。旧版桥没有该字段时才使用已校准的空装饰格。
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
    equip = bag = None
    changed = False
    try:
        try:
            toggle("e", 0)
        except ClientError as error:
            if error.code not in ("dialog_open", "shop_open", "scene_unavailable", "ui_blocked", "ui_unavailable"):
                raise
            raise ClientError(
                "pet_focus_blocked", "无法安全打开宠物装备窗，未尝试召唤。", {"reason": error.code}
            ) from error
        equip = _window(backend, _EQUIP)
        if not equip:
            raise ClientError("pet_window_missing", "未能打开角色装备窗。")
        if not _window(backend, _PANEL):
            if not any(b["enabled"] and b["control_id"] == 3002 for b in equip["buttons"]):
                raise ClientError("pet_window_missing", "未识别宠物装备按钮。")
            check()
            ui.click_control(backend, equip, 3002)
            time.sleep(0.25)
        # 首次展开时原生窗口已登记，布局仍可能移动；只重读，不再点展开按钮。
        until = time.monotonic() + 1.5
        active = read_active()
        while active is None and time.monotonic() < until:
            time.sleep(0.1)
            active = read_active()
        if active is False and summon:
            toggle("i", 1)
            bag = _window(backend, _BAG)
            if not bag:
                raise ClientError("pet_window_missing", "未能打开背包。")
            focused = ui.open_window(backend, "inventory")
            if focused.get("instance_ref") != bag["instance_ref"]:
                raise ClientError("pet_window_changed", "背包窗口已变化。")
            if not focused["inventory"] or focused["inventory"]["selected_type"] != 5:
                ui.click_window(backend, focused, 155, 34)
            verify_slot()
            if read_active() is not False:
                raise ClientError("pet_state_changed", "无法再次确认收起状态，不切换出战。")
            screen = ui.read_ui(backend)
            win = screen["windows"][-1]
            view, rect, focus = win["inventory"], win["root_rect"], screen["dialog"]["focused_window"]
            if (
                not focus
                or focus["address"] != win["address"]
                or win.get("instance_ref") != bag["instance_ref"]
                or not rect
                or not view
                or view["expanded"]
                or view["selected_type"] != 5
                or not 0 <= slot - view["first_slot"] < 24
            ):
                raise ClientError("pet_slot_unavailable", "现金栏原槽不可见，未双击。")
            index = slot - view["first_slot"]
            check()
            changed = True
            backend.desktop(
                [
                    {
                        "action": "double-click",
                        "x": rect["left"] + 24 + index % 4 * 36,
                        "y": rect["top"] + 66 + index // 4 * 34,
                    }
                ]
            )
            until = time.monotonic() + 3
            while time.monotonic() < until:
                time.sleep(0.1)
                if read_active() is True:
                    active = True
                    break
            else:
                active = None
        verify_slot()
    finally:
        for original, marker, key, binding in ((bag, _BAG, "i", 1), (equip, _EQUIP, "e", 0)):
            if original:
                current = _window(backend, marker)
                if not current or current.get("instance_ref") != original["instance_ref"]:
                    raise ClientError("pet_window_changed", "宠物操作窗口已被替换，不继续操作。")
                toggle(key, binding)
                if _window(backend, marker):
                    raise ClientError("pet_close_unconfirmed", "未确认原窗口关闭，不重新操作。")
    check()
    return {
        "status": "active" if active else "stored" if active is False else "unconfirmed",
        "item_id": item_id,
        "slot": slot,
        "character_id": actor["id"],
        "changed": changed,
    }
