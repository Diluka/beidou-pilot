"""开发服：独占控制期间拖放一次宠物药品，保留警报设置，回图核对两栏。"""

import os
import time
from typing import cast

from . import cashshop, hotkeys, pet, pet_offers, ui
from .backend import Backend, ClientError, JsonObject
from .catalog import Catalog
from .engines.inventory import InventorySnapshot
from .engines.ui import UIWindow


_SETTINGS = "0xb38afc"
# 与宠物穿戴相同：场景层、鼠标层、提示条和小地图不属于待接管的操作窗口。
_AMBIENT = {"0xb3f13c", "0xb37bbc", "0xb3ba80", "0xafc960", "0xb3aa74", "0xb39d28"}
_SIZES = {pet._EQUIP: (175, 304), pet._PANEL: (177, 181), pet._BAG: (175, 289), _SETTINGS: (299, 365)}
_COLUMNS = {"hp": ("24", 1812002, 62), "mp": ("25", 1812003, 128)}


def bind(
    backend: Backend, *, item_id: int, slot: int, pet_id: int, instance: int, column: str, previous: int
) -> JsonObject:
    attempted = False
    try:
        if os.environ.get("BEIDOU_WORKBENCH_ENV") != "dev":
            raise ClientError("unsupported_capability", "宠物药品配置仅适用于开发服。")
        if (
            column not in _COLUMNS
            or not 1 <= slot <= 24
            or item_id // 10000 not in (200, 201, 202)
            or previous < 0
            or previous == item_id
            or pet_id // 10000 != 500
            or instance <= 0
        ):
            raise ClientError("invalid_target", "需要原出战宠物、有效药栏及普通消费背包前 24 格中的新药品。")
        pendant_slot, pendant, offset = _COLUMNS[column]
        spec = Catalog(backend.root).item(item_id).get("spec")
        if not isinstance(spec, dict) or not any(
            type(spec.get(k)) is int and spec[k] > 0 for k in (column, column + "R")
        ):
            raise ClientError("wrong_recovery", "药品没有对应栏的恢复属性。")
        # 复用商城浏览的角色租约、输入空闲检查与暂态快照等待；动作本身不重试。
        browser = pet_offers._Browser(backend)
        start, cid = browser.source, browser.cid
        scene = start["scene_generation"]

        def check() -> None:
            state = browser.check(field=True, returned=scene != start["scene_generation"])
            if state["scene_generation"] != scene:
                raise ClientError("scene_changed", "未确认原地图及当前场景。")

        def verify(data: JsonObject) -> None:
            client = data.get("client")
            if (
                not isinstance(client, dict)
                or client.get("run_id") != start["run_id"]
                or data.get("instance_id") != start["instance_id"]
                or data.get("scene_generation") != scene
                or data.get("unavailable") != []
            ):
                raise ClientError("observation_changed", "药品配置读数不可用或不属于当前场景。")

        def observe() -> tuple[int, int, dict[int, int], dict[str, int]]:
            check()
            bag = backend.read("inventory", "--type", "2", "--type", "5")
            character = backend.read("character")
            verify(bag)
            verify(character)
            care = character.get("pet_care")
            if (
                bag.get("native_values_valid") is not True
                or character.get("character_id") != cid
                or not isinstance(care, dict)
                or care.get("character_id") != cid
                or care.get("inventory_complete") is not True
                or type(care.get("generation")) is not int
                or care.get("active_count") != 1
                or not isinstance(care.get("pets"), list)
                or not isinstance(care.get("login_equipment"), dict)
                or care["login_equipment"].get(pendant_slot) != pendant
            ):
                raise ClientError("pet_unavailable", "未确认完整宠物、背包和对应自动用药挂件。")
            pets = care["pets"]
            if any(not isinstance(p, dict) or type(p.get("active")) is not bool for p in pets):
                raise ClientError("pet_unknown", "宠物出战状态未知。")
            active = [p for p in pets if p["active"]]
            if (
                len(active) != 1
                or active[0].get("instance") != str(instance)
                or active[0].get("item_id") != pet_id
                or sum(p.get("instance") == str(instance) for p in pets) != 1
            ):
                raise ClientError("pet_changed", "未确认原实例是唯一出战宠物。")
            pet_slot = active[0].get("slot")
            items = cast(InventorySnapshot, bag)["items"]
            if (
                type(pet_slot) is not int
                or pet_slot <= 0
                or [i["item_id"] for i in items if i["inventory_type"] == 5 and i["slot"] == pet_slot] != [pet_id]
            ):
                raise ClientError("cash_slot_changed", "现金栏原宠物已变化。")
            stacks = {}
            for entry in items:
                if entry["inventory_type"] != 2 or entry["item_id"] != item_id:
                    continue
                n, count = entry["slot"], entry["quantity"]
                if n <= 0 or n in stacks or count is None or count <= 0:
                    raise ClientError("quantity_unknown", "背包药品槽位或数量不明确。")
                stacks[n] = count
            columns = {key: care.get(f"login_{key}_item") for key in _COLUMNS}
            if slot not in stacks or any(type(v) is not int or v < 0 for v in columns.values()):
                raise ClientError("potion_unknown", "未确认原槽药品和登录时的两栏配置。")
            return care["generation"], pet_slot, stacks, columns

        def keys():
            state = hotkeys.read_hotkeys(backend)
            verify(cast(JsonObject, state))
            if state["character_id"] != cid or state["drag_object"] is not None:
                raise ClientError("drag_busy", "快捷键身份已变或鼠标仍持有对象。")
            return state["bindings"]

        owned: dict[str, str] = {}

        def screen(*opening: str, focus: str | None = None) -> dict[str, UIWindow]:
            state = ui.read_ui(backend)
            verify(cast(JsonObject, state))
            current = {}
            for win in state["windows"]:
                marker = win["vtables"][0]
                if marker in _AMBIENT:
                    continue
                if (
                    marker in current
                    or (marker not in owned and marker not in opening)
                    or not win.get("instance_ref")
                    or (win["width"], win["height"]) != _SIZES[marker]
                    or not win["root_rect"]
                ):
                    raise ClientError("window_blocked", "存在外部窗口或窗口布局不可用。")
                current[marker] = win
            if any(marker not in current or current[marker]["instance_ref"] != ref for marker, ref in owned.items()):
                raise ClientError("window_changed", "本次打开的窗口已关闭或替换。")
            if focus:
                target, focused = current.get(focus), state["dialog"]["focused_window"]
                if (
                    not target
                    or not focused
                    or any(focused[k] != target[k] for k in ("address", "vtables", "root_rect"))
                    or state["windows"][-1] != target
                ):
                    raise ClientError("focus_changed", "待操作窗口不在前台。")
                if focus == pet._BAG:
                    # 拖动起点位于最上层背包。终点在子窗，逐一排除它上方遮住药栏的窗口。
                    panel = current[pet._PANEL]
                    x, y = panel["root_rect"]["left"] + offset, panel["root_rect"]["top"] + 27
                    for above in state["windows"][state["windows"].index(panel) + 1 :]:
                        if above["vtables"][0] in ("0xb3f13c", "0xb37bbc", "0xb3ba80", "0xafc960"):
                            continue
                        rect = above["root_rect"]
                        if not rect or (rect["left"] <= x < rect["right"] and rect["top"] <= y < rect["bottom"]):
                            raise ClientError("panel_blocked", "宠物药栏存在遮挡。")
            return current

        def toggle(key: str) -> None:
            check()
            screen()
            if [(b["type"], b["id"]) for b in keys() if b["key"] == key] != [(4, 1 if key == "i" else 0)]:
                raise ClientError("key_changed", "原版装备或背包键位已改变。")
            ui.focus_game(backend)
            screen()
            check()
            backend.desktop([{"action": "hold", "keys": [key], "seconds": 0.08}, {"action": "wait", "seconds": 0.25}])

        generation, pet_slot, stacks, columns = observe()
        if columns[column] != previous:
            raise ClientError("previous_changed", "原药栏与请求不一致。")
        toggle("e")
        try:
            windows = screen(pet._EQUIP, pet._PANEL)
            equip = windows.get(pet._EQUIP)
            if not equip:
                raise ClientError("equip_missing", "未打开角色装备窗口。")
            owned[pet._EQUIP] = equip["instance_ref"]
            if pet._PANEL not in windows:
                if not any(b["control_id"] == 3002 and b.get("enabled") is True for b in equip["buttons"]):
                    raise ClientError("panel_missing", "未确认宠物装备按钮。")
                check()
                ui.click_control(backend, equip, 3002)
                time.sleep(0.25)
                windows = screen(pet._PANEL)
            panel = windows.get(pet._PANEL)
            if not panel or {b["control_id"] for b in panel["buttons"]} != {2000, 2001, 2002, 2003}:
                raise ClientError("panel_missing", "未确认宠物装备窗口。")
            owned[pet._PANEL] = panel["instance_ref"]
            toggle("i")
            bag = screen(pet._BAG).get(pet._BAG)
            if not bag:
                raise ClientError("inventory_missing", "未打开普通背包。")
            owned[pet._BAG] = bag["instance_ref"]
            bag = ui.open_window(backend, "inventory")
            if bag.get("instance_ref") != owned[pet._BAG]:
                raise ClientError("inventory_changed", "激活后背包已变化。")
            check()
            ui.click_window(backend, bag, 54, 34)
            if observe() != (generation, pet_slot, stacks, columns):
                raise ClientError("target_changed", "原宠物、药品或药栏已变化。")
            keys()
            check()
            windows = screen(focus=pet._BAG)
            parent, panel, bag = windows[pet._EQUIP]["root_rect"], windows[pet._PANEL]["root_rect"], windows[pet._BAG]
            rect, view = bag["root_rect"], bag["inventory"]
            if (
                not parent
                or not panel
                or not rect
                or not view
                or view["expanded"] is not False
                or view["selected_type"] != 2
                or not 1 <= view["first_slot"] <= slot
            ):
                raise ClientError("layout_changed", "药品原槽不可见。")
            left, top = parent["right"] - 3, parent["bottom"] - 181
            x, y = left + offset, top + 27
            if panel != {"left": left, "top": top, "right": left + 177, "bottom": top + 181}:
                raise ClientError("panel_blocked", "宠物窗口未完成展开。")
            index = slot - view["first_slot"]
            attempted = True
            backend.desktop(
                [
                    {
                        "action": "drag",
                        "from_x": rect["left"] + 24 + index % 4 * 36,
                        "from_y": rect["top"] + 66 + index // 4 * 34,
                        "to_x": x,
                        "to_y": y,
                    },
                    {"action": "wait", "seconds": 0.2},
                ]
            )
            # 只取消这次拖放新增的系统设置，不确认或改动 HP/MP 警报滑块。
            deadline = time.monotonic() + 2
            while not (opened_settings := screen(_SETTINGS).get(_SETTINGS)):
                if time.monotonic() >= deadline:
                    raise ClientError("settings_missing", "未确认本次新增的系统设置。")
                time.sleep(0.1)
            keys()
            check()
            settings = screen(_SETTINGS, focus=_SETTINGS)[_SETTINGS]
            buttons = [
                (b["control_id"], b["layout_x"], b["layout_y"], b["width"], b["height"], b.get("enabled"))
                for b in settings["buttons"]
            ]
            if (
                settings["vtables"] != [_SETTINGS, "0xb38ab0", "0xb38aac"]
                or settings != opened_settings
                or settings["instance_ref"] in owned.values()
                or buttons != [(1, 194, 342, 47, 19, True), (2, 244, 342, 47, 19, True)]
            ):
                raise ClientError("settings_changed", "系统设置按钮布局不符，未点击。")
            ui.click_control(backend, settings, 2)
            time.sleep(0.25)
        finally:
            if pet._BAG in owned:
                toggle("i")
                del owned[pet._BAG]
            if pet._EQUIP in owned:
                toggle("e")
                owned.clear()
                screen()

        check()
        opened = cashshop.open_shop(backend)
        if opened.get("opened") is not True or opened.get("already_open") is not False:
            raise ClientError("shop_changed", "未确认本次进入商城。")
        shop_scene = browser.check()["scene_generation"]

        def before_exit(page: JsonObject) -> None:
            client = page.get("client")
            if (
                browser.check(page=page)["scene_generation"] != shop_scene
                or page.get("scene_generation") != shop_scene
                or page.get("instance_id") != start["instance_id"]
                or not isinstance(client, dict)
                or client.get("run_id") != start["run_id"]
            ):
                raise ClientError("shop_changed", "商城场景已变化。")

        closed = cashshop.close_shop(backend, before_exit=before_exit)
        if closed.get("closed") is not True or closed.get("already_closed") is not False:
            raise ClientError("shop_changed", "未确认本次退出商城。")
        scene = browser.check(field=True, returned=True)["scene_generation"]
        epoch, current_slot, after, refreshed = observe()
        check()
        if (
            epoch <= generation
            or current_slot != pet_slot
            or after != stacks
            or refreshed != {**columns, column: item_id}
        ):
            raise ClientError("potion_changed", "未确认原宠物只更新指定药栏且药品数量不变。")
        return {
            "status": "bound",
            "character_id": cid,
            "item_id": item_id,
            "pet_id": pet_id,
            "instance": instance,
            "column": column,
            "previous": previous,
            "slot": slot,
        }
    except ClientError as error:
        if attempted:
            raise ClientError(
                "pet_potion_unconfirmed", "宠物药品配置未确认，不得重放。", {"cause": error.code}
            ) from error
        raise ClientError("pet_potion_rejected", error.message, {"cause": error.code}) from error
