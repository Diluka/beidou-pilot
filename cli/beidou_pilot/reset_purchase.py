"""手动洗点时补购单张重置卷。调用方负责授权、持有输入锁并持久化未决订单。"""

import time

from . import cashshop as shop, pet_offers, pet_purchase
from .backend import Backend, ClientError, JsonObject
from .ui_workflow import Outcome


def _cash_slots(browser: pet_offers._Browser, item_id: int, *, returned: bool) -> tuple[dict[int, int], int, int]:
    care, bag = pet_purchase._field_reports(browser, "--type", "5", returned=returned)
    caps, items = bag.get("capacities"), bag.get("items")
    capacity = caps.get("5") if isinstance(caps, dict) else None
    if (
        bag.get("checksums_valid") is not True
        or not isinstance(items, list)
        or type(capacity) is not int
        or capacity <= 0
    ):
        raise ClientError("inventory_unavailable", "无法核对现金栏。")
    slots = {}
    for row in items:
        if not isinstance(row, dict) or row.get("inventory_type") != 5:
            raise ClientError("inventory_unavailable", "现金栏记录不完整。")
        slot, code = row.get("slot"), row.get("item_id")
        if type(slot) is not int or not 1 <= slot <= capacity or slot in slots or type(code) is not int or code <= 0:
            raise ClientError("inventory_unavailable", "现金栏槽位或物品身份不明。")
        if code == item_id:
            count = row.get("quantity")
            if type(count) is not int or count <= 0 or (returned and count != 1):
                raise ClientError("reset_quantity_unknown", "现金栏重置卷数量不符。")
        slots[slot] = code
    return slots, capacity, care["generation"]


def _locate(order: pet_purchase._Checkout, item_id: int, sn: int) -> tuple[JsonObject, int]:
    browser = order.browser
    backend = browser.backend
    category, sub = shop._derive_category(sn)
    tab = shop._tab_operation(
        backend, category=category, offset=shop.CATEGORY_TAB_OFFSETS[category], before_click=order.check_shop
    )
    current = browser.flow.ensure(tab, initial=Outcome(order.initial, 0), wait=3)
    visited = set()
    for _ in range(shop.PAGE_MAX_STEPS):
        state = current.state
        assert state is not None
        browser.verify(state)
        order.check_shop(state)
        page = shop._page(state)
        if shop._category(state) != category or shop._subcategory(state) != sub or page is None or page < 0:
            raise ClientError("cashshop_page_changed", "未确认重置卷所在分类与页码。")
        if page in visited:
            break
        visited.add(page)
        rows = state["grid"].get("items")
        if not isinstance(rows, list) or len(rows) != 10:
            raise ClientError("cashshop_layout_unavailable", "商城商品格不完整。")
        matches = [row for row in rows if isinstance(row, dict) and row.get("sn_candidate") == sn]
        if len(matches) > 1:
            break
        if matches:
            target = matches[0]
            # 与原版商城的购买流程一致，等命中区域刷新后复核当前格。
            time.sleep(0.25)
            located = browser.verify(shop._observe_retry(backend))
            order.check_shop(located)
            slot, price = target.get("slot"), target.get("price_candidate")
            if (
                target.get("item_id_candidate") == item_id
                and target.get("secure_value_checksum_valid") is True
                and type(price) is int
                and price > 0
                and type(slot) is int
                and 0 <= slot < len(rows)
                and rows[slot] == target
                and target.get("control_id_candidate") == 2000 + 3 * slot
                and shop._page(located) == page
                and shop._matching_item(located, sn, None) == target
            ):
                return located, price
            break
        advance = shop._page_operation(backend, page, before_key=order.check_shop)
        current = browser.flow.ensure(advance, initial=current, wait=3)
    raise ClientError("cashshop_item_unverified", "未确认唯一的单张重置卷商品。")


def checkout(backend: Backend, *, item_id: int) -> JsonObject:
    """已有卷则跳过；付款确认一经尝试，后续任何未决错误都不得触发重买。"""
    order = None
    try:
        if type(item_id) is not int or item_id not in shop.RESET_SCROLLS:
            raise ClientError("invalid_target", "仅支持一至四转技能点重置卷。")
        sn = shop.RESET_SCROLLS[item_id]
        browser = pet_offers._Browser(backend)
        slots, capacity, generation = _cash_slots(browser, item_id, returned=False)
        if item_id in slots.values():
            return {"status": "already_owned", "character_id": browser.cid, "item_id": item_id}
        free = {(5, slot) for slot in range(1, capacity + 1) if slot not in slots}
        if not free:
            raise ClientError("inventory_full", "现金栏无空位接收重置卷。")

        order = pet_purchase._Checkout(browser, generation)
        failure = None
        try:
            order.verify_initial()
            if order.locker["items"]:
                raise ClientError("locker_not_empty", "保管箱非空，未购买重置卷。")
            credit = browser.balances[0]
            located, price = _locate(order, item_id, sn)
            receipt = order.buy_one(located, item_id=item_id, sn=sn, price=price, free=free)
        except ClientError as error:
            failure = error
            raise
        finally:
            if not order.pending:
                browser.return_to_map(failure, before_exit=order.before_exit)

        after, _, returned_generation = _cash_slots(browser, item_id, returned=True)
        slots[receipt["slot"]] = item_id
        if returned_generation <= order.locker["generation"] or after != slots:
            raise ClientError("delivery_mismatch", "回图后未核对到原空槽新增单张重置卷。")
        return {"status": "delivered", "character_id": browser.cid, "credit": credit, **receipt}
    except ClientError as error:
        details: JsonObject = {"cause": error.code, "item_id": item_id}
        for key in ("workflow", "cleanup_error"):
            if key in error.details:
                details[key] = error.details[key]
        if order is not None and order.attempted:
            raise ClientError("reset_purchase_unconfirmed", "已尝试付款，交付未确认，不得重买。", details) from error
        raise ClientError("reset_purchase_rejected", "未提交重置卷付款。", details) from error
