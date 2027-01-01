"""GUI 背包点击换装，并核对已装备负槽位。"""

from typing import Literal, cast

from . import ui, window_ui
from .backend import Backend, ClientError, JsonObject
from .catalog import Catalog
from .engines.inventory import InventorySnapshot
from .inventory_ui import InventoryWindow, open_inventory
from .ui_workflow import Operation, Workflow


def read_inventory(backend: Backend, inventory_type: int, *, equipped: bool = False) -> InventorySnapshot:
    arguments = ["--type", str(inventory_type)]
    if equipped:
        arguments.append("--equipped")
    snapshot = cast(InventorySnapshot, backend.read("inventory", *arguments))
    if snapshot["native_values_valid"] is not True or snapshot["unavailable"]:
        raise ClientError("inventory_unavailable", "当前背包读数不可用。", {"unavailable": snapshot["unavailable"]})
    return snapshot


def prepare_slot(flow: Workflow, backend: Backend, tab: Literal[1, 2], slot: int) -> InventoryWindow:
    """换装和绑定共用的定位流程，到目标格可见为止。"""
    opening = open_inventory(backend, win32=True)
    if opening.observe() is None:
        flow.ensure(window_ui.focus_game(backend), wait=0.3)
    bag = flow.ensure(opening, wait=0.5).state
    assert bag is not None
    flow.ensure(bag.activate(), attempts=2, wait=0.2)
    page = flow.ensure(bag.select_tab(tab), attempts=2, wait=0.3)
    reveal = bag.reveal_slot(slot)
    if not reveal.reached(page.state):
        flow.once("inventory_scroll", bag.point_to_grid)
        flow.ensure(reveal, attempts=2, wait=0.2)
    return bag


def _worn_slot(snapshot: InventorySnapshot, item_id: int) -> int | None:
    return next((item["slot"] for item in snapshot["equipped"] if item["item_id"] == item_id), None)


def _equip_item(bag: InventoryWindow, item_id: int, slot: int, reference: str) -> Operation[InventorySnapshot]:
    def double_click(state: InventorySnapshot) -> None:
        source = next((item for item in state["items"] if item["slot"] == slot), None)
        if not source or source["item_id"] != item_id or source.get("equipment", {}).get("object_ref") != reference:
            raise ClientError("inventory_changed", "装备来源已变化，未执行换装。")
        bag.double_click(1, slot, win32=True)

    return Operation(
        "equip_item",
        lambda: read_inventory(bag.backend, 1, equipped=True),
        lambda state: _worn_slot(state, item_id) is not None,
        double_click,
        ("equip_not_confirmed", "双击后未在已装备负槽位确认该物品。"),
    )


def equip(backend: Backend, item_id: int) -> JsonObject:
    before = read_inventory(backend, 1, equipped=True)
    wearing = _worn_slot(before, item_id)
    if wearing is not None:
        return {"item_id": item_id, "equipped": True, "changed": False, "slot": wearing}
    item = next((item for item in before["items"] if item["item_id"] == item_id), None)
    if item is None:
        raise ClientError("item_missing", "装备背包中没有该物品。", {"item_id": item_id})
    slot = item["slot"]
    properties = item.get("equipment")
    if properties is None or not (reference := properties.get("object_ref")):
        raise ClientError("equipment_metadata_unavailable", "当前装备对象引用不可用，未执行换装。")
    if properties.get("ordinary") is not True:
        raise ClientError("unsupported_capability", "当前只支持已核实的普通装备。")
    if not properties.get("body_slots"):
        raise ClientError("equipment_slot_requirement", "本端未提供当前角色可确认的兼容身上槽位。")

    flow = Workflow({}, lambda: window_ui.check_dialog(ui.read_ui(backend)))
    bag = prepare_slot(flow, backend, 1, slot)
    try:
        outcome = flow.ensure(_equip_item(bag, item_id, slot, reference), wait=1.2)
    except ClientError as error:
        if error.code == "equip_not_confirmed":
            error.details.update(
                item_id=item_id, bag_slot=slot, requirements=Catalog(backend.root).equipment_requirements(item_id)
            )
        raise
    result: JsonObject = {
        "item_id": item_id,
        "equipped": True,
        "changed": bool(outcome.attempts),
        "slot": _worn_slot(outcome.state, item_id),
    }
    if outcome.attempts:
        result["bag_slot"] = slot
    return result
