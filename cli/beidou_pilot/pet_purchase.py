"""开发服单笔宠物商品交付。调用方持有 control；不替换报价，不重放购买或取出。"""

from . import cashshop as shop, pet_offers
from .backend import Backend, ClientError, JsonObject


def _instance(row: JsonObject) -> str:
    value = row.get("instance")
    if not isinstance(value, str) or not value.isascii() or not value.isdecimal() or value.startswith("0"):
        raise ClientError("pet_instance_unknown", "无法确认物品实例。")
    return value


def _field(
    browser: pet_offers._Browser, item_id: int, pet_id: int, *, returned: bool
) -> tuple[dict[tuple[int, int], int], str | None, int]:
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
        or not isinstance(care.get("login_equipment"), dict)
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
    login = care["login_equipment"]
    instance = None
    if not returned and item_id == pet_id:
        if (
            cash
            or pets
            or type(care.get("active_count")) is not int
            or care["active_count"] != 0
            or login
            or any(i // 10000 in (180, 181) for i in slots.values())
        ):
            raise ClientError("pet_items_present", "已有宠物或宠物装备，未执行首购。")
    else:
        if (
            len(pets) != 1
            or not isinstance(pets[0], dict)
            or pets[0].get("item_id") != pet_id
            or cash != [(5, pets[0].get("slot"), pet_id)]
            or cash[0][1] <= 0
        ):
            raise ClientError("pet_changed", "未核对到现金栏中的唯一目标宠物。")
        instance = _instance(pets[0])
    if not returned:
        if item_id in slots.values() or item_id in login.values():
            raise ClientError("pet_item_present", "已持有所购商品。")
        kind = 5 if item_id == pet_id else 1
        if not any((kind, s) not in slots for s in range(1, caps[str(kind)] + 1)):
            raise ClientError("inventory_full", "目标背包栏位已满。")
    return slots, instance, care["generation"]


def checkout(backend: Backend, *, item_id: int, sn: int, price: int, credit: int, pet_id: int) -> JsonObject:
    attempted = False
    entered = False
    on_map = False
    try:
        browser = pet_offers._Browser(backend)
        browser.check(field=True)
        on_map = True
        if (
            any(type(v) is not int for v in (item_id, sn, price, credit, pet_id))
            or pet_id // 10000 != 500
            or pet_id in (5000028, 5000047)
            or not (item_id == pet_id or item_id // 10000 == 180 or 1812000 <= item_id <= 1812007)
            or sn // 100000 != (600 if item_id == pet_id else 601)
            or not 0 < price <= credit
        ):
            raise ClientError("invalid_target", "仅允许购买报价有效的宠物单品。")
        before, original_pet, generation = _field(browser, item_id, pet_id, returned=False)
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
        instance = None
        credit_after = credit - price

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
            nonlocal attempted, instance
            current = check_shop(state)
            paid = phase in ("paid", "withdraw", "exit")
            if (
                current.get("complete") is not True
                or not isinstance(current.get("items"), list)
                or shop._balances(state) != (credit_after if paid else credit, points, prepaid)
                or shop._count(state, "notice_count") + shop._count(state, "modal_count") > 1
            ):
                raise ClientError("shop_unverified", "未确认完整保管箱、余额或唯一窗口。")
            rows = current["items"]
            if phase in ("paid", "withdraw"):
                if (
                    len(rows) != 1
                    or not isinstance(rows[0], dict)
                    or rows[0].get("item_id") != item_id
                    or rows[0].get("sn") != sn
                    or rows[0].get("quantity") != 1
                ):
                    raise ClientError("locker_mismatch", "保管箱未出现唯一的新购商品。")
                observed = _instance(rows[0])
                if instance is not None and observed != instance:
                    raise ClientError("locker_changed", "新购实例已变化。")
                instance = observed
            elif rows:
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
                attempted = True

        def before_exit(state: JsonObject) -> None:
            if attempted:
                guard(state, "exit")
            else:
                check_shop(state)

        withdrawn = False
        try:
            browser.verify(initial)
            _, points, prepaid = shop._balances(initial)
            guard(initial, "open")
            located = browser.verify(pet_offers.locate(backend, item_id=item_id, sn=sn, price=price))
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
            guard(state, "exit")
            withdrawn = True
        finally:
            if not attempted or withdrawn:
                closed = shop.close_shop(backend, before_exit=before_exit)
                if closed["already_closed"]:
                    raise ClientError("shop_changed", "商城已被其他操作关闭。")
                browser.check(field=True, returned=True)
                on_map = True
        after, pet, returned_generation = _field(browser, item_id, pet_id, returned=True)
        added = after.keys() - before.keys()
        if (
            returned_generation <= locker["generation"]
            or len(added) != 1
            or pet != (instance if item_id == pet_id else original_pet)
        ):
            raise ClientError("delivery_unknown", "回图后未确认唯一新增槽位或宠物实例。")
        kind, slot = added.pop()
        if slot <= 0 or kind != (5 if item_id == pet_id else 1) or after != {**before, (kind, slot): item_id}:
            raise ClientError("delivery_mismatch", "回图后库存变化不符合单件交付。")
        return {
            "status": "delivered",
            "character_id": browser.cid,
            "item_id": item_id,
            "sn": sn,
            "price": price,
            "credit_after": credit_after,
            "instance": instance,
            "slot": slot,
        }
    except ClientError as error:
        if on_map and not attempted:
            try:
                browser.check(field=True, returned=entered)
            except ClientError as changed:
                raise ClientError(
                    "pet_purchase_unconfirmed", "未确认原角色仍在地图。", {"cause": changed.code}
                ) from changed
            raise ClientError("pet_purchase_rejected", "未下单，角色仍在地图。", {"cause": error.code}) from error
        raise ClientError("pet_purchase_unconfirmed", "未确认单件交付，不得重放。", {"cause": error.code}) from error
