"""宠物首购和按实物补齐。调用方持有 control；不替换报价，不重放购买或取出。"""

from dataclasses import dataclass

from . import cashshop as shop, pet_offers
from .backend import Backend, ClientError, JsonObject
from .bot_management import bot_root, require_management
from .ui_workflow import Operation, Outcome


def _instance(row: JsonObject) -> str:
    value = row.get("instance")
    if not isinstance(value, str) or not value.isascii() or not value.isdecimal() or value.startswith("0"):
        raise ClientError("pet_instance_unknown", "无法确认物品实例。")
    return value


def _field_reports(browser: pet_offers._Browser, *inventory_args: str, returned: bool) -> tuple[JsonObject, JsonObject]:
    scene = browser.check(field=True, returned=returned)["scene_generation"]

    def read(domain: str, *args: str) -> JsonObject:
        if not returned:
            return browser.backend.read(domain, *args)

        def sample() -> JsonObject | None:
            try:
                return browser.backend.read(domain, *args)
            except ClientError as error:
                # Backend._observer 将原生只读通道错误包装成 backend_failed，不能泛重试引擎失败。
                cause = error.__cause__ if error.code == "backend_failed" else error
                if not isinstance(cause, ClientError) or cause.code not in shop._TRANSIENT_OBSERVATION_ERRORS:
                    raise
                return None

        report = browser.flow.wait_for(
            f"pet_delivery_{domain}",
            sample,
            lambda data: data is not None,
            wait=5,
            failure=("delivery_unknown", "回图后未能读取角色或背包，未确认交付。"),
        )
        assert report is not None
        return report

    actor = read("character")
    bag = read("inventory", *inventory_args)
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
        or type(care.get("generation")) is not int
    ):
        raise ClientError("pet_inventory_unknown", "未确认原角色或背包场次。")
    return care, bag


@dataclass
class _Field:
    slots: dict[tuple[int, int], int]
    instance: str | None
    generation: int
    free: set[tuple[int, int]]
    worn: dict[str, int]


def _field(browser: pet_offers._Browser, pet_id: int, *, returned: bool, existing: int | None = None) -> _Field:
    care, bag = _field_reports(browser, "--type", "1", "--type", "5", "--equipped", returned=returned)
    if (
        care.get("inventory_complete") is not True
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
    free = set()
    if not returned and existing is None:
        if (
            cash
            or pets
            or type(care.get("active_count")) is not int
            or care["active_count"] != 0
            or equipment
            or any(i // 10000 in (180, 181) for i in slots.values())
        ):
            raise ClientError("pet_items_present", "已有宠物或宠物装备，未执行首购。")
        for kind, needed in ((1, 9), (5, 1)):
            available = {(kind, s) for s in range(1, min(caps[str(kind)], 24) + 1)} - slots.keys()
            if len(available) < needed:
                raise ClientError("inventory_full", "前 24 格没有足够空位接收整套商品。")
            free.update(available)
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
        if existing is not None:
            if (
                instance != str(existing)
                or cash[0][1] > 24
                or type(care.get("active_count")) is not int
                or care["active_count"] != 1
                or pets[0].get("active") is not True
            ):
                raise ClientError("pet_changed", "未确认唯一原宠物仍在出战。")
            if any(
                not isinstance(key, str)
                or not key.isascii()
                or not key.isdecimal()
                or len(key) > 3
                or key.startswith("0")
                or int(key) > 100
                or type(code) is not int
                or code // 10000 not in (180, 181)
                for key, code in equipment.items()
            ):
                raise ClientError("equipment_changed", "无法核对原宠穿戴的装备。")
            free = {(1, s) for s in range(1, min(caps["1"], 24) + 1)} - slots.keys()
        elif equipment:
            raise ClientError("equipment_changed", "商城交付期间宠物装备发生变化。")
    return _Field(slots, instance, care["generation"], free, equipment)


def _parse_manifest(manifest: str) -> list[tuple[int, int, int]]:
    """调用方已核对 Lua 目录来源；整套首次均为零价，领福利后必须带回全部原价。"""
    parts = manifest.split(";")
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
    return rows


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


def _locker_point(index: int) -> tuple[int, int]:
    # 原版 1280×720 已购道具两行，每行六格。只处理本次进入商城后可直接定位的格子。
    if not 0 <= index < 12:
        raise ClientError("locker_not_visible", "保管箱目标不在已核实的可见格内。")
    return 276 + (index % 6) * 35, 425 + (index // 6) * 35


class _Checkout:
    """同一角色、商城场次和保管箱中的逐件交付；付款未决时禁止离店或重放。"""

    def __init__(self, browser: pet_offers._Browser, generation: int, *, fill: bool = False):
        self.browser = browser
        self.fill = fill
        self.attempted = self.pending = False
        backend = browser.backend
        opened = shop.open_shop(backend)
        if opened["already_open"]:
            raise ClientError("cashshop_already_open", "不能接管已打开的商城。")
        # 切入商城后商品页可能先出现，桥还没发布离开地图后的第一帧。此时未选品、未输入，
        # 等新场景就绪再绑定当前商品页，不跨场景复用 open 的首帧。
        _, initial = browser.flow.wait_for(
            "pet_shop_scene",
            lambda: (browser.check(), shop._observe_retry(backend)),
            lambda pair: (
                pair[0]["scene_generation"] > browser.source["scene_generation"]
                and pair[0]["scene_generation"] == pair[1].get("scene_generation")
                and pair[0].get("ready") is False
            ),
            wait=5,
            interval=0.1,
            failure=("shop_not_ready", "未确认原角色已切换到商城，未选择商品。"),
        )
        locker = initial.get("locker")
        if (
            not isinstance(locker, dict)
            or type(locker.get("generation")) is not int
            or locker["generation"] <= generation
        ):
            raise ClientError("locker_unavailable", "未确认本次商城保管箱。")
        self.initial = initial
        self.locker = locker

    def verify_initial(self) -> None:
        self.browser.verify(self.initial)
        self.check_shop(self.initial)
        if self.locker.get("last_withdrawal") is not None:
            raise ClientError("locker_changed", "本次核价前已有保管箱取出记录。")

    def before_exit(self, state: JsonObject) -> None:
        self.check_shop(state)
        if self.fill and self.browser.locker is not None:
            shop._require_clean(state)
            if shop._balances(state) != self.browser.balances:
                raise ClientError("shop_changed", "离店前的实际余额与已核销扣款不符。")
        elif self.browser.locker is not None:
            self.browser.verify(state)

    def check_shop(self, state: JsonObject) -> None:
        browser = self.browser
        snapshot = browser.check(page=state)
        current = state.get("locker")
        client = state.get("client")
        geometry = state.get("game_geometry")
        if (
            state.get("instance_id") != browser.source["instance_id"]
            or not isinstance(client, dict)
            or client.get("run_id") != browser.source["run_id"]
            or state.get("scene_generation") != self.initial.get("scene_generation")
            or state.get("scene_generation") != snapshot["scene_generation"]
            or not isinstance(current, dict)
            or current.get("character_id") != browser.cid
            or current.get("generation") != self.locker["generation"]
            or shop._count(state, "grid_count") != 1
            or shop._count(state, "bottom_count") != 1
            or not isinstance(geometry, dict)
            or (geometry.get("width"), geometry.get("height")) != (1280, 720)
            or shop._origin(state, "tabs") != (512, 77)
            or shop._origin(state, "bottom") != (494, 590)
        ):
            raise ClientError("shop_changed", "商城场次、角色或已校准的布局发生变化。")

    def purchase_one(self, located: JsonObject, *, item_id: int, sn: int, price: int) -> int:
        """确认单件扣款及新购实例，按其实际位置交给取出步骤。"""
        browser = self.browser
        backend = browser.backend
        original = browser.locker["items"]
        _locker_point(len(original))
        credit, points, prepaid = browser.balances
        credit_after = credit - price
        category, subcategory = shop._derive_category(sn)
        target = shop._matching_item(located, sn, item_id)
        instance = None

        def guard(state: JsonObject, phase: str) -> None:
            nonlocal instance
            self.check_shop(state)
            current = state["locker"]
            paid = phase == "paid"
            if (
                current.get("complete") is not True
                or not isinstance(current.get("items"), list)
                or shop._balances(state) != (credit_after if paid else credit, points, prepaid)
                or shop._count(state, "notice_count") + shop._count(state, "modal_count") > 1
            ):
                raise ClientError("shop_unverified", "未确认完整保管箱、余额或唯一窗口。")
            items = current["items"]
            if not self.fill and current.get("last_withdrawal") != browser.locker.get("last_withdrawal"):
                raise ClientError("locker_changed", "上笔取出凭证已失效。")
            targets = [i for i in items if isinstance(i, dict) and i.get("item_id") == item_id]
            if paid:
                # 余额和保管箱由不同观察提供。扣款先到时原清单不代表失败，也不能开始取出。
                if instance is None and not targets and (self.fill or items == original):
                    return
                if (
                    len(targets) != 1
                    or (not self.fill and len(items) != 1)
                    or targets[0].get("sn") != sn
                    or type(targets[0].get("quantity")) is not int
                    or targets[0].get("quantity") != 1
                ):
                    raise ClientError("locker_mismatch", "保管箱未出现唯一的新购商品。")
                observed = _instance(targets[0])
                if (instance is not None and observed != instance) or any(i["instance"] == observed for i in original):
                    raise ClientError("locker_changed", "新购实例已变化。")
                instance = observed
            elif targets or (not self.fill and items != original):
                raise ClientError("locker_changed", "保管箱已变化，未确认购买。")
            if phase in ("buy", "confirm"):
                item = shop._matching_item(state, sn, None)
                if (
                    not item
                    or item != target
                    or item.get("price_candidate") != price
                    or shop._category(state) != category
                    or shop._subcategory(state) != subcategory
                    or shop._page(state) != shop._page(located)
                ):
                    raise ClientError("quote_changed", "当前页商品或报价已变化。")
                if self.fill:
                    try:
                        require_management(bot_root(backend.root), "pet", "pet_buy", "cash")
                    except ClientError:
                        if phase == "confirm":
                            current_page = shop._observe_retry(backend)
                            guard(current_page, "dialog")
                            if shop._count(current_page, "modal_count") == 1 and current_page.get("modal") == state.get(
                                "modal"
                            ):
                                browser.flow.ensure(
                                    shop._cancel_operation(backend), initial=Outcome(current_page, 0), wait=2
                                )
                        raise
            if phase == "confirm":
                # 商城已核对唯一商品、SN、价格和校验值。点击抛错也视为可能已下单。
                modal = shop._window(state, "modal")
                if modal.get("active_cwnd") is not True or modal.get("count") != 1:
                    raise ClientError("modal_changed", "无法核对当前单件确认窗。")
                self.attempted = self.pending = True

        shop._purchase(backend, sn=sn, item_id=item_id, capacity_type=None, keep_open=True, guard=guard)

        def delivered(page: JsonObject | None) -> bool:
            if page is None:
                return False
            shop._require_clean(page)
            guard(page, "paid")
            return instance is not None

        paid = browser.flow.wait_for(
            "pet_payment_delivery",
            lambda: shop._sample(backend),
            delivered,
            wait=5,
            failure=("locker_mismatch", "已扣款，尚未确认保管箱新增原商品。"),
        )
        assert paid is not None
        browser.locker, browser.balances = paid["locker"], shop._balances(paid)
        return next(i for i, row in enumerate(browser.locker["items"]) if row["instance"] == instance)

    def withdraw_one(self, index: int, free: set[tuple[int, int]] | None = None) -> JsonObject:
        """新旧库存共用一次双击；点击前定位原实例，随后核对其移出凭证与余额。"""
        browser = self.browser
        backend = browser.backend
        original = browser.locker["items"]
        row = original[index]
        item_id, sn, instance = row["item_id"], row["sn"], _instance(row)

        def observe() -> JsonObject | None:
            state = shop._sample(backend)
            if state is None:
                return None
            shop._require_clean(state)
            self.check_shop(state)
            locker = state["locker"]
            if (
                locker.get("complete") is not True
                or shop._balances(state) != browser.balances
                or not isinstance(locker.get("items"), list)
                or (not self.fill and locker != browser.locker and locker["items"] != [])
            ):
                raise ClientError("locker_changed", "取出期间保管箱或余额发生意外变化。")
            return state

        def received(state: JsonObject | None) -> bool:
            if state is None:
                return False
            locker = state["locker"]
            receipt = locker.get("last_withdrawal")
            return (
                all(i["instance"] != instance for i in locker["items"])
                and isinstance(receipt, dict)
                and type(receipt.get("slot")) is int
                and receipt["slot"] > 0
                and receipt == dict(item_id=item_id, sn=sn, instance=instance, slot=receipt["slot"])
            )

        def take(state: JsonObject | None) -> None:
            assert state is not None
            positions = [i for i, current in enumerate(state["locker"]["items"]) if current == row]
            if len(positions) != 1:
                raise ClientError("withdrawal_unknown", "未确认保管箱内的原实例，不能再次取出。")
            x, y = _locker_point(positions[0])
            g = state["game_geometry"]
            if type(g.get("x")) is not int or type(g.get("y")) is not int or min(g["x"], g["y"]) < 0:
                raise ClientError("game_geometry_unavailable", "无法定位商城内容窗口。")
            if self.fill:
                require_management(bot_root(backend.root), "pet")
            self.attempted = self.pending = True
            backend.desktop([{"action": "double-click", "x": g["x"] + x, "y": g["y"] + y}])

        withdrawal = Operation(
            "pet_withdraw", observe, received, take, ("withdrawal_unknown", "未确认原实例取出凭证。")
        )
        initial = browser.flow.wait_for(
            "pet_withdraw_ready",
            observe,
            lambda page: page is not None,
            wait=5,
            failure=("locker_unavailable", "未能核实取出前的保管箱。"),
        )
        state = browser.flow.ensure(withdrawal, initial=Outcome(initial, 0), attempts=1, wait=5.5).state
        assert state is not None
        receipt = state["locker"]["last_withdrawal"]
        if free is not None:
            destination = (item_id // 1000000, receipt["slot"])
            if destination not in free:
                raise ClientError("withdrawal_unknown", "未确认原实例取到空槽。")
            free.remove(destination)
        browser.locker = state["locker"]
        self.pending = False
        return receipt

    def buy_one(
        self, located: JsonObject, *, item_id: int, sn: int, price: int, free: set[tuple[int, int]]
    ) -> JsonObject:
        index = self.purchase_one(located, item_id=item_id, sn=sn, price=price)
        receipt = self.withdraw_one(index, free)
        return {**receipt, "price": price, "credit_after": self.browser.balances[0]}


def fill_set(backend: Backend, *, manifest: str, pet_id: int, instance: int, buy: bool) -> JsonObject:
    """原宠只按当前缺件补齐；先逐件取回已有库存，再按每件实时售价决定是否购买。"""
    rows = _parse_manifest(manifest)
    if rows[0][0] != pet_id or rows[0][2] or type(instance) is not int or not 0 < instance <= 0xFFFFFFFF:
        raise ClientError("pet_purchase_rejected", "未确认原宠物与零价清单。", {"cause": "invalid_target"})
    checkout = None
    on_map = False
    try:
        browser = pet_offers._Browser(backend)
        browser.check(field=True)
        on_map = True
        require_management(bot_root(backend.root), "pet")
        before = _field(browser, pet_id, returned=False, existing=instance)
        owned = set(before.worn.values()) | set(before.slots.values())
        targets = {item: sn for item, sn, _ in rows[1:]}
        missing = {item: sn for item, sn in targets.items() if item not in owned}
        delivered = set()
        identity = {"character_id": browser.cid, "pet_id": pet_id, "instance": instance}
        if not missing:
            return dict(identity, status="filled", withdrawn=0, purchased=0, spent=0)
        if not before.free:
            raise ClientError("inventory_full", "装备栏前 24 格没有空位。")

        on_map = False
        checkout = _Checkout(browser, before.generation, fill=True)
        failure = cause = None
        withdrawn = purchased = 0
        try:
            checkout.verify_initial()
            credit = browser.balances[0]
            # 原生清单按顺序压紧；重登后 SN 可以为 0，已购实物只按物品号匹配，按原实例核销。
            serials = set()
            for row in browser.locker["items"]:
                if (
                    not isinstance(row, dict)
                    or type(row.get("item_id")) is not int
                    or type(row.get("sn")) is not int
                    or row["sn"] < 0
                    or type(row.get("quantity")) is not int
                    or (row["item_id"] in missing and row["quantity"] != 1)
                    or _instance(row) in serials
                ):
                    raise ClientError("locker_unavailable", "未确认完整保管箱中的物品或唯一实例。")
                serials.add(row["instance"])
            while len(delivered) < len(before.free):
                index = next((i for i, row in enumerate(browser.locker["items"]) if row["item_id"] in missing), None)
                if index is None:
                    break
                receipt = checkout.withdraw_one(index)
                delivered.add(receipt["item_id"])
                del missing[receipt["item_id"]]
                withdrawn += 1

            for item_id, sn in missing.items():
                if len(delivered) >= len(before.free) or not buy:
                    cause = "purchase_disabled" if not buy else "inventory_full"
                    break
                try:
                    located = pet_offers._locate(browser, item_id=item_id, sn=sn)
                    price = shop._matching_item(located, sn, item_id)["price_candidate"]
                    index = checkout.purchase_one(located, item_id=item_id, sn=sn, price=price)
                except ClientError as error:
                    if checkout.pending or error.code not in (
                        "cashshop_item_unverified",
                        "cashshop_purchase_rejected",
                        "cashshop_duplicate",
                        "cashshop_modal_mismatch",
                    ):
                        raise
                    cause = error.code
                    continue
                serial = browser.locker["items"][index]["instance"]
                if serial in serials:
                    raise ClientError("locker_mismatch", "新购装备实例重复。")
                serials.add(serial)
                purchased += 1
                # 付款已按扣款和实物核销。此时若取出前撤权，实物留在箱内，下次只取不重买。
                checkout.pending = False
                checkout.withdraw_one(index)
                delivered.add(item_id)
        except ClientError as error:
            # 已核销的前几件不因后续浏览或选品中断而丢失；退出和回图仍须核实目标实物与余额。
            if checkout.pending or (
                not withdrawn
                and not purchased
                and error.code
                not in (
                    "management_disabled",
                    "management_unavailable",
                    "locker_not_visible",
                )
            ):
                failure = error
                raise
            cause = error.code
        finally:
            if not checkout.pending:
                on_map = browser.return_to_map(failure, before_exit=checkout.before_exit)
        after = _field(browser, pet_id, returned=True, existing=instance)
        held = set(after.worn.values()) | set(after.slots.values())
        if after.generation <= checkout.locker["generation"] or not delivered <= held:
            raise ClientError("delivery_mismatch", "回图后未核对到原宠与本次取出的装备。")
        complete = targets.keys() <= held
        return {
            "status": "filled" if complete else "partial",
            **identity,
            "withdrawn": withdrawn,
            "purchased": purchased,
            "spent": credit - browser.balances[0],
            **({"cause": cause} if cause and not complete else {}),
        }
    except ClientError as error:
        details = {
            "cause": error.code,
            **{k: error.details[k] for k in ("workflow", "cleanup_error") if k in error.details},
        }
        if on_map and (checkout is None or not checkout.attempted):
            raise ClientError("pet_purchase_rejected", "未提交付款或取出。", details) from error
        raise ClientError("pet_purchase_unconfirmed", "未确认原宠装备交付，不得重放。", details) from error


def checkout_set(backend: Backend, *, manifest: str) -> JsonObject:
    rows = _parse_manifest(manifest)
    pet_id = rows[0][0]
    checkout = None
    on_map = False
    try:
        browser = pet_offers._Browser(backend)
        browser.check(field=True)
        on_map = True
        before = _field(browser, pet_id, returned=False)
        on_map = False
        checkout = _Checkout(browser, before.generation)
        receipts = []
        failure = None
        try:
            checkout.verify_initial()
            initial_credit = browser.balances[0]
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
            for item_id, sn, price in rows:
                located = pet_offers._locate(browser, item_id=item_id, sn=sn, price=price)
                receipt = checkout.buy_one(located, item_id=item_id, sn=sn, price=price, free=before.free)
                instance = receipt["instance"]
                kind = 5 if item_id == pet_id else 1
                if (kind == 5 and (len(instance) > 10 or int(instance) > 0xFFFFFFFF)) or (
                    kind == 1 and any(r["instance"] == instance for r in receipts[1:])
                ):
                    checkout.pending = True
                    raise ClientError("withdrawal_unknown", "未确认原实例可交接给后续操作。")
                before.slots[kind, receipt["slot"]] = item_id
                receipts.append(receipt)
                credit = receipt["credit_after"]
        except ClientError as error:
            failure = error
            raise
        finally:
            if not checkout.pending:
                on_map = browser.return_to_map(failure, before_exit=checkout.before_exit)
        after = _field(browser, pet_id, returned=True)
        if after.generation <= checkout.locker["generation"] or after.instance != receipts[0]["instance"]:
            raise ClientError("delivery_unknown", "回图后未确认新场景中的原宠物实例。")
        if after.slots != before.slots:
            raise ClientError("delivery_mismatch", "回图后库存变化与整套取出槽位不符。")
        return {
            "status": "delivered_set",
            "character_id": browser.cid,
            "manifest": manifest,
            "credit": initial_credit,
            "credit_after": credit,
            "items": receipts,
        }
    except ClientError as error:
        details: JsonObject = {"cause": error.code}
        for key in ("workflow", "cleanup_error"):
            if key in error.details:
                details[key] = error.details[key]
        if on_map and (checkout is None or not checkout.attempted):
            try:
                browser.check(field=True, returned=checkout is not None)
            except ClientError as changed:
                raise ClientError(
                    "pet_purchase_unconfirmed", "未确认原角色仍在地图。", {"cause": changed.code}
                ) from changed
            raise ClientError("pet_purchase_rejected", "未下单，角色仍在地图。", details) from error
        raise ClientError("pet_purchase_unconfirmed", "未确认完整交付，不得重放。", details) from error
