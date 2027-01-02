"""单宠商城报价。调用者持有 control；这里只切换已校准的页签与翻页。"""

from collections import Counter
from collections.abc import Callable, Iterator
import time

from . import cashshop as shop
from .backend import Backend
from .bridge import BridgeSnapshot, require_input_idle
from .control_lease import require_maintenance, require_workflow_character
from .errors import ClientError, JsonObject
from .ui_workflow import Outcome, Workflow

# 1280×720 原版商城：宠物、宠物装备两个链接相对 tabs 的横坐标。
_TABS = (18, 65)


def _preflight(backend: Backend, source: BridgeSnapshot, cid: int) -> None:
    actor = backend.read("character")
    care = actor.get("pet_care")
    if (
        actor.get("character_id") != cid
        or actor.get("action_idle") is not True
        or actor.get("native_values_valid") is not True
        or not isinstance(care, dict)
        or care.get("character_id") != cid
        or care.get("inventory_complete") is not True
        or type(care.get("active_count")) is not int
        or care["active_count"] != 0
        or care.get("pets") != []
        or care.get("equipment") != {}
    ):
        raise ClientError("pet_inventory_not_empty_or_unknown", "未确认空闲角色无宠物和宠物装备。")

    bag = backend.read("inventory", "--type", "1", "--type", "5", "--equipped")
    for report in (actor, bag):
        if (
            report.get("instance_id") != source["instance_id"]
            or report.get("scene_generation") != source["scene_generation"]
        ):
            raise ClientError("pet_scene_changed", "背包或角色观察不属于当前场景。")
    items, worn, caps = bag.get("items"), bag.get("equipped"), bag.get("capacities")
    if (
        bag.get("native_values_valid") is not True
        or bag.get("checksums_valid") is not True
        or bag.get("unavailable") != []
        or not isinstance(items, list)
        or not isinstance(worn, list)
        or not isinstance(caps, dict)
    ):
        raise ClientError("inventory_unavailable", "未确认装备栏和现金栏。")
    used = Counter()
    for row in items + worn:
        if not isinstance(row, dict) or type(row.get("item_id")) is not int or row["item_id"] <= 0:
            raise ClientError("inventory_unavailable", "背包物品身份未知。")
        if row["item_id"] // 10000 in (180, 181, 500):
            raise ClientError("pet_items_present", "已有宠物或宠物装备。")
    for row in items:
        if type(row.get("inventory_type")) is not int or row["inventory_type"] not in range(1, 6):
            raise ClientError("inventory_unavailable", "背包物品栏位未知。")
        if type(row.get("slot")) is not int or row["slot"] <= 0:
            raise ClientError("inventory_unavailable", "未核实物品原槽位。")
        if row["slot"] <= 24:
            used[row["inventory_type"]] += 1
    for kind, needed in ((1, 9), (5, 1)):
        capacity = caps.get(str(kind))
        if type(capacity) is not int or min(capacity, 24) - used[kind] < needed:
            raise ClientError("pet_capacity_unavailable", "未确认装备栏和现金栏有足够空位。")


class _Browser:
    def __init__(self, backend: Backend):
        require_maintenance()
        self.backend = backend
        self.bridge = shop._bridge(backend)
        self.cid = backend.runtime.character_id
        self.flow = Workflow({}, lambda: require_workflow_character(self.cid))
        self.source = self._snapshot()
        if not self.cid or self.cid <= 0 or self.source["run_id"] != backend.runtime.run_id:
            raise ClientError("character_unavailable", "当前实例未绑定角色。")
        require_workflow_character(self.cid)
        self.balances = None
        self.locker = None
        self.generation = None

    def _snapshot(self, source: BridgeSnapshot | None = None, page: JsonObject | None = None) -> BridgeSnapshot:
        # 切换场景时桥可能暂停采样。只等新的 1 秒内读数，绝不包住点击、按键或购买。
        waited = False

        def sample() -> BridgeSnapshot | None:
            nonlocal waited
            try:
                if source is not None:
                    require_input_idle(self.bridge, source["instance_id"], source["run_id"])
                return self.bridge.snapshot()
            except ClientError as error:
                if error.code != "stale_bridge_state":
                    raise
                waited = True
                return None

        state = self.flow.wait_for(
            "pet_bridge_snapshot",
            sample,
            lambda s: s is not None,
            wait=3,
            failure=("stale_bridge_state", "未等到新鲜的客户端采样。"),
        )
        assert state is not None
        if waited and page is not None:
            # 不能沿用等待前的商品、按钮或确认窗；忽略每次采样都会变化的序号和时间。
            current = shop._observe_retry(self.backend)
            fields = (current.keys() | page.keys()) - {"seq", "observed_at", "read_seconds"}
            changed = sorted(k for k in fields if current.get(k) != page.get(k))
            if changed:
                raise ClientError("cashshop_changed_" + changed[0], "等待新鲜采样期间商城页面已变化，未继续操作。")
        return state

    def check(self, *, field: bool = False, returned: bool = False, page: JsonObject | None = None) -> BridgeSnapshot:
        source = self.source
        state = self._snapshot(source, page)
        actor = state["character"]
        if any(state[k] != source[k] for k in ("instance_id", "run_id", "pid")) or (actor and actor["id"] != self.cid):
            raise ClientError("identity_changed", "商城浏览期间客户端或角色已变化。")
        if field and (
            not source["ready"]
            or not source["character"]
            or source["character"]["id"] != self.cid
            or not state["ready"]
            or not actor
            or state.get("dead")
            or source["map_id"] is None
            or state["map_id"] != source["map_id"]
            or (returned and state["scene_generation"] <= source["scene_generation"])
            or (not returned and state["scene_generation"] != source["scene_generation"])
        ):
            raise ClientError("pet_scene_changed", "未确认同一角色的原地图与场景。")
        return state

    def verify(self, state: JsonObject) -> JsonObject:
        self.check(page=state)
        shop._require_clean(state)
        locker = state.get("locker")
        client = state.get("client")
        if (
            state.get("instance_id") != self.source["instance_id"]
            or not isinstance(client, dict)
            or client.get("run_id") != self.source["run_id"]
            or type(state.get("scene_generation")) is not int
            or not isinstance(locker, dict)
            or locker.get("character_id") != self.cid
            or locker.get("complete") is not True
            or not isinstance(locker.get("items"), list)
        ):
            raise ClientError("locker_unavailable", "无法确认当前角色的完整保管箱。")
        balances = shop._balances(state)
        if self.locker is None:
            self.locker, self.balances, self.generation = locker, balances, state["scene_generation"]
        elif (locker, balances, state["scene_generation"]) != (self.locker, self.balances, self.generation):
            raise ClientError("cashshop_changed", "商城场景、保管箱或余额已变化。")
        return state

    def return_to_map(
        self, failure: ClientError | None, *, before_exit: Callable[[JsonObject], None] | None = None
    ) -> bool:
        try:
            if before_exit is None:
                self.check()
                shop.close_shop(self.backend)
            elif shop.close_shop(self.backend, before_exit=before_exit)["already_closed"]:
                raise ClientError("shop_changed", "商城已被其他操作关闭。")
            self.check(field=True, returned=True)
            return True
        except ClientError as error:
            if failure is None:
                raise
            # 保留最早阻断；未核实回图也不能把首购判为可重新尝试。
            failure.details["cleanup_error"] = error.code
            return False

    def _before_tab(self, state: JsonObject) -> None:
        geometry = state.get("game_geometry")
        if not isinstance(geometry, dict) or (geometry.get("width"), geometry.get("height")) != (1280, 720):
            raise ClientError("cashshop_layout_unavailable", "未核实当前商城分辨率。")
        x, y = shop._origin(state, "tabs")
        if (x, y) != (512, 77):
            raise ClientError("cashshop_layout_unavailable", "商城分类绘制原点与校准不符。")

    def pages(self, sub: int) -> Iterator[JsonObject]:
        # 只点击已校准的目标页签，不使用普通商城的候选坐标扫描。
        current = Outcome(self.verify(shop._observe_retry(self.backend)), 0)
        for target, offset in ((None, shop.CATEGORY_TAB_OFFSETS[6]), (sub, _TABS[sub])):
            tab = shop._tab_operation(
                self.backend, category=6, subcategory=target, offset=offset, before_click=self._before_tab
            )
            current = self.flow.ensure(tab, initial=current, wait=3)
            state = current.state
            assert state is not None
            if current.attempts:
                self.verify(state)
        first = shop._page(state)
        for _ in range(shop.PAGE_MAX_STEPS):
            page = shop._page(state)
            if page is None or page < 0:
                raise ClientError("cashshop_page_unavailable", "无法核实商城页码。")
            yield state
            advance = shop._page_operation(self.backend, page)
            current = self.flow.ensure(advance, initial=current, wait=3)
            assert current.state is not None
            state = self.verify(current.state)
            number = shop._page(state)
            if shop._category(state) != 6 or shop._subcategory(state) != sub or number not in (page + 1, 0):
                raise ClientError("cashshop_page_changed", "商城分类或翻页顺序不符。")
            if number == first:
                return
        raise ClientError("cashshop_page_unavailable", "未确认浏览完整分类。")


def _entries(state: JsonObject) -> Iterator[tuple[int, int, int]]:
    grid = shop._window(state, "grid")
    window = shop._window_of(grid, "window")
    rows = grid.get("items")
    if not isinstance(rows, list) or len(rows) != 10:
        raise ClientError("cashshop_layout_unavailable", "商城商品格不完整。")
    for slot, row in enumerate(rows):
        if row is None:
            continue
        if not isinstance(row, dict) or row.get("slot") != slot or row.get("control_id_candidate") != 2000 + 3 * slot:
            raise ClientError("cashshop_layout_unavailable", "商品格和购买按钮不一致。")
        item, sn, price = row.get("item_id_candidate"), row.get("sn_candidate"), row.get("price_candidate")
        if (
            row.get("secure_value_checksum_valid") is True
            and type(item) is int
            and type(sn) is int
            and type(price) is int
            and price > 0
            and item // 10000 in (500, 180, 181)
            and shop._subcategory(state) == (0 if item // 10000 == 500 else 1)
            and sn // 100000 == 600 + shop._subcategory(state)
            and shop._button(window, 2000 + 3 * slot).get("enabled") is True
        ):
            yield item, sn, price


def _quote(browser: _Browser) -> JsonObject:
    state = browser.verify(shop._observe_retry(browser.backend))
    locker = state["locker"]["items"]
    if locker:
        if any(isinstance(i, dict) and type(i.get("item_id")) is int and i["item_id"] // 10000 == 500 for i in locker):
            return {"status": "stored_in_locker", "character_id": browser.cid}
        raise ClientError("locker_not_empty", "保管箱非空，不能确认空箱取出顺序。")
    rows = [entry for sub in (0, 1) for page in browser.pages(sub) for entry in _entries(page)]
    ids = Counter(item for item, _, _ in rows)
    sns = Counter(sn for _, sn, _ in rows)
    offers: JsonObject = {}
    alternatives: JsonObject = {}
    for item, sn, price in rows:
        if sns[sn] != 1:
            continue
        quote = {"item_id": item, "sn": sn, "price": price}
        if ids[item] == 1:
            offers[str(item)] = quote
        else:
            alternatives[str(sn)] = quote
    result: JsonObject = {
        "status": "quoted",
        "character_id": browser.cid,
        "credit": shop._balances(state)[0],
        "offers": offers,
    }
    if alternatives:
        result["ambiguous_offers"] = alternatives
    return result


def scan(backend: Backend) -> JsonObject:
    """仅为无宠、无相关装备且保管箱为空的角色报价，回到原地图后才交付结果。"""
    try:
        browser = _Browser(backend)
        browser.check(field=True)
        _preflight(backend, browser.source, browser.cid)
        browser.check(field=True)
        opened = shop.open_shop(backend)
        if opened["already_open"]:
            raise ClientError("cashshop_already_open", "商城不是本次操作打开的。")
        failure = None
        try:
            return _quote(browser)
        except ClientError as error:
            failure = error
            raise
        finally:
            browser.return_to_map(failure)
    except ClientError as error:
        result: JsonObject = {"status": "unavailable", "reason": error.code}
        for key in ("workflow", "cleanup_error"):
            if key in error.details:
                result[key] = error.details[key]
        return result


def _locate(browser: _Browser, *, item_id: int, sn: int, price: int | None = None) -> JsonObject:
    sub = 0 if item_id // 10000 == 500 else 1
    for page in browser.pages(sub):
        offer = next((entry for entry in _entries(page) if entry[:2] == (item_id, sn)), None)
        if offer and (price is None or price == offer[2]):
            # 沿用原版商城命中区域刷新时间，重新读取身份、售价与按钮状态。
            time.sleep(0.25)
            state = browser.verify(shop._observe_retry(browser.backend))
            if (
                shop._category(state) == 6
                and shop._page(state) == shop._page(page)
                and offer in _entries(state)
                and shop._matching_item(state, sn, None) is not None
            ):
                return state
            break
    raise ClientError("cashshop_item_unverified", "未确认唯一的目标商品及原报价。")
