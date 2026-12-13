"""宠物单件或整套交付。调用方持有 control；不替换报价，不重放购买或取出。"""

from . import cashshop as shop, pet_offers
from .backend import Backend, ClientError, JsonObject


def _instance(row: JsonObject) -> str:
    value = row.get("instance")
    if not isinstance(value, str) or not value.isascii() or not value.isdecimal() or value.startswith("0"):
        raise ClientError("pet_instance_unknown", "无法确认物品实例。")
    return value


def _field(
    browser: pet_offers._Browser, item_id: int, pet_id: int, *, returned: bool, full_set: bool
) -> tuple[dict[tuple[int, int], int], str | None, int, set[tuple[int, int]]]:
    scene = browser.check(field=True, returned=returned)["scene_generation"]
    actor = browser.backend.read("character")
    bag = browser.backend.read("inventory", "--type", "1", "--type", "5", "--equipped")
    if browser.check(field=True, returned=returned)["scene_generation"] != scene:
        raise ClientError("pet_scene_changed", "读取背包期间场景已变化。")
    for report in (actor, bag):
        client = report.get("client")
        if (
            report.get("native_values_valid") is not True
            or report.get("unavailable") != []
            or report.get("scene_generation") != scene
            or report.get("instance_id") != browser.source["instance_id"]
            or not isinstance(client, dict)
            or client.get("run_id") != browser.source["run_id"]
        ):
            raise ClientError("observation_changed", "角色或背包读数不完整，或不属于当前场景。")
    care = actor.get("pet_care")
    if (
        actor.get("character_id") != browser.cid
        or actor.get("action_idle") is not True
        or not isinstance(care, dict)
        or care.get("character_id") != browser.cid
        or care.get("inventory_complete") is not True
        or type(care.get("generation")) is not int
        or not isinstance(care.get("pets"), list)
        or not isinstance(care.get("equipment"), dict)
    ):
        raise ClientError("pet_inventory_unknown", "未确认原角色的宠物与装备。")
    items, worn, caps = bag.get("items"), bag.get("equipped"), bag.get("capacities")
    if (
        bag.get("checksums_valid") is not True
        or not isinstance(items, list)
        or not isinstance(worn, list)
        or not isinstance(caps, dict)
        or any(type(caps.get(k)) is not int or caps[k] <= 0 for k in ("1", "5"))
    ):
        raise ClientError("inventory_unavailable", "无法核对装备栏和现金栏。")
    slots: dict[tuple[int, int], int] = {}
    for rows, equipped in ((items, False), (worn, True)):
        for row in rows:
            if not isinstance(row, dict):
                raise ClientError("inventory_unavailable", "背包物品记录不完整。")
            kind, slot, code = row.get("inventory_type"), row.get("slot"), row.get("item_id")
            if (
                type(kind) is not int
                or kind not in (1, 5)
                or type(slot) is not int
                or (slot >= 0 if equipped else not 1 <= slot <= caps[str(kind)])
                or (kind, slot) in slots
                or type(code) is not int
                or code <= 0
            ):
                raise ClientError("inventory_unavailable", "无法确认物品身份或唯一槽位。")
            slots[kind, slot] = code

    pets = care["pets"]
    cash = [(k, s, code) for (k, s), code in slots.items() if code // 10000 == 500]
    equipment = care["equipment"]
    instance = None
    if not returned and item_id == pet_id:
        if (
            cash
            or pets
            or type(care.get("active_count")) is not int
            or care["active_count"] != 0
            or equipment
            or any(i // 10000 in (180, 181) for i in slots.values())
        ):
            raise ClientError("pet_items_present", "已有宠物或宠物装备，未执行首购。")
    else:
        if (
            len(pets) != 1
            or not isinstance(pets[0], dict)
            or pets[0].get("item_id") != pet_id
            or type(pets[0].get("slot")) is not int
            or cash != [(5, pets[0]["slot"], pet_id)]
            or cash[0][1] <= 0
        ):
            raise ClientError("pet_changed", "未核对到现金栏中的唯一目标宠物。")
        instance = _instance(pets[0])
    free = set()
    if full_set:
        if returned and equipment:
            raise ClientError("equipment_changed", "商城交付期间宠物装备发生变化。")
        if not returned:
            for kind, needed in ((1, 9), (5, 1)):
                available = {(kind, s) for s in range(1, min(caps[str(kind)], 24) + 1)} - slots.keys()
                if len(available) < needed:
                    raise ClientError("inventory_full", "前 24 格没有足够空位接收整套商品。")
                free.update(available)
    elif not returned:
        if item_id in slots.values() or item_id in equipment.values():
            raise ClientError("pet_item_present", "已持有所购商品。")
        kind = 5 if item_id == pet_id else 1
        if not any((kind, s) not in slots for s in range(1, caps[str(kind)] + 1)):
            raise ClientError("inventory_full", "目标背包栏位已满。")
    return slots, instance, care["generation"], free


def checkout(backend: Backend, *, item_id: int, sn: int, price: int, credit: int, pet_id: int) -> JsonObject:
    return _checkout(backend, pet_id, [(item_id, sn, price)], credit, full_set=False)


def checkout_set(backend: Backend, *, manifest: str) -> JsonObject:
    """调用方已核对 Lua 目录来源；整套首次均为零价，领福利后必须带回全部原价。"""
    parts = manifest.split(";") if isinstance(manifest, str) else []
    rows = []
    for entry in parts[:-1]:
        fields = entry.split(":")
        if len(fields) != 3 or any(not f.isascii() or not f.isdecimal() or len(f) > 10 for f in fields):
            break
        item_id, sn, price = map(int, fields)
        if entry != f"{item_id}:{sn}:{price}":
            break
        rows.append((item_id, sn, price))
    if (
        len(parts) != 11
        or parts[-1]
        or len(rows) != 10
        or rows[0][0] // 1000 != 5000
        or rows[0][0] in (5000028, 5000047)
        or [item for item, _, _ in rows[1:9]] != list(range(1812000, 1812008))
        or rows[-1][0] // 1000 != 1802
        or any(sn // 100000 != (600 if i == 0 else 601) for i, (_, sn, _) in enumerate(rows))
        or len({sn for _, sn, _ in rows}) != 10
        or any(bool(price) != bool(rows[0][2]) for _, _, price in rows)
    ):
        raise ClientError("pet_purchase_rejected", "未确认唯一整套宠物清单。", {"cause": "invalid_target"})
    return _checkout(backend, rows[0][0], rows, 0, full_set=True)


def _quote_set(browser: pet_offers._Browser, rows: list[tuple[int, int, int]]) -> list[tuple[int, int, int]]:
    quote = pet_offers._quote(browser)
    if quote["status"] == "stored_in_locker":
        return []
    prices = []
    for item_id, sn, price in rows:
        offer = quote["offers"].get(str(item_id)) or quote.get("ambiguous_offers", {}).get(str(sn))
        if not offer or offer["item_id"] != item_id or offer["sn"] != sn or (price and price != offer["price"]):
            raise ClientError("quote_changed", "整套商品、SN 或原报价与完整商品页不符。")
        prices.append((item_id, sn, offer["price"]))
    return prices


def _checkout(
    backend: Backend, pet_id: int, rows: list[tuple[int, int, int]], credit: int, *, full_set: bool
) -> JsonObject:
    attempted = False  # 首次点击确认后始终为真，即使随后在下一件确认前失败。
    pending = False  # 仅当前一笔可能已下单但尚未确认取出时禁止自动离店。
    entered = False
    on_map = False
    try:
        browser = pet_offers._Browser(backend)
        browser.check(field=True)
        on_map = True
        first, sn, price = rows[0]
        if not full_set and (
            any(type(v) is not int for v in (first, sn, price, credit, pet_id))
            or pet_id // 10000 != 500
            or pet_id in (5000028, 5000047)
            or not (first == pet_id or first // 10000 == 180 or 1812000 <= first <= 1812007)
            or sn // 100000 != (600 if first == pet_id else 601)
            or not 0 < price <= credit
        ):
            raise ClientError("invalid_target", "仅允许购买报价有效的宠物单品。")
        before, original_pet, generation, free = _field(browser, first, pet_id, returned=False, full_set=full_set)
        on_map = False
        opened = shop.open_shop(backend)
        if opened["already_open"]:
            raise ClientError("cashshop_already_open", "不能接管已打开的商城。")
        entered = True
        # 切入商城后商品页可能先出现，桥还没发布离开地图后的第一帧。此时未选品、未输入，
        # 等新场景就绪再绑定当前商品页，不跨场景复用 open 的首帧。
        initial = opened["cashshop"]
        deadline = shop.time.monotonic() + 5
        while True:
            current = browser.check()
            if (
                current["scene_generation"] > browser.source["scene_generation"]
                and current["scene_generation"] == initial.get("scene_generation")
                and current.get("ready") is False
            ):
                break
            if shop.time.monotonic() >= deadline:
                raise ClientError("shop_not_ready", "未确认原角色已切换到商城，未选择商品。")
            shop.time.sleep(0.1)
            initial = shop._observe_retry(backend)
        initial = shop._observe_retry(backend)
        locker = initial.get("locker")
        if (
            not isinstance(locker, dict)
            or type(locker.get("generation")) is not int
            or locker["generation"] <= generation
        ):
            raise ClientError("locker_unavailable", "未确认本次商城保管箱。")
        receipts = []
        expected = before.copy()

        def check_shop(state: JsonObject) -> JsonObject:
            snapshot = browser.check(page=state)
            current = state.get("locker")
            client = state.get("client")
            geometry = state.get("game_geometry")
            if (
                state.get("instance_id") != browser.source["instance_id"]
                or not isinstance(client, dict)
                or client.get("run_id") != browser.source["run_id"]
                or state.get("scene_generation") != initial.get("scene_generation")
                or state.get("scene_generation") != snapshot["scene_generation"]
                or not isinstance(current, dict)
                or current.get("character_id") != browser.cid
                or current.get("generation") != locker["generation"]
                or shop._count(state, "grid_count") != 1
                or shop._count(state, "bottom_count") != 1
                or not isinstance(geometry, dict)
                or (geometry.get("width"), geometry.get("height")) != (1280, 720)
                or shop._origin(state, "tabs") != (512, 77)
                or shop._origin(state, "bottom") != (494, 590)
            ):
                raise ClientError("shop_changed", "商城场次、角色或已校准的布局发生变化。")
            return current

        def guard(state: JsonObject, phase: str) -> None:
            nonlocal attempted, pending, instance
            current = check_shop(state)
            paid = phase in ("paid", "withdraw", "withdrawn")
            if (
                current.get("complete") is not True
                or not isinstance(current.get("items"), list)
                or shop._balances(state) != (credit_after if paid else credit, points, prepaid)
                or shop._count(state, "notice_count") + shop._count(state, "modal_count") > 1
            ):
                raise ClientError("shop_unverified", "未确认完整保管箱、余额或唯一窗口。")
            items = current["items"]
            if (
                full_set
                and phase != "withdrawn"
                and current.get("last_withdrawal") != browser.locker.get("last_withdrawal")
            ):
                raise ClientError("locker_changed", "上笔取出凭证已失效。")
            if phase in ("paid", "withdraw"):
                if (
                    len(items) != 1
                    or not isinstance(items[0], dict)
                    or items[0].get("item_id") != item_id
                    or items[0].get("sn") != sn
                    or type(items[0].get("quantity")) is not int
                    or items[0].get("quantity") != 1
                ):
                    raise ClientError("locker_mismatch", "保管箱未出现唯一的新购商品。")
                observed = _instance(items[0])
                if instance is not None and observed != instance:
                    raise ClientError("locker_changed", "新购实例已变化。")
                instance = observed
            elif items:
                raise ClientError("locker_not_empty", "未确认空保管箱。")
            if phase in ("buy", "confirm"):
                item = shop._matching_item(state, sn, item_id)
                if (
                    not item
                    or item != target
                    or item.get("price_candidate") != price
                    or shop._category(state) != 6
                    or shop._subcategory(state) != (0 if item_id == pet_id else 1)
                    or shop._page(state) != shop._page(located)
                ):
                    raise ClientError("quote_changed", "当前页商品或报价已变化。")
            if phase == "confirm":
                # _wait_modal 已核对唯一商品、SN、价格和校验值。点击抛错也视为可能已下单。
                modal = shop._window(state, "modal")
                if modal.get("active_cwnd") is not True or modal.get("count") != 1:
                    raise ClientError("modal_changed", "无法核对当前单件确认窗。")
                attempted = pending = True

        def before_exit(state: JsonObject) -> None:
            check_shop(state)
            if attempted or (full_set and browser.locker is not None):
                browser.verify(state)

        try:
            browser.verify(initial)
            initial_credit, points, prepaid = shop._balances(initial)
            if full_set:
                check_shop(initial)
                if locker.get("last_withdrawal") is not None:
                    raise ClientError("locker_changed", "本次核价前已有保管箱取出记录。")
                rows = _quote_set(browser, rows)
                if not rows:
                    return {"status": "stored_in_locker", "character_id": browser.cid}
                credit = initial_credit
                manifest = "".join(f"{item}:{serial}:{cost};" for item, serial, cost in rows)
                if credit < sum(cost for _, _, cost in rows):
                    return {
                        "status": "insufficient_credit",
                        "character_id": browser.cid,
                        "credit": credit,
                        "manifest": manifest,
                    }
            else:
                guard(initial, "open")
            for item_id, sn, price in rows:
                instance = None
                credit_after = credit - price
                located = pet_offers._locate(browser, item_id=item_id, sn=sn, price=price)
                target = shop._matching_item(located, sn, item_id)
                shop._purchase(backend, sn=sn, item_id=item_id, capacity_type=None, keep_open=True, guard=guard)
                state = shop._observe_retry(backend)
                shop._require_clean(state)
                guard(state, "withdraw")
                g = state["game_geometry"]
                if type(g.get("x")) is not int or type(g.get("y")) is not int or min(g["x"], g["y"]) < 0:
                    raise ClientError("game_geometry_unavailable", "无法定位商城内容窗口。")
                # 仅限已核验的 1280×720 原版布局和唯一已购格，坐标相对内容窗口。
                backend.desktop(
                    [
                        {"action": "double-click", "x": g["x"] + 276, "y": g["y"] + 425},
                        {"action": "wait", "seconds": 0.5},
                    ]
                )
                state = shop._observe_retry(backend)
                shop._require_clean(state)
                guard(state, "withdrawn")
                receipt = dict(item_id=item_id, sn=sn, instance=instance)
                if full_set:
                    withdrawal = state["locker"].get("last_withdrawal")
                    slot = withdrawal.get("slot") if isinstance(withdrawal, dict) else None
                    kind = 5 if item_id == pet_id else 1
                    if (
                        type(slot) is not int
                        or (kind, slot) not in free
                        or withdrawal != {**receipt, "slot": slot}
                        or (kind == 5 and (len(instance) > 10 or int(instance) > 0xFFFFFFFF))
                        or (kind == 1 and any(r["instance"] == instance for r in receipts[1:]))
                    ):
                        raise ClientError("withdrawal_unknown", "未确认原实例取到空槽或可交接给后续操作。")
                    free.remove((kind, slot))
                    expected[kind, slot] = item_id
                    receipt["slot"] = slot
                receipts.append({**receipt, "price": price, "credit_after": credit_after})
                # 只有核实本笔扣款、清箱和取出后才推进浏览基准；场景与保管箱代次不变。
                browser.locker, browser.balances = state["locker"], shop._balances(state)
                credit = credit_after
                pending = False
        finally:
            if not pending:
                closed = shop.close_shop(backend, before_exit=before_exit)
                if closed["already_closed"]:
                    raise ClientError("shop_changed", "商城已被其他操作关闭。")
                browser.check(field=True, returned=True)
                on_map = True
        after, pet, returned_generation, _ = _field(browser, first, pet_id, returned=True, full_set=full_set)
        expected_pet = receipts[0]["instance"] if first == pet_id else original_pet
        if returned_generation <= locker["generation"] or pet != expected_pet:
            raise ClientError("delivery_unknown", "回图后未确认新场景中的原宠物实例。")
        if full_set:
            if after != expected:
                raise ClientError("delivery_mismatch", "回图后库存变化与整套取出槽位不符。")
            return {
                "status": "delivered_set",
                "character_id": browser.cid,
                "manifest": manifest,
                "credit": initial_credit,
                "credit_after": credit,
                "items": receipts,
            }
        added = after.keys() - before.keys()
        if len(added) != 1:
            raise ClientError("delivery_unknown", "回图后未确认唯一新增槽位或宠物实例。")
        kind, slot = added.pop()
        if slot <= 0 or kind != (5 if item_id == pet_id else 1) or after != {**before, (kind, slot): item_id}:
            raise ClientError("delivery_mismatch", "回图后库存变化不符合单件交付。")
        return {"status": "delivered", "character_id": browser.cid, **receipts[0], "slot": slot}
    except ClientError as error:
        if on_map and not attempted:
            try:
                browser.check(field=True, returned=entered)
            except ClientError as changed:
                raise ClientError(
                    "pet_purchase_unconfirmed", "未确认原角色仍在地图。", {"cause": changed.code}
                ) from changed
            raise ClientError("pet_purchase_rejected", "未下单，角色仍在地图。", {"cause": error.code}) from error
        raise ClientError("pet_purchase_unconfirmed", "未确认完整交付，不得重放。", {"cause": error.code}) from error
