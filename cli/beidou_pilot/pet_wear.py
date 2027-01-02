"""逐件核实原宠实装；换图只放弃旧窗口，未穿目标交回主控重排。"""

import sys
from typing import Literal, cast

from . import pet_offers, ui, window_ui
from .backend import Backend, ClientError, JsonObject
from .bridge import BridgeSnapshot
from .control_lease import require_maintenance
from .engines.inventory import InventorySnapshot
from .engines.ui import UIWindow
from .inventory_ui import double_click_slot, open_inventory
from .ui_workflow import Operation, Workflow

_ABILITIES = tuple(range(1812000, 1812008))
_EQUIPMENT_SLOTS = frozenset(map(str, range(1, 101)))
_PARTY_HP = ["0xb3c82c", "0xb3c7e0", "0xb3c7dc"]


class _Interrupted(Exception):
    """停止投递下一次输入，已经提交的穿戴仍须等到确认。"""


def wear(backend: Backend, *, item_id: int, slot: int, pet_id: int, instance: int) -> JsonObject:
    return _wear(backend, [(item_id, slot)], pet_id, instance)


def _required(item: int) -> tuple[int, ...]:
    # 翼靴、望远镜、天枰、挂件均需磁铁和拣取袋，望远镜还需翼靴。
    if 1812004 <= item <= 1812007:
        return (1812000, 1812001, 1812004) if item == 1812005 else (1812000, 1812001)
    return ()


def wear_manifest(positions: dict[str, int]) -> str | None:
    """按 Lua 预设顺序核对清单。已穿、超出前 24 槽或缺可用前置的物品不再投递。"""
    if not 1 <= len(positions) <= 9 or any(
        not isinstance(key, str)
        or len(key) != 7
        or not key.isascii()
        or not key.isdecimal()
        or type(slot) is not int
        or slot < -100
        or not slot
        for key, slot in positions.items()
    ):
        return None
    if len(set(positions.values())) != len(positions):
        return None
    gear = {int(key): slot for key, slot in positions.items()}
    outfits = gear.keys() - _ABILITIES
    if len(outfits) > 1 or any(item // 1000 != 1802 for item in outfits):
        return None
    entries = []
    for item in (*_ABILITIES, *outfits):
        if not 1 <= gear.get(item, 0) <= 24:
            continue
        if all(code in gear and gear[code] <= 24 for code in _required(item)):
            entries.append(f"{item}:{gear[item]};")
    return "".join(entries)


def wear_set(
    backend: Backend, *, manifest: str, pet_id: int, instance: int, origin: tuple[int, int, int]
) -> JsonObject:
    rows = []
    if isinstance(manifest, str) and len(manifest) <= 9 * len("1812000:24;") and manifest.endswith(";"):
        for entry in manifest[:-1].split(";"):
            code, _, number = entry.partition(":")
            if not (code.isdecimal() and number.isdecimal()):
                break
            rows.append((int(code), int(number)))
    items = [item for item, _ in rows]
    outfits = [item for item in items if item // 1000 == 1802]
    if (
        not 1 <= len(rows) <= 9
        or len(outfits) > 1
        or items != [item for item in _ABILITIES if item in items] + outfits
        or manifest != "".join(f"{item}:{slot};" for item, slot in rows)
        or len({slot for _, slot in rows}) != len(rows)
        or not isinstance(origin, tuple)
        or len(origin) != 3
        or any(type(v) is not int for v in origin)
        or origin[2] <= 0
    ):
        raise ClientError("pet_wear_rejected", "未确认待穿装备顺序或原站位。", {"cause": "invalid_target"})
    return _wear(backend, rows, pet_id, instance, manifest, origin)


def _wear(
    backend: Backend,
    rows: list[tuple[int, int]],
    pet_id: int,
    instance: int,
    manifest: str | None = None,
    origin: tuple[int, int, int] | None = None,
) -> JsonObject:
    attempted = False
    try:
        require_maintenance()
        if (
            any((item // 10000 != 180 and item not in _ABILITIES) or not 1 <= slot <= 24 for item, slot in rows)
            or type(pet_id) is not int
            or pet_id // 10000 != 500
            or type(instance) is not int
            or not 0 < instance <= 0xFFFFFFFF
        ):
            raise ClientError("invalid_target", "只接受普通背包前 24 槽中的宠物配饰或已支持的宠物装备。")
        browser = pet_offers._Browser(backend)
        start, cid = browser.source, browser.cid
        scene = start["scene_generation"]
        scene_changed = False
        interrupted = False
        last_hp = origin[2] if origin else 0
        targets = {item for item, _ in rows}
        cleanup_error = None
        party_size = 0

        def monitor(state: BridgeSnapshot) -> None:
            nonlocal interrupted, last_hp, party_size, scene_changed
            actor = state["character"]
            party = actor.get("party") if actor else None
            members = party.get("member_ids", []) if party and party.get("status") == "joined" else []
            party_size = len(members) if isinstance(members, list) and cid in members else 0
            if not origin:
                return
            scene_changed = (
                state["scene_generation"] != scene or state["map_id"] != start["map_id"] or not state["ready"]
            )
            if not actor or type(actor.get("hp")) is not int or actor["hp"] <= 0:
                interrupted = True
                return
            if actor["hp"] < last_hp:
                interrupted = True
            last_hp = actor["hp"]

        monitor(start)

        def check() -> None:
            monitor(browser.check(field=True))

        def verify(data: JsonObject) -> None:
            client = data.get("client")
            if (
                not isinstance(client, dict)
                or client.get("run_id") != start["run_id"]
                or data.get("instance_id") != start["instance_id"]
                or data.get("unavailable") != []
            ):
                raise ClientError("observation_changed", "穿戴观察不可用或不属于当前场景。")
            if data.get("scene_generation") != scene:
                raise ClientError("pet_scene_changed" if manifest else "observation_changed", "背包场景已变化。")

        def observe() -> tuple[set[int], int]:
            # 结果只认原宠的实时穿戴。背包、焦点和窗口只在需要投递下一次输入时检查。
            nonlocal worn
            state = browser._snapshot()
            monitor(state)
            character = backend.read("character")
            care = character.get("pet_care")
            client = character.get("client")
            if (
                any(state[key] != start[key] for key in ("instance_id", "run_id", "pid"))
                or (state["character"] and state["character"]["id"] != cid)
                or character.get("character_id") != cid
                or character.get("instance_id") != start["instance_id"]
                or not isinstance(client, dict)
                or client.get("run_id") != start["run_id"]
                or not isinstance(care, dict)
                or care.get("character_id") != cid
                or type(care.get("generation")) is not int
                or care["generation"] <= 0
                or care.get("active_count") != 1
                or not isinstance(care.get("pets"), list)
                or not isinstance(care.get("equipment"), dict)
            ):
                raise ClientError("pet_unavailable", "未确认宠物装备和唯一出战宠物。")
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
            worn = {
                item
                for key, item in care["equipment"].items()
                if key in _EQUIPMENT_SLOTS and type(item) is int and item // 10000 in (180, 181)
            }
            if scene_changed:
                raise _Interrupted
            pet_slot = active[0].get("slot") if care.get("inventory_complete") is True else None
            return worn, pet_slot if type(pet_slot) is int else 0

        def locate(item_id: int, slot: int, pet_slot: int) -> int:
            bag = backend.read("inventory", "--type", "1", "--type", "5", "--equipped")
            verify(bag)
            inventory = cast(InventorySnapshot, bag)
            items = inventory["items"]
            if (
                bag.get("native_values_valid") is not True
                or pet_slot <= 0
                or (manifest and (pet_slot > 24 or sum(i["item_id"] // 10000 == 500 for i in items) != 1))
                or [i["item_id"] for i in items if i["inventory_type"] == 5 and i["slot"] == pet_slot] != [pet_id]
            ):
                raise ClientError("cash_slot_changed", "现金栏未确认原宠物。")
            if any(i["item_id"] == item_id for i in inventory["equipped"]):
                raise ClientError("equipment_changed", "装备栏与原宠实时穿戴不符。")
            gear = [i for i in items if i["inventory_type"] == 1]
            if manifest:
                slot = min((i["slot"] for i in gear if i["item_id"] == item_id and 1 <= i["slot"] <= 24), default=0)
            entries = [i for i in gear if i["slot"] == slot]
            if not slot or not entries or entries[0]["item_id"] != item_id:
                raise ClientError("equipment_missing", "装备栏没有待穿物品。")
            if len(entries) != 1 or entries[0]["quantity"] != 1 or not entries[0].get("equipment"):
                raise ClientError("equipment_changed", "无法确认待穿装备。")
            return slot

        def screen(bag_ref: str | None = None, focus_mode: Literal["observe", "bag"] | None = None) -> UIWindow | None:
            state = ui.read_ui(backend)
            verify(cast(JsonObject, state))
            # 原版场景、小地图、提示条、鼠标和副本倒计时不是交互框。
            ambient = {"0xb3f13c", "0xb37bbc", "0xb3ba80", "0xafc960", "0xb3aa74", "0xb39d28", "0xaf466c"}
            spec = ui.WINDOWS["inventory"]
            windows = state["windows"]
            if manifest and windows and windows[-1]["vtables"][0] == spec.vtable:
                # 已在顶层的背包不会被下层窗口遮挡。重新激活后仍按实际焦点投递。
                windows = windows[-1:]
            else:
                windows = [w for w in windows if w["vtables"][0] not in ambient]
            # 队伍血条宽度可变，原版每人一行 17 像素。只排除这一种无按钮、未聚焦的显示层；
            # 背包仍须在真实窗口序列最上方，不能隔着血条或其他面板双击。
            focus = state["dialog"]["focused_window"]
            bars = [w for w in windows if w["vtables"] == _PARTY_HP]
            if len(bars) == 1 and 1 <= party_size <= 6:
                bar = bars[0]
                if (
                    bar["height"] == 5 + 17 * party_size
                    and bar["width"] > 0
                    and bar["buttons"] == []
                    and bar["root_rect"]
                    and not (focus and focus["vtables"] == _PARTY_HP)
                ):
                    windows.remove(bar)
            if not windows and bag_ref is None:
                return None
            if manifest and bag_ref is None and len(windows) == 1:
                bag_ref = windows[0].get("instance_ref")
            if (
                len(windows) != 1
                or windows[0]["vtables"][0] != spec.vtable
                or not bag_ref
                or windows[0].get("instance_ref") != bag_ref
                or (windows[0]["width"], windows[0]["height"]) != (spec.width, spec.height)
                or not windows[0]["root_rect"]
                or (original_rect is not None and windows[0]["root_rect"] != original_rect)
            ):
                raise ClientError("window_changed", "存在其他窗口或本次背包已变化。")
            win = windows[0]
            if focus_mode:
                handler = state["dialog"].get("keyboard_handler")
                if (
                    attempted
                    and focus_mode != "bag"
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
                    or any(focus.get(k) != win[k] for k in ("address", "vtables", "root_rect"))
                ):
                    raise ClientError("inventory_focus_changed", "原背包未取得焦点。")
            return win

        def before_input() -> None:
            check()
            if interrupted:
                raise _Interrupted

        def equip_piece(item_id: int, requested_slot: int) -> Operation[tuple[set[int], int]]:
            def click(state: tuple[set[int], int]) -> None:
                nonlocal attempted
                if manifest and not state[0].issuperset(_required(item_id)):
                    raise ClientError("equipment_changed", "缺少待穿物品的前置装备。")
                screen(bag_ref, "observe")
                flow.ensure(bag.activate(), wait=0.2)
                slot = locate(item_id, requested_slot, state[1])
                win = screen(bag_ref, "bag")
                assert win is not None and win["root_rect"]
                view = win["inventory"]
                if (
                    manifest
                    and view
                    and view["selected_type"] == 1
                    and not view["expanded"]
                    and slot < view["first_slot"]
                ):
                    flow.once("inventory_scroll", bag.point_to_grid)
                    flow.ensure(bag.reveal_slot(slot), wait=0.2)
                    slot = locate(item_id, requested_slot, state[1])
                    win = screen(bag_ref, "bag")
                    assert win is not None and win["root_rect"]
                    view = win["inventory"]
                if (
                    not view
                    or view["selected_type"] != 1
                    or view["expanded"] is not False
                    or not 1 <= view["first_slot"] <= slot
                ):
                    raise ClientError("equipment_not_visible", "原装备槽不可见。")
                before_input()
                attempted = True
                try:
                    double_click_slot(backend, win["root_rect"], slot - view["first_slot"])
                except ClientError as error:
                    if error.code == "win32_input_not_confirmed" or item_id not in observe()[0]:
                        raise

            return Operation(
                "pet_wear",
                observe,
                lambda state: item_id in state[0],
                click,
                ("equipment_pending", "未确认原宠已穿上目标装备。"),
            )

        def result() -> JsonObject:
            report: JsonObject = dict(character_id=cid, pet_id=pet_id, instance=instance)
            if manifest:
                completed = len(targets & worn)
                report.update(
                    status="equipped" if completed == len(rows) else "interrupted",
                    manifest=manifest,
                    completed=completed,
                )
                if len(worn) < 9:
                    report["set_complete"] = False
            else:
                report.update(status="equipped", item_id=rows[0][0], slot=rows[0][1])
            if cleanup_error:
                report["cleanup_error"] = cleanup_error
            return report

        original_rect = None
        worn, pet_slot = observe()
        pending = [(item, slot) for item, slot in rows if item not in worn]
        if interrupted or not pending:
            return result()
        if manifest and any(not (worn | targets).issuperset(_required(item)) for item, _ in pending):
            raise ClientError("equipment_changed", "缺少待穿物品的前置装备。")
        locate(*pending[0], pet_slot)
        flow = Workflow({}, before_input)
        before_input()
        if screen() is None:
            flow.ensure(window_ui.focus_game(backend))
            screen()
        opening = flow.ensure(open_inventory(backend), wait=0.25)
        if not opening.attempts and not manifest:
            raise ClientError("window_changed", "已有背包，未接管外部窗口。")
        bag = opening.state
        assert bag is not None
        bag_ref = bag.ref
        try:
            screen(bag_ref)
            flow.ensure(bag.activate(), wait=0.2)
            flow.ensure(bag.select_tab(1), wait=0.25)
            # 初次激活、切页时背包可能吸附移位。连续两次一致后锁定，之后绝不跟随窗口移动。
            previous = None

            def stable_rect():
                nonlocal previous
                before_input()
                current = screen(bag_ref, "bag")
                assert current and current["root_rect"]
                if previous == current["root_rect"]:
                    return previous
                previous = current["root_rect"].copy()
                return None

            original_rect = flow.wait_for(
                "pet_inventory_stable",
                stable_rect,
                bool,
                wait=0.4,
                interval=0.1,
                failure=("window_changed", "背包位置尚未稳定，未双击装备。"),
            )
            for item_id, slot in pending:
                if interrupted:
                    break
                # 单件未达不阻断独立装备。清单只交还实穿进度，下一轮由 Lua 按实物重新安排。
                if manifest and not worn.issuperset(_required(item_id)):
                    continue
                try:
                    flow.ensure(equip_piece(item_id, slot), wait=3)
                except ClientError as error:
                    if not manifest or error.code != "equipment_pending":
                        raise
                    observe()
        except ClientError as error:
            if manifest and error.code in ("pet_scene_changed", "inventory_focus_changed", "window_changed"):
                # 旧引用可能在激活、切页或下次输入检查时失效；交回前仍以原宠最新实穿为准。
                observe()
            raise
        finally:
            # 批穿可借用已开的普通背包，只收起本次打开且仍在原场景的窗口。
            if opening.attempts and not scene_changed:
                primary = sys.exception()
                try:
                    cleanup = Workflow(flow.result, check)
                    check()
                    screen(bag_ref, "observe" if attempted else None)
                    cleanup.ensure(window_ui.focus_game(backend))
                    screen(bag_ref, "observe" if attempted else None)
                    cleanup.ensure(bag.close(), wait=0.25)
                    screen()
                except ClientError as error:
                    if isinstance(primary, ClientError):
                        primary.details["cleanup_error"] = error.code
                    else:
                        cleanup_error = error.code
        return result()
    except _Interrupted:
        return result()
    except ClientError as error:
        if manifest and error.code == "pet_scene_changed":
            return result()
        details: JsonObject = {"cause": error.code}
        for key in ("workflow", "cleanup_error"):
            if key in error.details:
                details[key] = error.details[key]
        if attempted:
            raise ClientError("pet_wear_unconfirmed", "宠物装备结果未确认，不得重放。", details) from error
        raise ClientError("pet_wear_rejected", error.message, details) from error
