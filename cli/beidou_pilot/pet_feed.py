"""独占控制期间，提交一次食品意图，核对原槽库存与同一出战宠物的饱满度。"""

import time
from typing import cast

from .backend import Backend, ClientError, JsonObject
from .bridge import BridgeClient, require_input_idle
from .control_lease import require_maintenance, require_workflow_character
from .engines.inventory import InventorySnapshot
from .strategies import compile_strategy
from .strategy_scene import scene_context


_FEED = """local submitted = false
local function main(context)
    local game, original = context.game, context.options
    local player = game.player
    local item = player.status().slots.item
    if submitted then
        if item.session_id == context.tick.script_id then player.use_item(nil) end
        return "done", "submitted"
    end
    local care, inventory = game.character.pet_care, game.inventory
    if item.input_action or context.tick.scene_generation ~= original.scene_generation
        or game.character.id ~= original.character_id or not care or care.character_id ~= original.character_id
        or care.generation ~= original.generation
        or not care.inventory_complete or inventory.status ~= "ok" or not inventory.checksums_valid
        or #inventory.unavailable > 0 then return "done", "rejected" end
    local found, active = false, 0
    for _, pet in ipairs(care.pets) do
        if pet.active then
            active = active + 1
            if pet.instance == original.instance then
                if found or pet.slot ~= original.pet_slot or pet.item_id ~= original.pet_id
                    or pet.fullness ~= original.fullness then return "done", "rejected" end
                found = true
            elseif not pet.fullness or pet.fullness <= original.fullness then return "done", "rejected" end
        end
    end
    if not found or active ~= care.active_count then return "done", "rejected" end
    -- use_item 按库存顺序选择第一个可用食品槽，不能指定别的槽。
    local total, cash = 0, false
    for _, row in ipairs(inventory.items) do
        if row.inventory_type == 5 and row.slot == original.pet_slot then
            cash = row.item_id == original.pet_id
        elseif row.inventory_type == 2 and row.item_id == 2120000 then
            if not row.quantity or row.quantity ~= original.stacks[tostring(math.tointeger(row.slot))]
                or (total == 0 and row.slot ~= original.slot) then return "done", "rejected" end
            total = total + row.quantity
        end
    end
    if not cash or total ~= original.before or not player.use_item(2120000) then return "done", "rejected" end
    submitted = true
end
"""


def feed(
    backend: Backend, *, item_id: int, slot: int, pet_id: int, instance: int, fullness: int, before: int
) -> JsonObject:
    attempted = False
    try:
        require_maintenance()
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

        generation, pet_slot, stacks, _ = observe()
        if not stacks or min(stacks) != slot or sum(stacks.values()) != before:
            raise ClientError("food_changed", "原食品槽位或总数已变化。")
        code = compile_strategy(
            _FEED,
            {
                "scene_generation": start["scene_generation"],
                "character_id": cid,
                "generation": generation,
                "pet_slot": pet_slot,
                "pet_id": pet_id,
                "instance": str(instance),
                "fullness": fullness,
                "slot": slot,
                "before": before,
                "stacks": {str(n): count for n, count in stacks.items()},
            },
            scene_context(start),
        )
        check()
        # 发布后即使等待超时也不能重放；仅脚本明确拒绝时可确认未提交。
        attempted = True
        report = bridge.run_script(code=code, seconds=3, timeout=5)
        script = report.get("script")
        if report["status"] != "completed" or report.get("reason") != "script_returned" or not isinstance(script, dict):
            raise ClientError("script_unconfirmed", "未确认喂食脚本正常结束。")
        if script.get("return_reason") == "rejected":
            attempted = False
            raise ClientError("feed_rejected", "原宠物、食品或物品槽状态已变化，未提交喂食。")
        if script.get("return_reason") != "submitted":
            raise ClientError("script_unconfirmed", "未确认喂食意图已提交。")
        expected = stacks.copy()
        expected[slot] -= 1
        if not expected[slot]:
            del expected[slot]
        deadline = time.monotonic() + 3
        while True:
            epoch, current_slot, food, value = observe()
            if (epoch, current_slot) != (generation, pet_slot) or food not in (stacks, expected) or value < fullness:
                raise ClientError("target_changed", "喂食后宠物身份、食品槽位或饱满度变化不符。")
            if food == expected and value > fullness:
                break
            if time.monotonic() >= deadline:
                raise ClientError("effect_unknown", "未确认原食品减一且原宠物饱满度上升。")
            time.sleep(0.1)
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
