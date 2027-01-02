"""必要时提交一次原版宠物药栏配置，在原场景按原宠的目标药栏核销。"""

import time
from typing import cast

from .backend import Backend, ClientError, JsonObject
from .bridge import BridgeClient, require_input_idle
from .catalog import Catalog
from .control_lease import require_maintenance, require_workflow_character
from .engines.inventory import InventorySnapshot
from .strategies import compile_strategy


_COLUMNS = {"hp": ("24", 1812002), "mp": ("25", 1812003)}
_BIND = """local submitted = false
local function main(context)
    local game, original = context.game, context.options
    local player, owner = game.player, context.tick.script_id
    local status = player.status()
    local tx = status.slots.transaction
    if submitted then
        -- 准入拒绝及派发完成后事务槽都可能已释放，只认本会话的反馈。
        if tx.feedback_session_id == owner then
            if tx.dispatched then return "done", "dispatched" end
            if tx.effect == "rejected" then return "done", "rejected" end
        end
        if tx.session_id ~= owner or tx.input_action ~= "set_pet_potion" then return "done", "unknown" end
        return
    end
    if type(player.set_pet_potion) ~= "function" or status.busy ~= false or status.blocked_reason
        or #status.held > 0 or not tx then return "done", "rejected" end
    for _, slot in pairs(status.slots) do
        if slot.input_action or slot.protection_releasing then return "done", "rejected" end
    end
    local world, care, inventory = game.world, game.character.pet_care, game.inventory
    if not world.ready or world.dead or world.instance_id ~= original.instance_id
        or game.character.id ~= original.character_id
        or not care or care.character_id ~= original.character_id or care.generation ~= original.generation
        or not care.inventory_complete or care.active_count ~= 1 or not care.pets or not care.equipment
        or care.equipment[original.pendant_slot] ~= original.pendant
        or care.hp_item ~= original.hp or care.mp_item ~= original.mp
        or inventory.status ~= "ok" or not inventory.checksums_valid or #inventory.unavailable > 0 then
        return "done", "rejected"
    end
    local found, cash, seen = false, false, {}
    for _, pet in ipairs(care.pets) do
        if pet.active ~= (pet.instance == original.instance) then return "done", "rejected" end
        if pet.active then
            if found or pet.slot ~= original.pet_slot or pet.item_id ~= original.pet_id then return "done", "rejected" end
            found = true
        end
    end
    for _, row in ipairs(inventory.items) do
        if row.inventory_type == 5 and row.slot == original.pet_slot then
            if cash or row.item_id ~= original.pet_id then return "done", "rejected" end
            cash = true
        elseif row.inventory_type == 2 and row.item_id == original.item_id then
            local key = tostring(math.tointeger(row.slot))
            if seen[key] or not row.quantity or original.stacks[key] ~= row.quantity then return "done", "rejected" end
            seen[key] = true
        end
    end
    for key in pairs(original.stacks) do
        if not seen[key] then return "done", "rejected" end
    end
    if not found or not cash then return "done", "rejected" end
    submitted = player.set_pet_potion(original.column, original.item_id, original.previous)
    if not submitted then return "done", "rejected" end
end
"""


def bind(
    backend: Backend, *, item_id: int, slot: int, pet_id: int, instance: int, column: str, previous: int
) -> JsonObject:
    attempted = False
    script_id = None
    try:
        require_maintenance()
        if (
            column not in _COLUMNS
            or slot <= 0
            or item_id // 10000 not in (200, 201, 202)
            or previous < 0
            or pet_id // 10000 != 500
            or instance <= 0
        ):
            raise ClientError("invalid_target", "需要原出战宠物、有效药栏及普通消费背包原槽中的新药品。")
        pendant_slot, pendant = _COLUMNS[column]
        bridge = BridgeClient(backend.root, backend.name, backend.instance)
        start = bridge.snapshot()
        character = start["character"]
        cid = backend.runtime.character_id
        if (
            not cid
            or cid <= 0
            or not start["ready"]
            or not character
            or character["id"] != cid
            or start["run_id"] != backend.runtime.run_id
        ):
            raise ClientError("character_unavailable", "当前实例未绑定原角色。")
        require_workflow_character(cid)

        def check() -> None:
            require_input_idle(bridge, start["instance_id"], start["run_id"])
            current = bridge.snapshot()
            if (
                current.get("dead")
                or current["pid"] != start["pid"]
                or current["run_id"] != start["run_id"]
                or current["instance_id"] != start["instance_id"]
                or not isinstance(current.get("character"), dict)
                or current["character"].get("id") != cid
            ):
                raise ClientError("identity_changed", "药品配置期间客户端或角色已变化。")

        def require_observation(data: JsonObject) -> None:
            client = data.get("client")
            if (
                not isinstance(client, dict)
                or client.get("run_id") != start["run_id"]
                or data.get("instance_id") != start["instance_id"]
                or data.get("unavailable") != []
            ):
                raise ClientError("observation_changed", "药品配置读数不可用或不属于原角色实例。")

        def observe_pet() -> tuple[JsonObject, JsonObject, JsonObject]:
            check()
            character = backend.read("character")
            require_observation(character)
            care = character.get("pet_care")
            if (
                character.get("character_id") != cid
                or not isinstance(care, dict)
                or care.get("character_id") != cid
                or care.get("active_count") != 1
                or not isinstance(care.get("pets"), list)
            ):
                raise ClientError("pet_unavailable", "未确认原角色的当前出战宠物。")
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
            return character, care, active[0]

        character, care, pet = observe_pet()
        receipt: JsonObject = {
            "status": "bound",
            "character_id": cid,
            "item_id": item_id,
            "pet_id": pet_id,
            "instance": instance,
            "column": column,
            "previous": previous,
            "slot": slot,
        }
        target = f"{column}_item"
        if care.get(target) == item_id:
            # 原宠当前药栏已经达标，只有实际改栏才依赖药品库存、挂件和另一栏。
            check()
            return {**receipt, "already_bound": True}
        spec = Catalog(backend.root).consume_properties(item_id, "spec")
        if not any(type(spec.get(k)) is int and spec[k] > 0 for k in (column, column + "R")):
            raise ClientError("wrong_recovery", "药品没有对应栏的恢复属性。")
        bag = backend.read("inventory", "--type", "2", "--type", "5")
        require_observation(bag)
        if (
            bag.get("native_values_valid") is not True
            or character.get("action_idle") is not True
            or care.get("inventory_complete") is not True
            or type(care.get("generation")) is not int
            or not isinstance(care.get("equipment"), dict)
            or care["equipment"].get(pendant_slot) != pendant
        ):
            raise ClientError("pet_unavailable", "未确认角色空闲、完整背包和对应自动用药挂件。")
        pet_slot = pet.get("slot")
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
        columns = {key: care.get(f"{key}_item") for key in _COLUMNS}
        if slot not in stacks or any(type(v) is not int or v < 0 for v in columns.values()):
            raise ClientError("potion_unknown", "未确认原槽药品和当前两栏配置。")
        if columns[column] != previous:
            raise ClientError("previous_changed", "原药栏与请求不一致。")
        code = compile_strategy(
            _BIND,
            {
                "instance_id": start["instance_id"],
                "character_id": cid,
                "generation": care["generation"],
                "pet_slot": pet_slot,
                "pet_id": pet_id,
                "instance": str(instance),
                "pendant_slot": pendant_slot,
                "pendant": pendant,
                "column": column,
                "item_id": item_id,
                "previous": previous,
                "stacks": {str(n): count for n, count in stacks.items()},
                **columns,
            },
            {"instance_id": start["instance_id"], "character_id": cid},
        )
        check()
        # 发布后仅本次脚本明确拒绝可认定未派发；超时或反馈归属不明都不能重放。
        attempted = True
        report = bridge.run_script(code=code, seconds=3, timeout=5)
        script_id = report.get("script_id")
        script = report.get("script")
        if (
            not isinstance(script_id, str)
            or not script_id
            or report.get("status") != "completed"
            or report.get("reason") != "script_returned"
            or not isinstance(script, dict)
        ):
            raise ClientError("script_unconfirmed", "未确认药栏配置脚本正常结束。")
        if script.get("return_reason") == "rejected":
            attempted = False
            raise ClientError("potion_rejected", "药栏配置条件不符或客户端不支持，未派发。")
        if script.get("return_reason") != "dispatched":
            raise ClientError("script_unconfirmed", "未确认本次药栏配置已派发。")
        deadline = time.monotonic() + 3
        while True:
            _, refreshed, _ = observe_pet()
            if refreshed.get(target) == item_id:
                break
            if refreshed.get(target) != previous:
                raise ClientError("potion_changed", "原宠物目标药栏变化不符。")
            if time.monotonic() >= deadline:
                raise ClientError("effect_unknown", "未确认原宠物的指定药栏生效。")
            time.sleep(0.1)
        check()
        return {**receipt, "script_id": script_id}
    except ClientError as error:
        details: JsonObject = {"cause": error.code}
        script_id = script_id or error.details.get("script_id")
        if isinstance(script_id, str) and script_id:
            details["script_id"] = script_id
        if attempted:
            raise ClientError("pet_potion_unconfirmed", "宠物药品配置未确认，不得重放。", details) from error
        raise ClientError("pet_potion_rejected", error.message, details) from error
