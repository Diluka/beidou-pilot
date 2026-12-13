"""独占背包穿一件宠物装备，在原场景核对背包和实时装备。"""

import time
from typing import cast

from . import pet, pet_offers, ui
from .backend import Backend, ClientError, JsonObject
from .control_lease import require_maintenance
from .engines.inventory import InventorySnapshot
from .engines.ui import UIWindow
from .items import BAG_EQUIP_TAB


def wear(backend: Backend, *, item_id: int, slot: int, pet_id: int, instance: int) -> JsonObject:
    attempted = False
    try:
        require_maintenance()
        if (
            not (item_id // 10000 == 180 or 1812000 <= item_id <= 1812007)
            or not 1 <= slot <= 24
            or pet_id // 10000 != 500
            or instance <= 0
        ):
            raise ClientError("invalid_target", "只接受普通背包前 24 槽中的宠物配饰或已支持的宠物装备。")
        browser = pet_offers._Browser(backend)
        start, cid = browser.source, browser.cid
        scene = start["scene_generation"]

        def check() -> None:
            browser.check(field=True)

        def verify(data: JsonObject) -> None:
            client = data.get("client")
            if (
                not isinstance(client, dict)
                or client.get("run_id") != start["run_id"]
                or data.get("instance_id") != start["instance_id"]
                or data.get("scene_generation") != scene
                or data.get("unavailable") != []
            ):
                raise ClientError("observation_changed", "穿戴观察不可用或不属于当前场景。")

        def observe() -> tuple[int, int, dict[str, int], str | None]:
            check()
            bag = backend.read("inventory", "--type", "1", "--type", "5", "--equipped")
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
                or not isinstance(care.get("equipment"), dict)
            ):
                raise ClientError("pet_unavailable", "未确认完整背包、宠物装备和唯一出战宠物。")
            worn = care["equipment"]
            if any(
                not key.isdecimal()
                or not 1 <= int(key) <= 100
                or type(code) is not int
                or code // 10000 not in (180, 181)
                for key, code in worn.items()
            ):
                raise ClientError("equipment_unknown", "实时宠物装备槽位或物品身份未知。")
            pets = care["pets"]
            if any(not isinstance(p, dict) or type(p.get("active")) is not bool for p in pets):
                raise ClientError("pet_unavailable", "宠物出战状态未知。")
            active = [p for p in pets if p["active"]]
            if (
                len(active) != 1
                or active[0].get("item_id") != pet_id
                or active[0].get("instance") != str(instance)
                or sum(p.get("instance") == str(instance) for p in pets) != 1
            ):
                raise ClientError("pet_changed", "不是原出战宠物实例。")
            pet_slot = active[0].get("slot")
            inventory = cast(InventorySnapshot, bag)
            items = inventory["items"]
            if (
                type(pet_slot) is not int
                or pet_slot <= 0
                or [i["item_id"] for i in items if i["inventory_type"] == 5 and i["slot"] == pet_slot] != [pet_id]
            ):
                raise ClientError("cash_slot_changed", "现金栏未确认原宠物。")
            if not attempted and (
                item_id in worn.values() or any(i["item_id"] == item_id for i in inventory["equipped"])
            ):
                raise ClientError("already_worn", "已有相同宠物装备，未操作。")
            # 目标消失必须同时满足原槽为空、装备栏再无该物品。换位或换装不算成功。
            matches = [i for i in items if i["inventory_type"] == 1 and (i["slot"] == slot or i["item_id"] == item_id)]
            ref = None
            if matches:
                entry = matches[0]
                equipment = entry.get("equipment")
                if (
                    len(matches) != 1
                    or (entry["slot"], entry["item_id"], entry["quantity"]) != (slot, item_id, 1)
                    or not equipment
                    or not equipment.get("object_ref")
                ):
                    raise ClientError("equipment_changed", "装备栏原槽或物品引用不唯一。")
                ref = equipment["object_ref"]
            return care["generation"], pet_slot, worn.copy(), ref

        def screen(bag_ref: str | None = None, *, focused: bool = False) -> UIWindow | None:
            state = ui.read_ui(backend)
            verify(cast(JsonObject, state))
            # 除常驻场景外，原版还有小地图、提示条和鼠标层；它们不是交互框。
            # 穿戴前必须由背包接收双击；穿戴后客户端可主动把键盘焦点交回场景。
            ambient = {"0xb3f13c", "0xb37bbc", "0xb3ba80", "0xafc960", "0xb3aa74", "0xb39d28"}
            windows = [w for w in state["windows"] if w["vtables"][0] not in ambient]
            if not windows and bag_ref is None:
                return None
            spec = ui.WINDOWS["inventory"]
            if (
                len(windows) != 1
                or windows[0]["vtables"][0] != spec.vtable
                or not bag_ref
                or windows[0].get("instance_ref") != bag_ref
                or (windows[0]["width"], windows[0]["height"]) != (spec.width, spec.height)
            ):
                raise ClientError("window_changed", "存在其他窗口或本次背包已变化。")
            win = windows[0]
            if focused:
                focus = state["dialog"]["focused_window"]
                handler = state["dialog"].get("keyboard_handler")
                if (
                    attempted
                    and focus
                    and focus["vtables"][0] == "0xb3f13c"
                    and handler
                    and handler["type_name"] == "CWndMan::IUIMsgHandler"
                    and state["windows"][-1] == win
                ):
                    return win
                if (
                    state["windows"][-1] != win
                    or not focus
                    or any(focus[k] != win[k] for k in ("address", "vtables", "root_rect"))
                ):
                    raise ClientError("inventory_focus_changed", "原背包未取得焦点。")
            return win

        def toggle(bag_ref: str | None = None) -> None:
            check()
            screen(bag_ref, focused=attempted)
            bindings = backend.read("hotkeys")["bindings"]
            if [(b["type"], b["id"]) for b in bindings if b["key"] == "i"] != [(4, 1)]:
                raise ClientError("inventory_key_changed", "背包键位已改变。")
            ui.focus_game(backend)
            screen(bag_ref, focused=attempted)
            check()
            backend.desktop([{"action": "hold", "keys": ["i"], "seconds": 0.08}, {"action": "wait", "seconds": 0.25}])

        generation, pet_slot, worn, ref = observe()
        if not ref:
            raise ClientError("equipment_missing", "装备栏没有原物品。")
        toggle()
        opened = pet._window(backend, pet._BAG)
        if not opened:
            raise ClientError("inventory_missing", "未确认本次打开的背包。")
        bag_ref = opened["instance_ref"]
        try:
            screen(bag_ref)
            win = ui.open_window(backend, "inventory")
            if win.get("instance_ref") != bag_ref:
                raise ClientError("window_changed", "激活后背包已变化。")
            check()
            ui.click_window(backend, win, *BAG_EQUIP_TAB)
            if observe() != (generation, pet_slot, worn, ref):
                raise ClientError("equipment_changed", "原装备、宠物或现金槽已变化。")
            win = screen(bag_ref, focused=True)
            assert win is not None
            view, rect = win["inventory"], win["root_rect"]
            if (
                not rect
                or not view
                or view["selected_type"] != 1
                or view["expanded"] is not False
                or not 1 <= view["first_slot"] <= slot
            ):
                raise ClientError("equipment_not_visible", "原装备槽不可见。")
            index = slot - view["first_slot"]
            check()
            attempted = True
            backend.desktop(
                [
                    {
                        "action": "double-click",
                        "x": rect["left"] + 24 + index % 4 * 36,
                        "y": rect["top"] + 66 + index // 4 * 34,
                    }
                ]
            )
            deadline = time.monotonic() + 3
            while True:
                screen(bag_ref, focused=True)
                epoch, current_slot, refreshed, current_ref = observe()
                if epoch != generation or current_slot != pet_slot or current_ref not in (None, ref):
                    raise ClientError("equipment_changed", "双击后原宠物或装备身份变化。")
                # 背包和宠物装备可能先后更新；只等待两者在原场景中同时确认。
                if (
                    current_ref is None
                    and worn.items() <= refreshed.items()
                    and len(refreshed) == len(worn) + 1
                    and item_id in refreshed.values()
                ):
                    break
                if time.monotonic() >= deadline:
                    raise ClientError("equipment_pending", "未确认原槽清空、保留全部旧件并新增目标装备。")
                time.sleep(0.1)
        finally:
            toggle(bag_ref)
            screen()

        check()
        return {
            "status": "equipped",
            "character_id": cid,
            "item_id": item_id,
            "slot": slot,
            "pet_id": pet_id,
            "instance": instance,
        }
    except ClientError as error:
        if attempted:
            raise ClientError(
                "pet_wear_unconfirmed", "宠物装备结果未确认，不得重放。", {"cause": error.code}
            ) from error
        raise ClientError("pet_wear_rejected", error.message, {"cause": error.code}) from error
