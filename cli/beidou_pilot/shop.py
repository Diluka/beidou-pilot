"""读取当前普通商店；开关与买卖通过游戏线程中的原生请求提交。"""

import json
import os
import time
from typing import Literal, cast
import uuid

from . import recharge_quote
from .backend import Backend, ClientError, JsonObject
from .bridge import BridgeClient
from .catalog import Catalog
from .control_lease import require_workflow_character
from .engines.character import CharacterSnapshot
from .engines.inventory import InventorySnapshot
from .engines.shop import ShopSnapshot
from .items import read_inventory
from .workflow_window import interaction_line


_OPEN_REQUEST_MAXIMUM_DISTANCE = 100


def read_shop(backend: Backend) -> JsonObject:
    snapshot = backend.read("shop")
    catalog = Catalog(backend.root)
    for side in ("buy_items", "sell_items"):
        for item in cast(list[JsonObject], snapshot[side]):
            item["name"] = catalog.item_name(cast(int, item["item_id"]))
    return snapshot


def open_shop(backend: Backend, npc_object_id: int, npc_template_id: int) -> JsonObject:
    if npc_object_id <= 0 or npc_template_id <= 0:
        raise ClientError("shop_open_target_invalid", "必须指定当前场景中的 NPC object_id 与 template_id。")
    snapshot = cast(ShopSnapshot, backend.read("shop"))
    if snapshot["unavailable"]:
        raise ClientError("shop_unavailable", "当前商店状态不可用于打开新商店。")
    if snapshot["open"]:
        if snapshot["npc_id"] == npc_template_id:
            return {"opened": True, "already_open": True, "changed": False, "npc_id": npc_template_id}
        raise ClientError("shop_blocks_open", "当前已有另一普通商店打开。")
    dialog = backend.read("dialog")
    if dialog.get("unavailable") or dialog.get("open"):
        raise ClientError("dialog_blocks_shop_open", "当前 NPC 对话状态阻止打开商店。")
    scene = backend.read("scene")
    player = scene.get("player")
    npcs = scene.get("npcs")
    if scene.get("unavailable") or not isinstance(player, dict) or not isinstance(npcs, list):
        raise ClientError("shop_open_scene_unavailable", "当前角色或 NPC 场景读数不可用。")
    matches = [
        npc
        for npc in npcs
        if isinstance(npc, dict) and npc.get("object_id") == npc_object_id and npc.get("template_id") == npc_template_id
    ]
    if len(matches) != 1:
        raise ClientError("shop_open_npc_changed", "当前场景不能唯一确认目标 NPC。")
    coordinates = (player.get("x"), player.get("y"), matches[0].get("x"), matches[0].get("y"))
    if any(type(value) not in (int, float) for value in coordinates):
        raise ClientError("shop_open_scene_unavailable", "当前角色或 NPC 坐标不可用。")
    player_x, player_y, npc_x, npc_y = cast(tuple[int | float, int | float, int | float, int | float], coordinates)
    if (player_x - npc_x) ** 2 + (player_y - npc_y) ** 2 > _OPEN_REQUEST_MAXIMUM_DISTANCE**2:
        raise ClientError("shop_open_npc_out_of_range", "当前角色距离目标 NPC 过远。")
    identity = _native_lifecycle_request(backend, "open", npc_object_id=npc_object_id, npc_template_id=npc_template_id)
    deadline = time.monotonic() + 2.0
    while True:
        snapshot = cast(ShopSnapshot, backend.read("shop"))
        if not _lifecycle_identity_unchanged(backend, identity):
            raise ClientError(
                "shop_lifecycle_not_confirmed",
                "原生打开调用后实例、场景或角色已变化；请核对现场，勿重放。",
                {"lifecycle_result": "unknown", **identity},
            )
        if not snapshot["unavailable"] and snapshot["open"]:
            if snapshot["npc_id"] == npc_template_id:
                return {
                    "opened": True,
                    "already_open": False,
                    "changed": True,
                    "npc_id": npc_template_id,
                    **identity,
                }
            raise ClientError(
                "shop_lifecycle_not_confirmed",
                "原生调用后打开了不同商店；请核对现场，勿重放。",
                {"lifecycle_result": "unknown", **identity},
            )
        dialog = backend.read("dialog")
        if dialog.get("open"):
            raise ClientError(
                "shop_lifecycle_not_confirmed",
                "目标 NPC 打开了对话而不是商店；请核对现场，勿重放。",
                {"lifecycle_result": "unknown", "npc_id": dialog.get("npc_id"), **identity},
            )
        if time.monotonic() >= deadline:
            raise ClientError(
                "shop_lifecycle_not_confirmed",
                "原生打开调用后的商店状态未知；请核对现场，勿重放。",
                {"lifecycle_result": "unknown", **identity},
            )
        time.sleep(0.05)


def _lifecycle_identity_unchanged(backend: Backend, identity: JsonObject) -> bool:
    try:
        state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
    except ClientError:
        return False
    character = state.get("character")
    return (
        state.get("ready") is True
        and state.get("instance_id") == identity.get("instance_id")
        and state.get("run_id") == identity.get("run_id")
        and state.get("scene_generation") == identity.get("scene_generation")
        and isinstance(character, dict)
        and character.get("id") == identity.get("character_id")
    )


def close_shop(backend: Backend) -> JsonObject:
    snapshot = cast(ShopSnapshot, backend.read("shop"))
    if snapshot["unavailable"]:
        raise ClientError(
            "shop_unavailable", "当前商店状态不可用于确认关闭。", {"unavailable": snapshot["unavailable"]}
        )
    if not snapshot["open"]:
        _verify_shop_closed(backend)
        return {"closed": True, "already_closed": True, "changed": False, "quantity_cancelled": False}
    if snapshot["quantity_dialog"] is not None:
        raise ClientError("shop_quantity_dialog_open", "数量框仍在，原生关闭未提交。")
    window = snapshot["window"]
    npc_id = snapshot["npc_id"]
    if window is None or type(npc_id) is not int or npc_id <= 0:
        raise ClientError("shop_window_unavailable", "当前商店窗口不能唯一确认。")
    try:
        window_address = int(window["address"], 16)
        identity = tuple(int(value, 16) for value in window["instance_ref"].split(":"))
        if len(identity) != 3 or identity[0] != window_address:
            raise ValueError("window identity mismatch")
    except (AttributeError, KeyError, TypeError, ValueError) as error:
        raise ClientError("shop_window_unavailable", "当前商店窗口身份无效。") from error
    request = _native_lifecycle_request(
        backend,
        "close",
        window=window_address,
        window_token_a=identity[1],
        window_token_b=identity[2],
        shop_npc=npc_id,
    )
    deadline = time.monotonic() + 2.0
    while True:
        snapshot = cast(ShopSnapshot, backend.read("shop"))
        if not _lifecycle_identity_unchanged(backend, request):
            raise ClientError(
                "shop_lifecycle_not_confirmed",
                "原生关闭调用后实例、场景或角色已变化；请核对现场，勿重放。",
                {"lifecycle_result": "unknown", **request},
            )
        if snapshot["unavailable"]:
            raise ClientError(
                "shop_lifecycle_not_confirmed",
                "原生关闭调用后的商店读数不可用；请核对现场，勿重放。",
                {"lifecycle_result": "unknown", **request},
            )
        if not snapshot["open"]:
            try:
                _verify_shop_closed(backend)
            except ClientError as error:
                raise ClientError(
                    "shop_lifecycle_not_confirmed",
                    "普通商店已从领域观察消失，但窗口链未确认关闭；请核对现场，勿重放。",
                    {"lifecycle_result": "unknown", **request},
                ) from error
            if not _lifecycle_identity_unchanged(backend, request):
                raise ClientError(
                    "shop_lifecycle_not_confirmed",
                    "商店与窗口链后验期间实例、场景或角色已变化；请核对现场，勿重放。",
                    {"lifecycle_result": "unknown", **request},
                )
            return {
                "closed": True,
                "already_closed": False,
                "changed": True,
                "quantity_cancelled": False,
                **request,
            }
        current = snapshot["window"]
        if current is None or current.get("instance_ref") != window["instance_ref"]:
            raise ClientError(
                "shop_lifecycle_not_confirmed",
                "原生关闭调用后商店窗口身份变化；请核对现场，勿重放。",
                {"lifecycle_result": "unknown", **request},
            )
        if time.monotonic() >= deadline:
            raise ClientError(
                "shop_lifecycle_not_confirmed",
                "原生关闭调用后的商店状态未知；请核对现场，勿重放。",
                {"lifecycle_result": "unknown", **request},
            )
        time.sleep(0.05)


def _native_lifecycle_request(
    backend: Backend,
    action: Literal["open", "close"],
    *,
    npc_object_id: int = 0,
    npc_template_id: int = 0,
    window: int = 0,
    window_token_a: int = 0,
    window_token_b: int = 0,
    shop_npc: int = 0,
) -> JsonObject:
    if backend.name != "beidou":
        raise ClientError("unsupported_capability", "该客户端不提供原生普通商店生命周期。")
    state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
    character = state["character"]
    if not state["ready"] or character is None or character["id"] <= 0:
        raise ClientError("character_unavailable", "角色状态不可用于提交商店生命周期请求。")
    require_workflow_character(character["id"])
    request_id = uuid.uuid4().hex
    deadline_ms = int(time.time() * 1000) + 1500
    request_identity: JsonObject = {
        "request_id": request_id,
        "instance_id": state["instance_id"],
        "run_id": state["run_id"],
        "scene_generation": state["scene_generation"],
        "character_id": character["id"],
        "deadline_ms": deadline_ms,
    }
    directory = backend.paths.bridge
    temporary = directory / ("shop-lifecycle-action-" + request_id + ".tmp")
    request = directory / "shop-lifecycle-action.txt"
    result = directory / ("shop-lifecycle-result-" + request_id + ".json")
    line = interaction_line(
        1,
        f"{state['instance_id']} {state['run_id']} {request_id} {state['scene_generation']} "
        f"{character['id']} {0 if action == 'open' else 1} {npc_object_id} {npc_template_id} "
        f"{window} {window_token_a} {window_token_b} {shop_npc} {deadline_ms}",
    )
    try:
        with temporary.open("x", encoding="ascii") as handle:
            handle.write(line)
        os.link(temporary, request)
    except OSError as error:
        raise ClientError(
            "shop_lifecycle_publish_failed",
            "原生商店生命周期请求未发布。",
            {"request_id": request_id, "reason": str(error)},
        ) from error
    finally:
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            pass
    until = time.monotonic() + 2.0
    while True:
        try:
            raw = json.loads(result.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            raw = None
        if isinstance(raw, dict) and raw.get("request_id") == request_id:
            if (
                type(raw.get("protocol")) is not int
                or raw["protocol"] != 1
                or raw.get("status") not in ("sent", "rejected")
                or not isinstance(raw.get("reason"), str)
            ):
                raise ClientError(
                    "shop_lifecycle_not_confirmed",
                    "原生商店生命周期结果格式无效；请核对现场，勿重放。",
                    {"lifecycle_result": "unknown", **request_identity},
                )
            if raw["status"] == "rejected":
                raise ClientError(
                    "shop_lifecycle_rejected",
                    "原生桥拒绝了商店生命周期请求，未调用。",
                    {**request_identity, "reason": raw["reason"]},
                )
            return request_identity
        if time.monotonic() >= until:
            raise ClientError(
                "shop_lifecycle_not_confirmed",
                "原生商店生命周期是否已调用未知；请核对现场，勿重放。",
                {"lifecycle_result": "unknown", **request_identity},
            )
        time.sleep(0.02)


def _verify_shop_closed(backend: Backend) -> None:
    # 商店领域与窗口链是独立采样；缺失或冲突时不能报告已关闭。
    ui = backend.read("ui")
    windows = cast(list[JsonObject], ui["windows"])
    shops = [window for window in windows if window.get("vtables") and window["vtables"][0] in {"0xaf0af8", "0xafe110"}]
    if ui["unavailable"] or not windows or any(not window.get("vtables") for window in windows) or shops:
        raise ClientError(
            "shop_close_not_confirmed",
            "商店窗口状态未确认；停止依赖移动的脚本，必要时关闭并重开客户端。",
            {"ui": ui, "remaining_shops": shops, "input_recovered": None},
        )


def buy(
    backend: Backend,
    item_id: int,
    count: int = 1,
    *,
    expect_npc: int | None = None,
    expect_unit_price: int | None = None,
) -> JsonObject:
    return _trade(backend, "buy", item_id, count, expect_npc=expect_npc, expect_unit_price=expect_unit_price)


def buy_group(backend: Backend, *, npc_id: int, item_id: int, capacity: int, cost: int) -> JsonObject:
    """只买一组基础补充品。商店数量为 1，消费栏新增数量取当前角色的整组上限。"""
    if os.environ.get("BEIDOU_WORKBENCH_ENV") != "dev":
        raise ClientError("unsupported_capability", "整组购买仅在隔离开发服启用。")
    if type(item_id) is not int or item_id not in (2070000, 2330000):
        raise ClientError("shop_item_unsupported", "仅支持购买基础海星镖或基础子弹整组。")
    if (
        type(npc_id) is not int
        or not 0 < npc_id <= 0xFFFFFFFF
        or type(cost) is not int
        or not 0 < cost <= 0x7FFFFFFF
        or type(capacity) is not int
        or not 0 < capacity <= 0x7FFF
        or recharge_quote.capacities(backend).get(item_id) != capacity
    ):
        raise ClientError("shop_quote_changed", "整组商店、价格或当前角色的容量未确认，未提交购买。")
    return _trade(backend, "buy", item_id, 1, expect_npc=npc_id, expect_unit_price=cost, group_capacity=capacity)


def _group_slots(
    inventory: InventorySnapshot, wallet: CharacterSnapshot, identity: JsonObject, item_id: int
) -> dict[int, tuple[int, int] | None]:
    """保留全部已占用的消费栏槽位，并按原槽记录同类补充品，含余量为零的组。"""
    limit = inventory.get("capacities", {}).get("2")
    if (
        type(limit) is not int
        or limit <= 0
        or wallet.get("character_id") != identity["character_id"]
        or any(
            inventory.get(key) != identity[key] or wallet.get(key) != identity[key]
            for key in ("instance_id", "scene_generation")
        )
    ):
        raise ClientError("inventory_unavailable", "整组购买的角色、场景或消费栏容量未确认。")
    slots: dict[int, tuple[int, int] | None] = {}
    for row in inventory["items"]:
        slot, item = row["slot"], row["item_id"]
        if row["inventory_type"] != 2 or type(slot) is not int or not 1 <= slot <= limit or slot in slots:
            raise ClientError("inventory_unavailable", "消费栏槽位无法唯一确认。")
        slots[slot] = None
        if item // 10000 == item_id // 10000:
            quantity = row["quantity"]
            if type(quantity) is not int or quantity < 0:
                raise ClientError("inventory_unavailable", "原槽补充品余量未知。")
            slots[slot] = (item, quantity)
    return slots


def sell(
    backend: Backend,
    item_id: int,
    count: int = 1,
    slot: int | None = None,
    *,
    max_proceeds: int | None = None,
    subject_fingerprint: str | None = None,
    dominator_slot: int | None = None,
    dominator_fingerprint: str | None = None,
) -> JsonObject:
    return _trade(
        backend,
        "sell",
        item_id,
        count,
        slot,
        subject_fingerprint,
        dominator_slot,
        dominator_fingerprint,
        max_proceeds,
    )


def _native_trade_request(
    backend: Backend,
    snapshot: ShopSnapshot,
    direction: Literal["buy", "sell"],
    item_id: int,
    target: int,
    count: int,
    raw_price: int,
    subject_fingerprint: str | None = None,
    dominator_slot: int | None = None,
    dominator_fingerprint: str | None = None,
) -> JsonObject:
    if backend.name != "beidou":
        raise ClientError("unsupported_capability", "该客户端不提供原生普通商店交易。")
    state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
    character = state["character"]
    window = snapshot["window"]
    npc_id = snapshot["npc_id"]
    if not state["ready"] or character is None or character["id"] <= 0:
        raise ClientError("character_unavailable", "角色状态不可用于提交商店交易。")
    require_workflow_character(character["id"])
    if window is None or not isinstance(npc_id, int) or npc_id <= 0:
        raise ClientError("shop_unavailable", "当前商店身份不可用于提交交易。")
    try:
        window_address = int(window["address"], 16)
        window_identity = tuple(int(value, 16) for value in window["instance_ref"].split(":"))
        if len(window_identity) != 3 or window_identity[0] != window_address:
            raise ValueError("window identity mismatch")
    except (AttributeError, KeyError, TypeError, ValueError) as error:
        raise ClientError("shop_unavailable", "当前商店窗口身份无效。") from error
    buy_tab = snapshot.get("buy_tab_index") if direction == "buy" else 0
    if type(buy_tab) is not int or buy_tab not in (0, 1):
        raise ClientError("shop_unavailable", "购买页签未知，未提交交易。")
    guard = (subject_fingerprint, dominator_slot, dominator_fingerprint)
    guarded = all(value is not None for value in guard)
    if any(value is not None for value in guard) and not guarded:
        raise ClientError("shop_sale_guard_invalid", "装备出售身份门禁必须同时指定目标与支配装备。")
    if guarded:
        if (
            direction != "sell"
            or item_id // 1000000 != 1
            or count != 1
            or not 0 < target <= 0x7FFF
            or not isinstance(subject_fingerprint, str)
            or len(subject_fingerprint) != 32
            or any(character not in "0123456789abcdef" for character in subject_fingerprint)
            or type(dominator_slot) is not int
            or not -51 <= dominator_slot < 0
            or not isinstance(dominator_fingerprint, str)
            or len(dominator_fingerprint) != 32
            or any(character not in "0123456789abcdef" for character in dominator_fingerprint)
        ):
            raise ClientError("shop_sale_guard_invalid", "装备出售身份门禁参数无效。")
        current = read_inventory(backend, 1, equipped=True)
        subjects = [entry for entry in current["items"] if entry.get("slot") == target]
        subject = subjects[0] if len(subjects) == 1 else None
        subject_equipment = subject.get("equipment") if subject is not None else None
        if (
            subject is None
            or subject.get("inventory_type") != 1
            or subject.get("item_id") != item_id
            or subject.get("quantity") != 1
            or not isinstance(subject_equipment, dict)
            or subject_equipment.get("instance_fingerprint") != subject_fingerprint
        ):
            raise ClientError(
                "shop_sale_subject_changed",
                "待售装备内容已变化，未发布交易。",
                {"item_id": item_id, "slot": target},
            )
        dominators = [entry for entry in current["equipped"] if entry.get("slot") == dominator_slot]
        dominator = dominators[0] if len(dominators) == 1 else None
        dominator_equipment = dominator.get("equipment") if dominator is not None else None
        if (
            dominator is None
            or dominator.get("inventory_type") != 1
            or dominator.get("quantity") != 1
            or not isinstance(dominator_equipment, dict)
            or dominator_equipment.get("instance_fingerprint") != dominator_fingerprint
        ):
            raise ClientError(
                "shop_sale_dominator_changed",
                "当前已装备的支配者已变化，未发布交易。",
                {"dominator_slot": dominator_slot},
            )
    request_id = uuid.uuid4().hex
    deadline_ms = int(time.time() * 1000) + 2000
    request_identity: JsonObject = {
        "request_id": request_id,
        "instance_id": state["instance_id"],
        "run_id": state["run_id"],
        "scene_generation": state["scene_generation"],
        "character_id": character["id"],
        "deadline_ms": deadline_ms,
    }
    directory = backend.paths.bridge
    temporary = directory / ("shop-action-" + request_id + ".tmp")
    request = directory / "shop-action.txt"
    result = directory / ("shop-action-result-" + request_id + ".json")
    line = interaction_line(
        3,
        f"{state['instance_id']} {state['run_id']} {request_id} {state['scene_generation']} "
        f"{character['id']} {window_address} {window_identity[1]} {window_identity[2]} {npc_id} "
        f"{0 if direction == 'buy' else 1} {item_id} {target} {count} {raw_price} {buy_tab} "
        f"{subject_fingerprint or '-'} {dominator_slot or 0} {dominator_fingerprint or '-'} {deadline_ms}",
    )
    try:
        with temporary.open("x", encoding="ascii") as handle:
            handle.write(line)
        os.link(temporary, request)
    except OSError as error:
        raise ClientError(
            "shop_action_publish_failed",
            "原生商店交易请求未发布。",
            {"request_id": request_id, "reason": str(error)},
        ) from error
    finally:
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            pass
    until = time.monotonic() + 2.0
    while True:
        try:
            raw = json.loads(result.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            raw = None
        if isinstance(raw, dict) and raw.get("request_id") == request_id:
            if (
                type(raw.get("protocol")) is not int
                or raw["protocol"] != 1
                or raw.get("status") not in ("sent", "rejected")
                or not isinstance(raw.get("reason"), str)
                or type(raw.get("quote")) is not int
                or raw["quote"] < 0
            ):
                raise ClientError(
                    "shop_trade_not_confirmed",
                    "原生商店交易结果格式无效；请核对现场，勿重放交易。",
                    {"trade_result": "unknown", **request_identity},
                )
            if raw["status"] == "rejected":
                raise ClientError(
                    "shop_action_rejected",
                    "原生桥拒绝了商店交易，未提交。",
                    {**request_identity, "reason": raw["reason"]},
                )
            return {**request_identity, "quote": raw["quote"]}
        if time.monotonic() >= until:
            raise ClientError(
                "shop_trade_not_confirmed",
                "原生商店交易是否已发送未知；请核对现场，勿重放交易。",
                {"trade_result": "unknown", **request_identity},
            )
        time.sleep(0.02)


def _trade(
    backend: Backend,
    direction: Literal["buy", "sell"],
    item_id: int,
    count: int,
    slot: int | None = None,
    subject_fingerprint: str | None = None,
    dominator_slot: int | None = None,
    dominator_fingerprint: str | None = None,
    max_proceeds: int | None = None,
    *,
    expect_npc: int | None = None,
    expect_unit_price: int | None = None,
    group_capacity: int | None = None,
) -> JsonObject:
    if not 1 <= count <= 1000:
        raise ClientError("invalid_count", "单次交易数量须为 1 至 1000。")
    if max_proceeds is not None and (type(max_proceeds) is not int or not 1 <= max_proceeds <= 0xFFFFFFFF):
        raise ClientError("invalid_max_proceeds", "成交总收入上限须为不超过 uint32 的正整数。")
    snapshot = cast(ShopSnapshot, backend.read("shop"))
    window = snapshot["window"]
    if not snapshot["open"] or window is None:
        raise ClientError("shop_closed", "请先正常打开普通 NPC 商店。")
    if snapshot["unavailable"] or window["vtables"][0] != "0xafe110":
        raise ClientError("shop_unavailable", "当前商店读数不可用于交易。", {"unavailable": snapshot["unavailable"]})
    if snapshot["busy"] or snapshot["quantity_dialog"] is not None:
        raise ClientError("shop_transaction_pending", "当前商店已有待处理的交易。")
    inventory_type = item_id // 1000000
    if inventory_type not in (1, 2, 3, 4):
        raise ClientError("shop_item_unsupported", "只支持普通装备、消费、设置和其他物品。")
    if item_id // 10000 in (207, 233) and group_capacity is None:
        raise ClientError("shop_price_unsupported", "当前交易不支持飞镖或子弹补充物品。")

    wallet = cast(CharacterSnapshot, backend.read("character"))
    if not wallet["mesos_checksum_valid"] or wallet["mesos"] is None:
        raise ClientError("mesos_unavailable", "当前金币读数不可用。")
    money_before = wallet["mesos"]
    inventory = read_inventory(backend, inventory_type)
    if group_capacity is not None:
        state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
        character = state["character"]
        if (
            not state["ready"]
            or not character
            or any(snapshot.get(key) != state[key] for key in ("instance_id", "scene_generation"))
        ):
            raise ClientError("shop_unavailable", "商店与角色不在同一场景，未购买整组。")
        group_identity: JsonObject = {
            "character_id": character["id"],
            "instance_id": state["instance_id"],
            "scene_generation": state["scene_generation"],
        }
        before_slots = _group_slots(inventory, wallet, group_identity, item_id)
        slot_limit = inventory["capacities"]["2"]
        if len(before_slots) == slot_limit:
            raise ClientError("inventory_full", "消费栏没有空槽，无法购买新的一组。")
    quantities = [entry["quantity"] for entry in inventory["items"] if entry["item_id"] == item_id]
    if any(quantity is None for quantity in quantities):
        raise ClientError("inventory_unavailable", "交易物品的库存数量未知。")
    quantity_before = sum(cast(list[int], quantities))

    price: int | float
    inventory_slot: int | None
    slot_quantity_before: int | None = None
    if direction == "buy":
        matches = [item for item in snapshot["buy_items"] if item["item_id"] == item_id]
        if len(matches) != 1:
            raise ClientError(
                "shop_item_ambiguous" if matches else "shop_item_missing",
                "请按当前商店列表指定唯一购买物品。",
                {"item_id": item_id},
            )
        item = matches[0]
        price = item["unit_price"]
        if (expect_npc is not None and snapshot["npc_id"] != expect_npc) or (
            expect_unit_price is not None and price != expect_unit_price
        ):
            raise ClientError("shop_quote_changed", "商店或单价与补给交接时不同，未提交购买。")
        raw_price = item["raw_price"]
        if group_capacity is not None and (
            snapshot["busy"] is not False or item["bundle_quantity"] != 1 or raw_price != price
        ):
            raise ClientError("shop_price_unsupported", "无法确认普通商店的整组报价。")
        if price is None or price < 0 or item["bundle_quantity"] > 1 or not isinstance(raw_price, int) or raw_price < 0:
            raise ClientError("shop_price_unsupported", "当前商品涉及未覆盖的折扣、补充或成组交易。")
        if money_before < price * count:
            raise ClientError(
                "insufficient_mesos", "金币不足。", {"available": money_before, "required": price * count}
            )
        target = item["index"]
        inventory_slot = None
    else:
        matching = [
            entry
            for entry in inventory["items"]
            if entry["item_id"] == item_id and (slot is None or entry.get("slot") == slot)
        ]
        if len(matching) != 1:
            raise ClientError(
                "shop_item_ambiguous" if matching else "shop_item_missing",
                "请按当前背包指定唯一物品；同物品多堆时指定库存槽位。",
                {"item_id": item_id, "slot": slot},
            )
        inventory_slot = matching[0].get("slot")
        quantity = matching[0]["quantity"]
        if not isinstance(inventory_slot, int) or not 0 < inventory_slot <= 0x7FFF or not isinstance(quantity, int):
            raise ClientError("inventory_unavailable", "卖出物品的库存槽位或数量不可用。")
        if quantity < count:
            raise ClientError("insufficient_items", "选中库存槽位的数量不足。")
        slot_quantity_before = quantity
        if inventory_type == 1 and count != 1:
            raise ClientError("inventory_unavailable", "装备每次只能卖出一件。")
        price = 0
        raw_price = 0
        target = inventory_slot

    identity = _native_trade_request(
        backend,
        snapshot,
        direction,
        item_id,
        target,
        count,
        raw_price if direction == "buy" else max_proceeds or 0,
        subject_fingerprint,
        dominator_slot,
        dominator_fingerprint,
    )
    native_quote = cast(int, identity["quote"])
    if direction == "buy" and native_quote != price:
        raise ClientError(
            "shop_trade_not_confirmed",
            "原生买入报价与提交前读数不一致；请核对现场，勿重放交易。",
            {
                "trade_result": "unknown",
                "request_id": identity["request_id"],
                "shop_quote": price,
                "native_quote": native_quote,
            },
        )
    if direction == "sell":
        price = native_quote
    units = group_capacity if group_capacity is not None else count
    expected_quantity = quantity_before + (units if direction == "buy" else -units)
    expected_money = money_before + (price * count if direction == "sell" else -price * count)
    deadline = time.monotonic() + 2.0
    while True:
        try:
            state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
            current_character = state["character"]
            if (
                not state["ready"]
                or state["instance_id"] != identity["instance_id"]
                or state["run_id"] != identity["run_id"]
                or state["scene_generation"] != identity["scene_generation"]
                or current_character is None
                or current_character["id"] != identity["character_id"]
            ):
                raise ClientError("shop_trade_identity_changed", "交易提交后实例、场景或角色已变化。")
            inventory = read_inventory(backend, inventory_type)
            wallet = cast(CharacterSnapshot, backend.read("character"))
            if group_capacity is not None:
                after_slots = _group_slots(inventory, wallet, group_identity, item_id)
                if inventory["capacities"]["2"] != slot_limit:
                    raise ClientError("inventory_unavailable", "交易期间消费栏容量改变，不能确认原空槽。")
        except ClientError as error:
            raise ClientError(
                "shop_trade_not_confirmed",
                "提交后观察失败；请核对现场，勿重放交易。",
                {
                    "trade_result": "unknown",
                    "request_id": identity["request_id"],
                    "item_id": item_id,
                    "inventory_slot": inventory_slot,
                    "quantity_before": quantity_before,
                    "mesos_before": money_before,
                    "cause": error.code,
                },
            ) from error
        quantities = [entry["quantity"] for entry in inventory["items"] if entry["item_id"] == item_id]
        if any(quantity is None for quantity in quantities):
            raise ClientError(
                "shop_trade_not_confirmed",
                "提交交易后库存数量未知；请核对现场，勿重放交易。",
                {
                    "trade_result": "unknown",
                    "request_id": identity["request_id"],
                    "item_id": item_id,
                    "inventory_slot": inventory_slot,
                    "quantity_before": quantity_before,
                    "mesos_before": money_before,
                },
            )
        quantity_after = sum(cast(list[int], quantities))
        money_after = wallet["mesos"] if wallet["mesos_checksum_valid"] else None
        slot_quantity_after: int | None = None
        slot_confirmed = direction != "sell"
        if group_capacity is not None:
            added = after_slots.keys() - before_slots.keys()
            inventory_slot = next(iter(added)) if len(added) == 1 else None
            slot_confirmed = (
                inventory_slot is not None
                and before_slots.items() <= after_slots.items()
                and after_slots[inventory_slot] == (item_id, group_capacity)
            )
            if slot_confirmed:
                slot_quantity_after = group_capacity
        elif direction == "sell":
            slot_entries = [entry for entry in inventory["items"] if entry.get("slot") == inventory_slot]
            if not slot_entries:
                slot_quantity_after = 0
            elif (
                len(slot_entries) == 1
                and slot_entries[0]["item_id"] == item_id
                and isinstance(slot_entries[0]["quantity"], int)
            ):
                slot_quantity_after = slot_entries[0]["quantity"]
            slot_confirmed = slot_quantity_after == cast(int, slot_quantity_before) - count
        slot_cleared = direction != "sell" or inventory_type != 1 or slot_quantity_after == 0
        money_confirmed = money_after == expected_money
        postcondition_confirmed = (
            quantity_after == expected_quantity and money_confirmed and slot_confirmed and slot_cleared
        )
        if postcondition_confirmed or time.monotonic() >= deadline:
            break
        time.sleep(0.1)

    details: JsonObject = {
        "direction": direction,
        "item_id": item_id,
        "count": count,
        "shop_quote": price,
        "quote_known_before": True,
        "mesos_before": money_before,
        "mesos_after": money_after,
        "quantity_before": quantity_before,
        "quantity_after": quantity_after,
        "quantity_changed": quantity_after == expected_quantity,
        "actual_total_price": abs(money_after - money_before) if money_after is not None else None,
        "actual_unit_price": abs(money_after - money_before) / count if money_after is not None else None,
        "inventory_slot": inventory_slot,
        "slot_quantity_before": slot_quantity_before,
        "slot_quantity_after": slot_quantity_after,
        "slot_quantity_changed": slot_confirmed,
        "request_id": identity["request_id"],
        "instance_id": identity["instance_id"],
        "run_id": identity["run_id"],
        "scene_generation": identity["scene_generation"],
        "character_id": identity["character_id"],
        "deadline_ms": identity["deadline_ms"],
        "trade_result": "unknown",
        "slot_cleared": slot_cleared,
    }
    if group_capacity is not None:
        details.update(npc_id=expect_npc, capacity=group_capacity, slot=inventory_slot)
    if not postcondition_confirmed:
        raise ClientError(
            "shop_trade_not_confirmed", "交易提交后金币与库存未同时符合预期；请核对现场，勿重放交易。", details
        )
    details["completed"] = True
    details["trade_result"] = True
    return details
