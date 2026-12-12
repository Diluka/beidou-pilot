"""开发服独占控制期间，通过原版消费栏给唯一最饿的出战宠物喂一次食品。"""

import os
import time
from typing import cast

from . import pet, ui
from .backend import Backend, ClientError, JsonObject
from .bridge import BridgeClient, require_input_idle
from .control_lease import require_workflow_character
from .engines.inventory import InventorySnapshot


def feed(
    backend: Backend, *, item_id: int, slot: int, pet_id: int, instance: int, fullness: int, before: int
) -> JsonObject:
    attempted = False
    try:
        if os.environ.get("BEIDOU_WORKBENCH_ENV") != "dev":
            raise ClientError("unsupported_capability", "原版背包喂食仅适用于开发服。")
        if (
            item_id != 2120000
            or slot <= 0
            or before <= 0
            or pet_id // 10000 != 500
            or instance <= 0
            or not 0 <= fullness < 70
        ):
            raise ClientError("invalid_feed", "只允许给饱满度低于 70 的出战宠物喂原槽宠物食品。")
        bridge = BridgeClient(backend.root, backend.name, backend.instance)
        start = bridge.snapshot()
        actor = start["character"]
        if not start["ready"] or not actor or start["map_id"] is None:
            raise ClientError("character_unavailable", "喂食前无法确认角色或地图。")
        cid = actor["id"]
        require_workflow_character(cid)

        def check() -> None:
            require_input_idle(bridge, start["instance_id"], start["run_id"])
            current = bridge.snapshot()
            character = current["character"]
            if (
                not current["ready"]
                or not character
                or character["id"] != cid
                or any(current[k] != start[k] for k in ("pid", "instance_id", "run_id", "map_id", "scene_generation"))
            ):
                raise ClientError("identity_changed", "喂食期间客户端、角色或场景已变化。")

        def check_observation(data: JsonObject) -> None:
            client = data.get("client")
            if (
                not isinstance(client, dict)
                or client.get("run_id") != start["run_id"]
                or data.get("instance_id") != start["instance_id"]
                or data.get("scene_generation") != start["scene_generation"]
                or data.get("unavailable") != []
            ):
                raise ClientError("observation_changed", "喂食读数不可用或不属于原场景。")

        def observe() -> tuple[int, int, dict[int, int], int]:
            check()
            inventory = backend.read("inventory", "--type", "2", "--type", "5")
            character = backend.read("character")
            check_observation(inventory)
            check_observation(character)
            if inventory.get("native_values_valid") is not True:
                raise ClientError("inventory_unavailable", "背包校验未通过。")
            care = character.get("pet_care")
            if (
                character.get("character_id") != cid
                or not isinstance(care, dict)
                or care.get("character_id") != cid
                or care.get("inventory_complete") is not True
                or type(care.get("generation")) is not int
                or not isinstance(care.get("pets"), list)
            ):
                raise ClientError("pet_unavailable", "未确认原角色的完整宠物记录。")
            cash: dict[int, int] = {}
            stacks: dict[int, int] = {}
            for entry in cast(InventorySnapshot, inventory)["items"]:
                n, kind, code = entry["slot"], entry["inventory_type"], entry["item_id"]
                if kind == 5 and code // 10000 == 500:
                    if n <= 0 or n in cash:
                        raise ClientError("cash_slot_invalid", "现金栏宠物槽位不明确。")
                    cash[n] = code
                if kind == 2 and code == item_id:
                    count = entry["quantity"]
                    if n <= 0 or n in stacks or count is None or count <= 0:
                        raise ClientError("food_unknown", "食品槽位或数量不可用。")
                    stacks[n] = count
            serials: set[str] = set()
            active: dict[str, tuple[int, int]] = {}
            for row in care["pets"]:
                if not isinstance(row, dict):
                    raise ClientError("pet_unavailable", "无法识别宠物记录。")
                n, serial, value = row.get("slot"), row.get("instance"), row.get("fullness")
                if (
                    type(n) is not int
                    or n not in cash
                    or cash[n] != row.get("item_id")
                    or type(row.get("active")) is not bool
                    or not isinstance(serial, str)
                    or serial in serials
                ):
                    raise ClientError("pet_changed", "现金栏与宠物实例或出战状态不符。")
                del cash[n]
                serials.add(serial)
                if row["active"]:
                    if type(value) is not int or not 0 <= value <= 100:
                        raise ClientError("fullness_unknown", "出战宠物的饱满度未知。")
                    active[serial] = (n, value)
                    if serial == str(instance) and row["item_id"] != pet_id:
                        raise ClientError("pet_changed", "出战实例与原宠物不符。")
            if cash or len(active) != care.get("active_count") or str(instance) not in active:
                raise ClientError("pet_changed", "未确认原出战宠物。")
            pet_slot, value = active.pop(str(instance))
            # 喂食后目标的饱满度可能高于其他宠物，不再按最低值选择。
            if not attempted and (value != fullness or any(other <= value for _, other in active.values())):
                raise ClientError("target_changed", "原宠物饱满度已变或不是唯一最低值。")
            return care["generation"], pet_slot, stacks, value

        def toggle(expected_ref: str | None) -> None:
            check()
            bindings = backend.read("hotkeys")["bindings"]
            if [(b["type"], b["id"]) for b in bindings if b["key"] == "i"] != [(4, 1)]:
                raise ClientError("inventory_key_changed", "原版背包键位已改变。")
            ui.focus_game(backend)
            current = pet._window(backend, pet._BAG)
            if (current["instance_ref"] if current else None) != expected_ref:
                raise ClientError("inventory_changed", "背包窗口已变化，不切换窗口。")
            check()
            backend.desktop([{"action": "hold", "keys": ["i"], "seconds": 0.08}, {"action": "wait", "seconds": 0.25}])

        generation, pet_slot, stacks, _ = observe()
        if slot not in stacks or sum(stacks.values()) != before:
            raise ClientError("food_changed", "原食品槽位或总数已变化。")
        if pet._window(backend, pet._BAG):
            raise ClientError("inventory_busy", "已有背包窗口，不接管。")
        toggle(None)
        bag = pet._window(backend, pet._BAG)
        if not bag:
            raise ClientError("inventory_missing", "未确认背包已打开。")
        try:
            win = ui.open_window(backend, "inventory")
            if win.get("instance_ref") != bag["instance_ref"]:
                raise ClientError("inventory_changed", "背包窗口已变化。")
            check()
            ui.click_window(backend, win, 54, 34)
            if observe() != (generation, pet_slot, stacks, fullness):
                raise ClientError("target_changed", "原宠物或食品已变化。")
            screen = ui.read_ui(backend)
            check_observation(cast(JsonObject, screen))
            focus = screen["dialog"]["focused_window"]
            windows = screen["windows"]
            if not windows or windows[-1].get("instance_ref") != bag["instance_ref"]:
                raise ClientError("inventory_changed", "原背包不在前台。")
            win = windows[-1]
            view, rect = win["inventory"], win["root_rect"]
            if (
                not focus
                or any(focus[k] != win[k] for k in ("address", "vtables", "root_rect"))
                or not rect
                or not view
                or view["expanded"] is not False
                or view["selected_type"] != 2
                or not 0 <= slot - view["first_slot"] < 24
            ):
                raise ClientError("food_not_visible", "未确认原消费栏食品槽可见且取得焦点。")
            index = slot - view["first_slot"]
            check()
            # 原版喂食依赖真实双击；从这里起即使桌面调用报错也不能重放。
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
            expected = stacks.copy()
            expected[slot] -= 1
            if not expected[slot]:
                del expected[slot]
            deadline = time.monotonic() + 3
            while True:
                epoch, current_slot, food, value = observe()
                if (
                    (epoch, current_slot) != (generation, pet_slot)
                    or food not in (stacks, expected)
                    or value < fullness
                ):
                    raise ClientError("target_changed", "喂食后宠物身份、食品槽位或饱满度变化不符。")
                if food == expected and value > fullness:
                    break
                if time.monotonic() >= deadline:
                    raise ClientError("effect_unknown", "未确认原食品减一且原宠物饱满度上升。")
                time.sleep(0.1)
        finally:
            toggle(bag["instance_ref"])
            if pet._window(backend, pet._BAG):
                raise ClientError("inventory_not_closed", "未确认原背包已关闭。")
        check()
        return {
            "status": "fed",
            "character_id": cid,
            "pet_id": pet_id,
            "instance": instance,
            "before": before,
            "after": sum(food.values()),
            "fullness_before": fullness,
            "fullness_after": value,
        }
    except ClientError as error:
        if attempted:
            raise ClientError("pet_feed_unconfirmed", "喂食结果未确认，不得重放。", {"cause": error.code}) from error
        raise ClientError("pet_feed_rejected", error.message, {"cause": error.code}) from error
