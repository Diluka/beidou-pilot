"""现金商城观察、原生进出与已校验的点击购买事务。"""

from collections.abc import Callable
import hashlib
import os
import subprocess
import time
from typing import cast

from . import win32_input
from .backend import Backend, ClientError, JsonObject
from .bridge import BridgeClient
from .errors import JsonValue
from .img_resources import ImgDirectory
from .observations import NativeObserver, project_geometry
from .resources import load_resources

# 背包扩容商品：服务端 Etc.wz/Commodity.img 的 SN、ItemId、售价，以及目标背包栏位。
EXPANSIONS: dict[str, tuple[int, int, int, int]] = {
    "equip": (9111000, 50200093, 6400, 1),
    "use": (9112000, 50200094, 6800, 2),
    "setup": (9113000, 50200099, 6800, 3),
    "etc": (9114000, 50200095, 6800, 4),
}
EXPANSION_SLOTS = 8
SLOT_LIMIT = 96

# 商城分类页签中心相对页签行绘制原点（1280x720 内容窗口校准）；第 N 项的索引即分类号。
CATEGORY_TAB_OFFSETS = (28, 79, 130, 180, 230, 302, 358, 405)
# 商城分类页签行与子分类行相对页签行原点的纵向偏移。
CATEGORY_TAB_ROW_OFFSET = 33
SUBCATEGORY_ROW_OFFSET = 64
# 已校准分类（其他）的子分类链接中心；其他分类在运行时沿子分类行扫描。
SUBCATEGORY_CENTERS = {5: (32, 90, 135, 171, 204, 234, 262)}
# 商品页支持 PageUp/PageDown 翻页；单次定位最多翻页次数，限制等待时间。
VK_PAGE_DOWN = 0x22
PAGE_MAX_STEPS = 64
# 候选 SN 上限：同一 ItemId 可能有多个过期时长或性别版本，逐个核对当前页。
MAX_CANDIDATES = 6

PurchaseGuard = Callable[[JsonObject, str], None]


def read_cashshop(backend: Backend) -> JsonObject:
    return project_geometry(
        cast(JsonObject, NativeObserver(backend.root, backend.name, backend.instance).observe("cashshop"))
    )


def _observe(backend: Backend) -> JsonObject:
    return read_cashshop(backend)


def _bridge(backend: Backend) -> BridgeClient:
    return BridgeClient(backend.root, backend.name, backend.instance)


def _count(state: JsonObject, key: str) -> int:
    value = state.get(key)
    if type(value) is not int:
        raise ClientError("cashshop_observation_invalid", "现金商城观察缺少窗口计数。", {"cashshop": state})
    return value


def _window(state: JsonObject, key: str) -> JsonObject:
    window = state.get(key)
    if not isinstance(window, dict):
        raise ClientError("cashshop_window_unavailable", "现金商城窗口不在场。", {"cashshop": state})
    return window


def _window_of(node: JsonObject, key: str) -> JsonObject:
    window = node.get("window")
    if not isinstance(window, dict):
        raise ClientError("cashshop_window_unavailable", "现金商城窗口缺少布局观察。", {"window": node})
    return window


def _rect(window: JsonObject, key: str = "game_rect") -> JsonObject:
    rect = window.get(key)
    if not isinstance(rect, dict):
        raise ClientError("cashshop_layout_unavailable", "现金商城窗口缺少可点击矩形。", {"window": window})
    for edge in ("left", "top", "right", "bottom"):
        if type(rect.get(edge)) is not int:
            raise ClientError("cashshop_layout_unavailable", "现金商城窗口矩形不完整。", {"window": window})
    return rect


def _origin(state: JsonObject, kind: str) -> tuple[int, int]:
    layout = state.get("layout")
    if not isinstance(layout, dict):
        raise ClientError("cashshop_layout_unavailable", "现金商城观察缺少绘制原点。", {"cashshop": state})
    origin = layout.get(kind)
    if not isinstance(origin, dict) or type(origin.get("left")) is not int or type(origin.get("top")) is not int:
        raise ClientError("cashshop_layout_unavailable", "现金商城绘制原点不完整。", {"layout": layout})
    return cast(int, origin["left"]), cast(int, origin["top"])


def _button(window: JsonObject, control_id: int) -> JsonObject:
    buttons = window.get("buttons")
    if not isinstance(buttons, list):
        raise ClientError("cashshop_layout_unavailable", "现金商城窗口缺少按钮观察。", {"window": window})
    matches = [button for button in buttons if isinstance(button, dict) and button.get("control_id") == control_id]
    if len(matches) != 1:
        raise ClientError(
            "cashshop_layout_unavailable", "未能唯一定位商城窗口按钮。", {"control_id": control_id, "window": window}
        )
    button = matches[0]
    for key in ("layout_x", "layout_y", "width", "height"):
        if type(button.get(key)) is not int:
            raise ClientError("cashshop_layout_unavailable", "商城按钮矩形不完整。", {"button": button})
    return button


def _button_center(window: JsonObject, control_id: int) -> tuple[int, int]:
    button = _button(window, control_id)
    return (
        cast(int, button["layout_x"]) + cast(int, button["width"]) // 2,
        cast(int, button["layout_y"]) + cast(int, button["height"]) // 2,
    )


def _click(backend: Backend, x: int, y: int) -> None:
    win32_input.cashshop_click(backend, x, y)


def _category(state: JsonObject) -> int | None:
    grid = state.get("grid")
    value = grid.get("category_candidate") if isinstance(grid, dict) else None
    return value if type(value) is int else None


def _subcategory(state: JsonObject) -> int | None:
    grid = state.get("grid")
    value = grid.get("subcategory_candidate") if isinstance(grid, dict) else None
    return value if type(value) is int else None


def _page(state: JsonObject) -> int | None:
    grid = state.get("grid")
    value = grid.get("page_zero_candidate") if isinstance(grid, dict) else None
    return value if type(value) is int else None


def _balances(state: JsonObject) -> tuple[int, int, int]:
    grid = state.get("grid")
    if not isinstance(grid, dict) or grid.get("balance_checksums_valid") is not True:
        raise ClientError("cashshop_balance_unavailable", "现金商城余额观察不可用。", {"cashshop": state})
    values: list[int] = []
    for key in ("nx_credit", "maple_point", "nx_prepaid"):
        value = grid.get(key)
        if type(value) is not int or value < 0:
            raise ClientError("cashshop_balance_unavailable", "现金商城余额数值无效。", {"key": key, "cashshop": state})
        values.append(value)
    return values[0], values[1], values[2]


def _capacity(backend: Backend, inventory_type: int) -> int:
    report = cast(JsonObject, backend.read("inventory", "--type", str(inventory_type)))
    if report.get("native_values_valid") is not True or report.get("unavailable"):
        raise ClientError(
            "inventory_unavailable", "目标背包栏位容量不可用。", {"inventory_type": inventory_type, "inventory": report}
        )
    capacities = report.get("capacities")
    value = capacities.get(str(inventory_type)) if isinstance(capacities, dict) else None
    if type(value) is not int or value <= 0:
        raise ClientError(
            "inventory_unavailable",
            "目标背包栏位容量数值无效。",
            {"inventory_type": inventory_type, "capacities": capacities},
        )
    return value


# 进入/退出商城和服务器回包期间，原版观察通道可能短暂繁忙或超时；这些错误按暂时性处理。
_TRANSIENT_OBSERVATION_ERRORS = {
    "native_observation_timeout",
    "native_observation_busy",
    "native_observation_not_ready",
    "native_observation_unavailable",
    "native_observation_invalid",
    "observation_unavailable",
}


def _observe_retry(backend: Backend, *, timeout: float = 5.0) -> JsonObject:
    until = time.monotonic() + timeout
    while True:
        try:
            return _observe(backend)
        except ClientError as error:
            if error.code not in _TRANSIENT_OBSERVATION_ERRORS or time.monotonic() >= until:
                raise
            time.sleep(0.05)


def _wait(backend: Backend, predicate, *, timeout: float, interval: float = 0.05) -> JsonObject:
    until = time.monotonic() + timeout
    last_error: ClientError | None = None
    while True:
        try:
            state = _observe(backend)
        except ClientError as error:
            if error.code not in _TRANSIENT_OBSERVATION_ERRORS:
                raise
            state = None
            last_error = error
        if state is not None and predicate(state):
            return state
        if time.monotonic() >= until:
            if last_error is not None and state is None:
                raise last_error
            raise ClientError("cashshop_not_confirmed", "现金商城页面未出现预期变化，未自动重放。", {"cashshop": state})
        time.sleep(interval)


def _open_if_needed(backend: Backend, *, timeout: float) -> tuple[JsonObject, bool]:
    state = _observe_retry(backend)
    if _count(state, "grid_count") == 1:
        return state, False
    if _count(state, "modal_count") != 0 or _count(state, "notice_count") != 0:
        raise ClientError("cashshop_blocked", "现金商城有未处理的确认窗或提示窗。", {"cashshop": state})
    _bridge(backend).cashshop_open()
    state = _wait(backend, lambda current: _count(current, "grid_count") == 1, timeout=timeout)
    return state, True


def _require_clean(state: JsonObject) -> JsonObject:
    if _count(state, "grid_count") != 1:
        raise ClientError("cashshop_not_open", "现金商城商品页不在场。", {"cashshop": state})
    if _count(state, "modal_count") != 0 or _count(state, "notice_count") != 0:
        raise ClientError("cashshop_blocked", "现金商城有未处理的确认窗或提示窗。", {"cashshop": state})
    _balances(state)
    return _window(state, "grid")


def _select_category(backend: Backend, category: int, *, timeout: float = 20.0) -> JsonObject:
    state = _observe(backend)
    if _category(state) == category:
        return state
    left, top = _origin(state, "tabs")
    order = [category] + [index for index in range(len(CATEGORY_TAB_OFFSETS)) if index != category]
    for index in order:
        observed = _category(state)
        if observed is not None and observed == category:
            return state
        if 0 <= index < len(CATEGORY_TAB_OFFSETS):
            _click(backend, left + CATEGORY_TAB_OFFSETS[index], top + CATEGORY_TAB_ROW_OFFSET)
        until = time.monotonic() + min(timeout, 1.5)
        while time.monotonic() < until:
            time.sleep(0.05)
            state = _observe(backend)
            if _category(state) == category:
                return state
    raise ClientError(
        "cashshop_category_not_selected", "未能在现金商城选中目标分类页签。", {"category": category, "cashshop": state}
    )


def _select_subcategory(backend: Backend, category: int, subcategory: int, *, timeout: float = 20.0) -> JsonObject:
    state = _observe(backend)
    if _subcategory(state) == subcategory:
        return state
    left, top = _origin(state, "tabs")
    candidates: list[int] = []
    calibrated = SUBCATEGORY_CENTERS.get(category)
    if calibrated is not None and subcategory < len(calibrated):
        candidates.append(calibrated[subcategory])
    candidates.extend(offset for offset in range(4, 500, 6) if offset not in candidates)
    for offset in candidates:
        observed = _subcategory(state)
        if observed is not None and observed == subcategory:
            return state
        _click(backend, left + offset, top + SUBCATEGORY_ROW_OFFSET)
        until = time.monotonic() + min(timeout, 1.0)
        while time.monotonic() < until:
            time.sleep(0.05)
            state = _observe(backend)
            if _subcategory(state) == subcategory:
                return state
    raise ClientError(
        "cashshop_subcategory_not_selected",
        "未能在现金商城选中目标子分类。",
        {"category": category, "subcategory": subcategory, "cashshop": state},
    )


def _matching_item(state: JsonObject, sn: int, item_id: int | None) -> JsonObject | None:
    grid = state.get("grid")
    entries = grid.get("items") if isinstance(grid, dict) else None
    if not isinstance(entries, list):
        return None
    matches = [
        item
        for item in entries
        if isinstance(item, dict)
        and item.get("sn_candidate") == sn
        and (item_id is None or item.get("item_id_candidate") == item_id)
    ]
    return matches[0] if len(matches) == 1 else None


def _find_item(backend: Backend, sn: int, item_id: int | None) -> tuple[JsonObject, JsonObject]:
    state = _observe_retry(backend)
    item = _matching_item(state, sn, item_id)
    if item is not None:
        return state, item
    start = _page(state)
    if start is None:
        raise ClientError("cashshop_page_unavailable", "现金商城页码观察不可用。", {"cashshop": state})
    # 商品页支持 Page_Down 翻页并循环；回到起始页即表示已覆盖全部页。
    visited = {start}
    for _ in range(PAGE_MAX_STEPS):
        win32_input.cashshop_key(backend, VK_PAGE_DOWN)
        state = _wait(backend, lambda current: _page(current) is not None, timeout=2.0)
        item = _matching_item(state, sn, item_id)
        if item is not None:
            return state, item
        page = _page(state)
        if page is None:
            raise ClientError("cashshop_page_unavailable", "现金商城页码观察不可用。", {"cashshop": state})
        if page in visited:
            break
        visited.add(page)
    raise ClientError(
        "cashshop_item_not_found",
        "目标商品不在当前分类页内，未购买。",
        {"sn": sn, "item_id": item_id, "cashshop": state},
    )


def _pet_only_warning(notice: JsonObject) -> bool:
    # 两种提示都用 6/7 按钮。只比对“这些装备只有宠物能用。还想购买吗？”正文，
    # 原版指针在边框上，不读窗口之外的区域；任何其他文本仍按重复购买提示拒绝。
    window = _window_of(notice, "window")
    rect = window.get("root_rect")
    if (window.get("vtables") != ["0xb3bb24", "0xb3bad8", "0xb3bad4"] or window.get("width") != 506
        or window.get("height") != 116 or not isinstance(rect, dict)
        or type(rect.get("left")) is not int or type(rect.get("top")) is not int
        or rect["left"] < 0 or rect["top"] < 0):
        return False
    crop = f"188x34+{rect['left']+38}+{rect['top']+26}"
    try:
        content = subprocess.run(["import","-silent","-window","root","-crop",crop,"-depth","8","rgb:-"],
            env=dict(os.environ,DISPLAY=":97"),check=True,capture_output=True,timeout=2).stdout
    except (OSError, subprocess.SubprocessError):
        return False
    return hashlib.sha256(content).hexdigest() == "e765695967467bcdfde78a07ce6c4baa7bdf38a49e63f9f379f931919c36a192"


def _wait_modal(backend: Backend, sn: int, item_id: int | None, price: int, *,
                timeout: float, guard: PurchaseGuard | None = None) -> tuple[JsonObject, JsonObject]:
    until = time.monotonic() + timeout
    warned = False
    while True:
        state = _observe_retry(backend)
        if guard:
            guard(state, "dialog")
        if _count(state, "modal_count") == 1:
            modal = _window(state, "modal")
            items = modal.get("items")
            if (isinstance(items, list) and len(items) == 1 and isinstance(items[0], dict)
                    and items[0].get("sn_candidate") == sn
                    and (item_id is None or items[0].get("item_id_candidate") == item_id)
                    and items[0].get("price_candidate") == price
                    and items[0].get("secure_value_checksum_valid") is True):
                return state, modal
            _cancel_modal(backend, modal)
            raise ClientError("cashshop_modal_mismatch", "购买确认窗商品与目标不一致，已取消，未确认购买。",
                              {"sn": sn, "item_id": item_id, "price": price, "modal": modal})
        if _count(state, "notice_count") == 1:
            notice = _window(state, "notice")
            controls = _notice_controls(_window_of(notice, "window"))
            if {6, 7} <= controls:
                if guard:
                    if not warned and controls == {6, 7} and item_id and item_id // 10000 == 180:
                        # 窗口已登记的首帧还没画出正文。只等本次窗口，不重放商品按钮。
                        deadline = time.monotonic() + 1.5
                        matched = _pet_only_warning(notice)
                        while not matched and time.monotonic() < deadline:
                            time.sleep(0.1)
                            matched = _pet_only_warning(notice)
                        fresh = _observe_retry(backend)
                        guard(fresh, "buy")
                        if fresh.get("notice") != notice or _count(fresh,"modal_count"):
                            raise ClientError("cashshop_notice_changed", "配饰提示已变化，不继续操作。")
                        if matched and _pet_only_warning(notice):
                            warned = True
                            _click_notice_control(backend, notice, 6)
                            _wait(backend, lambda page: _count(page,"notice_count")==0, timeout=2)
                            continue
                    if controls == {6, 7}:
                        _click_notice_control(backend, notice, 7)
                        _wait(backend, lambda page: _count(page, "notice_count") == 0, timeout=2.0)
                    raise ClientError("cashshop_duplicate", "出现重复购买提示，未确认购买。")
                # “该道具已存在。真要买道具吗？”重复购买确认窗：确定后进入标准购买确认。
                _click_notice_control(backend, notice, 6)
                time.sleep(0.3)
            elif controls == {1}:
                # 单按钮信息提示窗（服务器拒绝或普通提示）：关闭后按成交未确认处理。
                _click_notice_control(backend, notice, 1)
                raise ClientError("cashshop_purchase_rejected", "购买按钮点击后出现服务器提示，未进入确认窗，未购买。",
                                  {"sn": sn, "item_id": item_id})
            else:
                raise ClientError("cashshop_modal_not_confirmed", "购买按钮点击后出现未识别的提示窗，未继续确认。",
                                  {"sn": sn, "item_id": item_id, "notice": notice})
            state = None
        if time.monotonic() >= until:
            raise ClientError("cashshop_modal_not_confirmed", "购买按钮点击后确认窗未出现，未继续确认。",
                              {"sn": sn, "item_id": item_id})
        if state is not None and _count(state, "modal_count") == 0 and _count(state, "notice_count") == 0:
            time.sleep(0.1)


def _notice_controls(window: JsonObject) -> set[int]:
    buttons = window.get("buttons")
    if not isinstance(buttons, list):
        return set()
    return {cast(int, button["control_id"]) for button in buttons
            if isinstance(button, dict) and type(button.get("control_id")) is int}


def _click_notice_control(backend: Backend, notice: JsonObject, control_id: int) -> None:
    window = _window_of(notice, "window")
    rect = _rect(window)
    x, y = _button_center(window, control_id)
    _click(backend, cast(int, rect["left"]) + x, cast(int, rect["top"]) + y)


def _cancel_modal(backend: Backend, modal: JsonObject) -> None:
    window = _window_of(modal, "window")
    rect = _rect(window)
    x, y = _button_center(window, 2)
    _click(backend, cast(int, rect["left"]) + x, cast(int, rect["top"]) + y)


def _dismiss_notice(backend: Backend, *, timeout: float = 5.0, wait: float = 0.0,
                    guard: PurchaseGuard | None = None) -> bool:
    """关闭服务器提示窗；wait 为等待提示窗出现的宽限时间。"""
    until_appear = time.monotonic() + wait
    while True:
        try:
            state = _observe(backend)
        except ClientError as error:
            if error.code not in _TRANSIENT_OBSERVATION_ERRORS:
                raise
            if time.monotonic() >= until_appear:
                return True
            time.sleep(0.05)
            continue
        if _count(state, "notice_count") == 1:
            break
        if time.monotonic() >= until_appear:
            return True
        time.sleep(0.05)
    notice = _window(state, "notice")
    window = _window_of(notice, "window")
    if guard:
        guard(state, "paid")
        if _notice_controls(window) != {1}:
            return False
    rect = _rect(window)
    x, y = _button_center(window, 1)
    _click(backend, cast(int, rect["left"]) + x, cast(int, rect["top"]) + y)
    until = time.monotonic() + timeout
    while time.monotonic() < until:
        time.sleep(0.05)
        try:
            if _count(_observe(backend), "notice_count") == 0:
                return True
        except ClientError as error:
            if error.code not in _TRANSIENT_OBSERVATION_ERRORS:
                raise
    return False


def _settle_purchase(backend: Backend, *, credit_before: int, timeout: float = 12.0,
                     dismiss_timeout: bool = True) -> tuple[JsonObject, int]:
    """等待点券余额变化；这是与服务器回包对应的成交证据，不把确认点击本身当成交。"""
    until = time.monotonic() + timeout
    while True:
        try:
            state = _observe(backend)
        except ClientError as error:
            if error.code not in _TRANSIENT_OBSERVATION_ERRORS:
                raise
            state = None
        if state is not None:
            credit, _, _ = _balances(state)
            if credit != credit_before:
                return state, credit
        if time.monotonic() >= until:
            if dismiss_timeout:
                _dismiss_notice(backend, timeout=2.0, wait=1.0)
            raise ClientError(
                "cashshop_purchase_not_confirmed",
                "确认点击后点券余额未变化，成交未确认，未自动重试。",
                {"credit_before": credit_before},
            )
        time.sleep(0.1)


def _exit_button(backend: Backend, state: JsonObject) -> tuple[int, int]:
    bottom = _window(state, "bottom")
    window = _window_of(bottom, "window")
    buttons = window.get("buttons")
    exits = (
        [button for button in buttons if isinstance(button, dict) and button.get("control_id") == 1003]
        if isinstance(buttons, list)
        else []
    )
    if len(exits) != 1:
        raise ClientError("cashshop_layout_unavailable", "未能唯一定位商城 EXIT 按钮。", {"buttons": buttons})
    left, top = _origin(state, "bottom")
    return left + cast(int, exits[0]["layout_x"]) + cast(int, exits[0]["width"]) // 2, top + cast(
        int, exits[0]["layout_y"]
    ) + cast(int, exits[0]["height"]) // 2


def open_shop(backend: Backend, *, timeout: float = 20.0) -> JsonObject:
    """原生进入现金商城并确认商品页出现。"""
    state, opened = _open_if_needed(backend, timeout=timeout)
    return {"opened": True, "already_open": not opened, "cashshop": state}


def close_shop(backend: Backend, *, timeout: float = 20.0,
               before_exit: Callable[[JsonObject], None] | None = None) -> JsonObject:
    """点击商城 EXIT（Return to Game）并确认回到游戏场景。"""
    state = _observe_retry(backend)
    if _count(state, "grid_count") == 0:
        return {"closed": True, "already_closed": True, "cashshop": state}
    if _count(state, "modal_count") != 0 or _count(state, "notice_count") != 0:
        raise ClientError(
            "cashshop_close_blocked", "现金商城有未处理的确认窗或提示窗，未点击 EXIT。", {"cashshop": state}
        )
    x, y = _exit_button(backend, state)
    if before_exit:
        before_exit(state)
    _click(backend, x, y)
    _wait(backend, lambda current: _count(current, "grid_count") == 0, timeout=timeout)
    bridge = _bridge(backend)
    until = time.monotonic() + timeout
    while True:
        try:
            snapshot = bridge.snapshot()
        except ClientError as error:
            if error.code not in {"stale_bridge_state", "bridge_unavailable"} or time.monotonic() >= until:
                raise
            time.sleep(0.1)
            continue
        if snapshot.get("ready") is True:
            return {
                "closed": True,
                "already_closed": False,
                "cashshop": _observe(backend),
                "character": snapshot.get("character"),
            }
        if time.monotonic() >= until:
            raise ClientError(
                "cashshop_exit_not_confirmed", "EXIT 点击后未确认角色回到游戏场景，未自动重放。", {"bridge": snapshot}
            )
        time.sleep(0.1)


def _derive_category(sn: int) -> tuple[int, int]:
    if sn <= 0:
        raise ClientError("cashshop_invalid_target", "商品 SN 无效。", {"sn": sn})
    category, subcategory = sn // 10_000_000, (sn // 100_000) % 100
    if not 1 <= category < len(CATEGORY_TAB_OFFSETS) or not 0 <= subcategory <= 99:
        raise ClientError("cashshop_unsupported_target", "商品 SN 不落在可在商城页签内定位的分类。", {"sn": sn})
    return category, subcategory


def _catalog_candidates(backend: Backend, item_id: int) -> list[JsonObject]:
    """从本客户端 Etc.wz/Commodity.img 只读解析该 ItemId 的候选 SN。"""
    try:
        resources = load_resources(backend.root)
        root = resources.game_data / "Etc"
        image = ImgDirectory(root / "Commodity.img", single_file=True)
        tree, _ = image.read_tree((), canvases="none", reference_root=root)
    except (ClientError, OSError) as error:
        raise ClientError(
            "cashshop_catalog_unavailable",
            "本客户端商品静态资料不可用，未解析候选 SN。",
            {"item_id": item_id, "reason": str(error)},
        ) from error
    if tree is None:
        raise ClientError("cashshop_catalog_unavailable", "本客户端缺少商品静态资料。", {"item_id": item_id})
    candidates = []
    for child in tree:
        record: dict[str, int] = {}
        for element in child:
            if element.tag == "long" and element.get("name") and element.get("value"):
                record[cast(str, element.get("name"))] = int(cast(str, element.get("value")))
        if record.get("ItemId") != item_id or record.get("SN", 0) <= 0:
            continue
        candidates.append(
            {
                "sn": record["SN"],
                "item_id": item_id,
                "price": record.get("Price", 0),
                "on_sale": record.get("OnSale", 0) == 1,
            }
        )
    candidates.sort(key=lambda candidate: (not candidate["on_sale"], cast(int, candidate["price"]), candidate["sn"]))
    return candidates[:MAX_CANDIDATES]


def expansion_price(sn: int | None) -> int:
    if sn is None:
        return 0
    for item_id, expansion_sn, price, _ in EXPANSIONS.values():
        if expansion_sn == sn:
            return price
    return 0


def _plan_blockers(state: JsonObject, price: int, *, reserve: int) -> list[str]:
    blockers: list[str] = []
    if _count(state, "grid_count") != 1:
        blockers.append("cashshop_closed")
        return blockers
    if _count(state, "modal_count") != 0:
        blockers.append("modal_present")
    if _count(state, "notice_count") != 0:
        blockers.append("notice_present")
    credit, _, _ = _balances(state)
    if credit < price + reserve:
        blockers.append("insufficient_cash")
    return blockers


def _dry_run(
    backend: Backend, *, sn: int | None, item_id: int | None, capacity_type: int | None, reserve: int = 0
) -> JsonObject:
    state = _observe_retry(backend)
    requested: JsonObject = {"sn": sn, "item_id": item_id}
    if capacity_type is not None:
        requested["type"] = capacity_type
    if _count(state, "grid_count") != 1:
        return {
            "dry_run": True,
            "input_dispatched": False,
            "state": "cashshop_closed",
            "requested": requested,
            "blockers": ["cashshop_closed"],
            "cashshop": state,
        }
    price = expansion_price(sn)
    visible: JsonObject | None = None
    if sn is not None:
        entries = (state.get("grid") or {}).get("items") if isinstance(state.get("grid"), dict) else None
        matches = (
            [entry for entry in entries if isinstance(entry, dict) and entry.get("sn_candidate") == sn]
            if isinstance(entries, list)
            else []
        )
        if len(matches) == 1:
            visible = matches[0]
            if type(visible.get("price_candidate")) is int:
                price = cast(int, visible["price_candidate"])
            if item_id is None and type(visible.get("item_id_candidate")) is int:
                item_id = cast(int, visible["item_id_candidate"])
    elif item_id is not None:
        candidates = _catalog_candidates(backend, item_id)
        requested["candidates"] = cast(JsonValue, candidates)
        if candidates:
            sn = cast(int, candidates[0]["sn"])
            price = cast(int, candidates[0]["price"])
    blockers = _plan_blockers(state, price, reserve=reserve)
    if capacity_type is not None:
        if visible and visible.get("price_candidate") != expansion_price(sn):
            blockers.append("price_mismatch")
        if _capacity(backend, capacity_type) + EXPANSION_SLOTS > SLOT_LIMIT:
            blockers.append("capacity_limit")
    category, subcategory = _derive_category(sn) if sn is not None else (None, None)
    return {
        "dry_run": True,
        "input_dispatched": False,
        "state": "checked" if not blockers else "blocked",
        "requested": requested,
        "target": {"sn": sn, "item_id": item_id, "price": price, "category": category, "subcategory": subcategory},
        "visible_on_current_page": visible,
        "blockers": blockers,
        "balancing": {"capacity_type": capacity_type},
        "cashshop": state,
    }


def _purchase(
    backend: Backend, *, sn: int, item_id: int | None, capacity_type: int | None, keep_open: bool,
    guard: PurchaseGuard | None = None, reserve: int = 0,
) -> JsonObject:
    capacity_before = _capacity(backend, capacity_type) if capacity_type is not None else None
    if capacity_before is not None and capacity_before + EXPANSION_SLOTS > SLOT_LIMIT:
        raise ClientError(
            "cashshop_capacity_limit", "再扩 8 格将超出背包容量上限，未购买。",
            {"inventory_type": capacity_type, "before": capacity_before, "limit": SLOT_LIMIT},
        )
    # 购宠由调用方定位原页，禁止重新扫描。扩容即使有托管检查也须自行定位商品。
    positioned = guard is not None and capacity_type is None
    state, opened_by_cli = (_observe_retry(backend), False) if positioned else _open_if_needed(backend, timeout=20.0)
    _require_clean(state)
    if not positioned:
        category, subcategory = _derive_category(sn)
        _select_category(backend, category)
        _select_subcategory(backend, category, subcategory)
        _find_item(backend, sn, item_id)
        # 分类/子分类/翻页点击后给客户端留出命中区域刷新时间，再确认目标仍在当前页。
        time.sleep(0.25)
        state = _observe_retry(backend)
        _require_clean(state)
    if guard:
        guard(state, "buy")
    confirmed = _matching_item(state, sn, item_id)
    if confirmed is None:
        raise ClientError(
            "cashshop_item_not_found", "目标商品在点击前不再位于当前页，未购买。", {"sn": sn, "item_id": item_id}
        )
    item = confirmed
    observed_item_id = item.get("item_id_candidate")
    if type(observed_item_id) is not int:
        raise ClientError("cashshop_item_unverified", "目标商品缺少 ItemId 观察，未购买。", {"item": item})
    item_id = observed_item_id
    price = item.get("price_candidate")
    if item.get("secure_value_checksum_valid") is not True or type(price) is not int or price <= 0:
        raise ClientError("cashshop_item_unverified", "目标商品身份或售价校验未通过，未购买。", {"item": item})
    if capacity_type is not None:
        expected = expansion_price(sn)
        if price != expected:
            raise ClientError(
                "cashshop_price_mismatch", "扩容商品售价与静态资料不一致，未点击购买。",
                {"expected": expected, "observed": price},
            )
    credit_before, point_before, prepaid_before = _balances(state)
    if credit_before < price + reserve:
        raise ClientError(
            "cashshop_insufficient_cash", "点券可用余额不足，未点击购买。",
            {"price": price, "nx_credit": credit_before, "reserve": reserve},
        )
    slot = item.get("slot")
    if type(slot) is not int or not 0 <= slot < 10:
        raise ClientError("cashshop_layout_unavailable", "目标商品槽位无效，未点击购买。", {"item": item})
    window = _window_of(_window(state, "grid"), "window")
    buy_control = 2000 + slot * 3
    buy_button = _button(window, buy_control)
    if buy_button.get("enabled") is not True:
        raise ClientError(
            "cashshop_purchase_disabled", "目标商品的购买按钮不可用，未购买。",
            {"sn": sn, "item_id": item_id, "control_id": buy_control},
        )
    grid_left, grid_top = _origin(state, "grid")
    x, y = _button_center(window, buy_control)
    _click(backend, grid_left + x, grid_top + y)
    state, modal = _wait_modal(backend, sn, item_id, price, timeout=8.0, guard=guard)
    if capacity_type is not None and _balances(state) != (credit_before, point_before, prepaid_before):
        _cancel_modal(backend, modal)
        raise ClientError("cashshop_balance_changed", "确认扩容前余额已变化，已取消，未付款。")
    modal_window = _window_of(modal, "window")
    modal_rect = _rect(modal_window)
    confirm_x, confirm_y = _button_center(modal_window, 1)
    if guard:
        try:
            guard(state, "confirm")
        except ClientError as error:
            # 扩格在确认前撤销授权或栏位改变时，不能把付款窗留给下一次操作。
            if capacity_type is not None and error.code in ("management_disabled", "management_unavailable", "capacity_changed"):
                current = _observe_retry(backend)
                guard(current, "dialog")
                if (_count(current, "modal_count") == 1 and _count(current, "notice_count") == 0
                        and current.get("modal") == modal):
                    _cancel_modal(backend, modal)
                    _wait(backend, lambda page: _count(page, "modal_count") == 0, timeout=2)
            raise
    _click(backend, cast(int, modal_rect["left"]) + confirm_x, cast(int, modal_rect["top"]) + confirm_y)
    result_state, credit_after = _settle_purchase(backend, credit_before=credit_before, dismiss_timeout=not guard)
    _, point_after, prepaid_after = _balances(result_state)
    if point_after != point_before or prepaid_after != prepaid_before:
        raise ClientError(
            "cashshop_payment_mismatch",
            "购买后非点券余额发生变化，结果未知，未重放。",
            {
                "point_before": point_before,
                "point_after": point_after,
                "prepaid_before": prepaid_before,
                "prepaid_after": prepaid_after,
            },
        )
    delta = credit_before - credit_after
    if delta != price:
        raise ClientError(
            "cashshop_purchase_not_confirmed",
            "点券余额变化与商品价格不一致，成交未确认，未重放。",
            {"price": price, "delta": delta, "credit_before": credit_before, "credit_after": credit_after},
        )
    capacity_after = _capacity(backend, capacity_type) if capacity_type is not None else None
    if capacity_before is not None and capacity_after != capacity_before + EXPANSION_SLOTS:
        raise ClientError(
            "cashshop_capacity_not_confirmed",
            "点券已扣但目标背包栏位未增加 8 格，结果未知，未重放。",
            {"inventory_type": capacity_type, "before": capacity_before, "after": capacity_after},
        )
    if guard:
        guard(result_state, "paid")
    notice_dismissed = _dismiss_notice(backend, wait=2.0, guard=guard)
    if not notice_dismissed:
        raise ClientError(
            "cashshop_notice_not_dismissed",
            "购买已成交，但商城提示窗未关闭，未继续退出商城。",
            {"sn": sn, "item_id": item_id, "price": price},
        )
    closed = False
    if not keep_open:
        close_shop(backend)
        closed = True
    report: JsonObject = {
        "status": "purchased",
        "sn": sn,
        "item_id": item_id,
        "price": price,
        "opened_by_cli": opened_by_cli,
        "closed": closed,
        "cash": {"before": credit_before, "after": credit_after},
        "capacity": None
        if capacity_before is None
        else {"inventory_type": capacity_type, "before": capacity_before, "after": capacity_after},
    }
    if closed:
        report["cashshop"] = _observe(backend)
    return report


def expand(
    backend: Backend, item_type: str, *, dry_run: bool, keep_open: bool, reserve: int = 0,
    guard: PurchaseGuard | None = None,
) -> JsonObject:
    """购买一份扩容并保留 reserve 点券。guard 在 buy、dialog、confirm、paid 时复核。

    confirm 仅在付款点击前调用一次；等待弹窗的 dialog 和成交后关闭提示的 paid 可重复。
    """
    product = EXPANSIONS.get(item_type)
    if product is None:
        raise ClientError("usage", "扩容类型无效。", {"type": item_type})
    if reserve < 0:
        raise ClientError("usage", "扩容保留点券不能为负数。")
    item_id, sn, _, capacity_type = product
    if dry_run:
        return _dry_run(backend, sn=sn, item_id=item_id, capacity_type=capacity_type, reserve=reserve)
    return _purchase(
        backend, sn=sn, item_id=item_id, capacity_type=capacity_type, keep_open=keep_open, reserve=reserve, guard=guard
    )


def buy(backend: Backend, *, sn: int | None, item: int | None, dry_run: bool, keep_open: bool) -> JsonObject:
    """按 SN 或 ItemId 购买任意商城商品；只核对点券差额与窗口状态。"""
    if sn is not None and item is not None:
        raise ClientError("usage", "--sn 与 --item 只能指定一项。")
    if sn is None and item is None:
        raise ClientError("usage", "购买需要 --sn 或 --item。")
    if item is not None:
        candidates = _catalog_candidates(backend, item)
        if not candidates:
            raise ClientError("cashshop_item_not_found", "本客户端商品资料中没有该 ItemId。", {"item_id": item})
        if dry_run:
            return _dry_run(backend, sn=cast(int, candidates[0]["sn"]), item_id=item, capacity_type=None)
        disabled: ClientError | None = None
        last_error: ClientError | None = None
        for candidate in candidates:
            try:
                return _purchase(backend, sn=cast(int, candidate["sn"]), item_id=item, capacity_type=None,
                                 keep_open=keep_open)
            except ClientError as error:
                if error.code == "cashshop_purchase_disabled":
                    disabled = error
                    continue
                if error.code not in {"cashshop_item_not_found", "cashshop_category_not_selected",
                                      "cashshop_subcategory_not_selected"}:
                    raise
                last_error = error
        if disabled is not None:
            raise ClientError("cashshop_purchase_disabled", "候选 SN 的购买按钮都不可用，未购买。",
                              {"item_id": item, "reason": disabled.details})
        raise ClientError("cashshop_item_not_found", "候选 SN 都未能定位到在售商品，未购买。",
                          {"item_id": item, "last_error": last_error.details if last_error else None})
    if dry_run:
        return _dry_run(backend, sn=sn, item_id=None, capacity_type=None)
    return _purchase(backend, sn=sn, item_id=None, capacity_type=None, keep_open=keep_open)
