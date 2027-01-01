"""独占一次原版背包，逐件核实同一宠物的实时装备；遇险只结算已发出的双击。"""

import sys
from typing import Literal, cast

from . import pet, pet_offers, ui, window_ui
from .backend import Backend, ClientError, JsonObject
from .bridge import BridgeSnapshot
from .control_lease import require_maintenance
from .engines.inventory import InventorySnapshot
from .engines.ui import UIWindow
from .inventory_ui import double_click_slot, open_inventory
from .ui_workflow import Operation, Workflow

_ABILITIES = tuple(range(1812000, 1812008))
_PARTY_HP = ["0xb3c82c", "0xb3c7e0", "0xb3c7dc"]


class _Interrupted(Exception):
    """停止投递下一次输入，已经提交的穿戴仍须等到确认。"""


def wear(backend: Backend, *, item_id: int, slot: int, pet_id: int, instance: int) -> JsonObject:
    return _wear(backend, [(item_id, slot)], pet_id, instance)


def wear_manifest(positions: dict[str, int]) -> str | None:
    """按 Lua 原预设顺序复核可穿实物。缺前置的留在原槽；同槽冲突或穿戴事实矛盾则拒绝。"""
    if not 1 <= len(positions) <= 9 or any(
        not isinstance(key, str)
        or len(key) != 7
        or not key.isascii()
        or not key.isdecimal()
        or type(slot) is not int
        or not -100 <= slot <= 24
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
        if item not in gear:
            continue
        slot = gear[item]
        # 翼靴、望远镜、天枰、挂件均需磁铁和拣取袋，望远镜还需翼靴。
        if 1812004 <= item <= 1812007:
            required = (1812000, 1812001, 1812004) if item == 1812005 else (1812000, 1812001)
            if slot < 0 and any(gear.get(code, 0) >= 0 for code in required):
                return None
            if any(code not in gear for code in required):
                continue
        if slot > 0:
            entries.append(f"{item}:{slot};")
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
    if (
        not 1 <= len(rows) <= 9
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
        interrupted = False
        last_hp = origin[2] if origin else 0
        completed = 0
        by_slot = {slot: item for item, slot in rows}
        party_size = 0

        def monitor(state: BridgeSnapshot) -> None:
            nonlocal interrupted, last_hp, party_size
            actor = state["character"]
            party = actor.get("party") if actor else None
            members = party.get("member_ids", []) if party and party.get("status") == "joined" else []
            party_size = len(members) if isinstance(members, list) and cid in members else 0
            if not origin:
                return
            position = state.get("position")
            if (
                not actor
                or not position
                or type(actor.get("hp")) is not int
                or actor["hp"] <= 0
                or type(actor.get("on_ground")) is not bool
                or any(type(position.get(k)) not in (int, float) for k in ("x", "y"))
            ):
                raise ClientError("pet_scene_changed", "无法核实生命和位置。")
            if actor["hp"] < last_hp or not actor["on_ground"] or (position.get("x"), position.get("y")) != origin[:2]:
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
                or data.get("scene_generation") != scene
                or data.get("unavailable") != []
            ):
                raise ClientError("observation_changed", "穿戴观察不可用或不属于当前场景。")

        def observe(*, initial: bool = False) -> tuple[int, int, dict[str, int], dict[int, str]]:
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
                or care["generation"] <= 0
                or care.get("active_count") != 1
                or not isinstance(care.get("pets"), list)
                or not isinstance(care.get("equipment"), dict)
            ):
                raise ClientError("pet_unavailable", "未确认完整背包、宠物装备和唯一出战宠物。")
            worn = care["equipment"]
            if any(
                not isinstance(key, str)
                or not key.isdecimal()
                or len(key) > 3
                or str(int(key)) != key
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
                or (manifest and len(pets) != 1)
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
                or (manifest and (pet_slot > 24 or sum(i["item_id"] // 10000 == 500 for i in items) != 1))
                or [i["item_id"] for i in items if i["inventory_type"] == 5 and i["slot"] == pet_slot] != [pet_id]
            ):
                raise ClientError("cash_slot_changed", "现金栏未确认原宠物。")
            if not attempted and (
                set(by_slot.values()).intersection(worn.values())
                or any(i["item_id"] in by_slot.values() for i in inventory["equipped"])
            ):
                raise ClientError("already_worn", "已有相同宠物装备，未操作。")
            refs = {}
            for entry in items:
                slot, item = entry["slot"], entry["item_id"]
                if entry["inventory_type"] != 1 or (
                    slot not in by_slot
                    and item not in by_slot.values()
                    and not (manifest and item // 10000 in (180, 181))
                ):
                    continue
                equipment = entry.get("equipment")
                if initial and manifest and slot not in by_slot:
                    # 前置不足的实物也须核对原槽和引用，但不允许双击。
                    by_slot[slot] = item
                if (
                    slot in refs
                    or by_slot.get(slot) != item
                    or entry["quantity"] != 1
                    or not equipment
                    or not isinstance(equipment.get("object_ref"), str)
                    or not equipment["object_ref"]
                    or equipment["object_ref"] in refs.values()
                ):
                    raise ClientError("equipment_changed", "装备栏原槽或物品引用不唯一。")
                refs[slot] = equipment["object_ref"]
            return care["generation"], pet_slot, worn.copy(), refs

        def screen(bag_ref: str | None = None, focus_mode: Literal["observe", "bag"] | None = None) -> UIWindow | None:
            state = ui.read_ui(backend)
            verify(cast(JsonObject, state))
            # 除常驻场景外，原版还有小地图、提示条和鼠标层；它们不是交互框。
            # 穿戴前必须由背包接收双击；穿戴后客户端可主动把键盘焦点交回场景。
            ambient = {"0xb3f13c", "0xb37bbc", "0xb3ba80", "0xafc960", "0xb3aa74", "0xb39d28"}
            windows = [w for w in state["windows"] if w["vtables"][0] not in ambient]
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
            spec = ui.WINDOWS["inventory"]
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

        def equip_piece(item_id: int, slot: int) -> Operation[tuple[dict[str, int], dict[int, str]]]:
            remaining = refs.copy()
            del remaining[slot]
            sent = False

            def receipt() -> tuple[dict[str, int], dict[int, str]]:
                if sent:
                    screen(bag_ref, "observe")
                epoch, current_slot, refreshed, current_refs = observe()
                if (
                    epoch != generation
                    or current_slot != pet_slot
                    or current_refs not in (refs, remaining)
                    or not worn.items() <= refreshed.items()
                    or (not sent and (current_refs != refs or refreshed != worn))
                ):
                    raise ClientError("equipment_changed", "原装备、宠物或现金槽已变化。")
                return refreshed, current_refs

            def click(_) -> None:
                nonlocal attempted, sent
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
                attempted = sent = True
                double_click_slot(backend, win["root_rect"], slot - view["first_slot"])

            # 背包和穿戴槽可能先后更新，必须同时看到原槽清空、全部旧件保留且只多出本件。
            return Operation(
                "pet_wear",
                receipt,
                lambda state: state[1] == remaining and len(state[0]) == len(worn) + 1 and item_id in state[0].values(),
                click,
                ("equipment_pending", "未确认原槽清空、保留全部旧件并新增目标装备。"),
            )

        def result() -> JsonObject:
            report: JsonObject = dict(character_id=cid, pet_id=pet_id, instance=instance)
            if manifest:
                report.update(
                    status="equipped" if completed == len(rows) else "interrupted",
                    manifest=manifest,
                    completed=completed,
                )
                if len(worn) < 9:
                    report["set_complete"] = False
            else:
                report.update(status="equipped", item_id=rows[0][0], slot=rows[0][1])
            return report

        original_rect = None
        generation, pet_slot, worn, refs = observe(initial=True)
        if refs.keys() != by_slot.keys():
            raise ClientError("equipment_missing", "装备栏没有原物品。")
        if manifest:
            positions = {str(item): -int(slot) for slot, item in worn.items()}
            positions.update({str(item): slot for slot, item in by_slot.items()})
            if len(positions) != len(worn) + len(by_slot) or wear_manifest(positions) != manifest:
                raise ClientError("equipment_changed", "已穿装备、前置条件或背包实物与待穿清单不符。")
        flow = Workflow({}, before_input)
        screen()
        before_input()
        flow.ensure(window_ui.focus_game(backend))
        screen()
        opening = flow.ensure(open_inventory(backend), wait=0.25)
        if not opening.attempts:
            raise ClientError("window_changed", "已有背包，未接管外部窗口。")
        bag = opening.state
        opened = pet._window(backend, pet._BAG)
        if not bag or not opened or not opened["root_rect"] or opened["instance_ref"] != bag.ref:
            raise ClientError("inventory_missing", "未确认本次打开的背包。")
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
            for item_id, slot in rows:
                if interrupted:
                    break
                # 上件穿戴后仅允许原版场景接回焦点，再激活同一个背包，不重开或切页。
                screen(bag_ref, "observe")
                flow.ensure(bag.activate(), wait=0.2)
                piece = equip_piece(item_id, slot)
                try:
                    worn, refs = flow.ensure(piece, wait=3).state
                except ClientError as error:
                    if error.code != "equipment_pending" or not manifest or interrupted:
                        raise
                    # 原版有时没有穿上本件。重新核对整套：若已穿前缀、余下所有原件和
                    # 所有槽位均未变化，就只交回实际进度，由主控决定是否续穿；绝不在此补点。
                    current = piece.observe()
                    if current == (worn, refs) and not interrupted:
                        break
                    if not piece.reached(current):
                        raise
                    worn, refs = current
                completed += 1
        finally:
            # 受击时仍只收本次背包。若已发双击，只允许焦点在原背包或回到原版场景。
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
                if not isinstance(primary, ClientError):
                    raise
                primary.details["cleanup_error"] = error.code
        check()
        return result()
    except _Interrupted:
        return result()
    except ClientError as error:
        details: JsonObject = {"cause": error.code}
        for key in ("workflow", "cleanup_error"):
            if key in error.details:
                details[key] = error.details[key]
        if attempted:
            raise ClientError("pet_wear_unconfirmed", "宠物装备结果未确认，不得重放。", details) from error
        raise ClientError("pet_wear_rejected", error.message, details) from error
