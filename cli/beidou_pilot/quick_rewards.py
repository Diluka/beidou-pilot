"""脚本中心的签到与单档在线奖励。只核对现有脚本的奖励，不根据本机时钟推断可领状态。"""

import re
from typing import cast

from . import quick_service
from .backend import Backend
from .engines.inventory import InventoryItem
from .errors import ClientError, JsonObject
from .quick_service import _run, _Service, _text

_BOOK = 2430033
_NOTE = 4310000
# 开发服 1.12：分钟 → 金币、点券、北斗卫星指导书、绝对音感。顺序也是固定选项编号。
_REWARDS = {
    10: (10_000, 0, 5, 0),
    30: (50_000, 1_000, 10, 0),
    60: (100_000, 1_000, 15, 0),
    120: (150_000, 3_000, 20, 0),
    240: (200_000, 4_000, 25, 1),
    360: (400_000, 5_000, 30, 2),
    480: (500_000, 6_000, 35, 3),
}
TIERS = tuple(_REWARDS)


def _inventory(service: _Service, *, signing: bool = False) -> tuple[int, int]:
    # inventory 默认读取消耗栏和其他栏，实际奖励可能合入已有物品堆。
    report = service.backend.read("inventory")
    service.check()
    if (
        report.get("native_values_valid") is not True
        or report.get("instance_id") != service.source["instance_id"]
        or report.get("scene_generation") != service.source["scene_generation"]
        or cast(JsonObject, report["client"])["run_id"] != service.source["run_id"]
    ):
        raise ClientError("inventory_unavailable", "无法核对当前角色的背包。")
    items = cast(list[InventoryItem], report["items"])
    if signing:
        # 每日签到先登记，再发物品，不像在线奖励会先 canHold。满栏时不冒险猜测堆叠上限。
        capacity = cast(dict[str, int], report["capacities"]).get("2")
        if not capacity:
            raise ClientError("inventory_unavailable", "消耗栏容量未知。")
        if sum(item["inventory_type"] == 2 for item in items) >= capacity:
            raise ClientError("inventory_full", "消耗栏没有空位，未提交每日签到。")
    counts = {_BOOK: 0, _NOTE: 0}
    for item in items:
        item_id = item["item_id"]
        if item_id in counts:
            quantity = item["quantity"]
            if quantity is None or quantity <= 0 or item["inventory_type"] != item_id // 1_000_000:
                raise ClientError("inventory_unavailable", "无法核对奖励物品的数量或栏位。")
            counts[item_id] += quantity
    return counts[_BOOK], counts[_NOTE]


def _daily(service: _Service) -> str:
    before, _ = _inventory(service, signing=True)
    service.result.update(item="北斗卫星指导书", item_id=_BOOK, quantity_before=before)
    home, _, _ = service.center()
    page = service.advance(home, 1, "每日签到", commit=True)
    text = _text(page)
    if page["dialog_type"] != 0 or page["choices"] or text not in ("签到成功", "您已经签到过了，请明天再来"):
        raise ClientError("receipt_changed", "未识别每日签到结果。", {"lines": page["lines"]})
    service.close(page, verified=True)
    if text != "签到成功":
        return "already_claimed"

    # 成功提示比发放调用早，只重读背包，不能再点签到。
    def read_books() -> int:
        after, _ = _inventory(service)
        service.result.update(quantity_after=after)
        if after not in (before, before + 1):
            raise ClientError("reward_mismatch", "签到成功提示与北斗卫星指导书增量不符。")
        return after

    service.flow.wait_for(
        "daily_books",
        read_books,
        lambda after: after == before + 1,
        wait=quick_service._WAIT,
        failure=("reward_mismatch", "签到成功提示与北斗卫星指导书增量不符。"),
    )
    service.result.update(quantity=1)
    return "claimed"


def _duration(tier: int) -> str:
    return f"{tier}分钟" if tier < 60 else f"{tier // 60}小时"


def _online_menu(service: _Service, home: JsonObject) -> tuple[JsonObject, int, list[int]]:
    page = service.advance(home, 2, "在线奖励", step="online_menu")
    if page["dialog_type"] == 0 and _text(page) == "在线奖励正在初始化中，请稍后再试...":
        service.close(page, verified=True)
        raise ClientError("reward_initializing", _text(page), {"lines": page["lines"]})
    lines = ["".join(line.split()) for line in cast(list[str], page["lines"])]
    times = [line for line in lines if line.startswith("今日已累积在线：")]
    clock = (
        re.fullmatch(r"今日已累积在线：(?:([0-9]+)天)?(?:([0-9]+)小时)?(?:([0-9]+)分钟)?", times[0])
        if len(times) == 1
        else None
    )
    if not clock or not any(clock.groups()):
        raise ClientError("online_time_unavailable", "未能核对今日累计在线时长。", {"lines": page["lines"]})
    days, hours, minutes = (int(part or 0) for part in clock.groups())
    total = days * 1440 + hours * 60 + minutes
    if hours >= 24 or minutes >= 60:
        raise ClientError("online_time_unavailable", "在线时长格式不符。", {"lines": page["lines"]})

    # 已领档没有链接，但其余链接仍使用原编号。不可按当前可见选项的相对顺序点选。
    rows = [line for line in lines if "】在线奖励" in line]
    claimed: list[int] = []
    expected = []
    for index, tier in enumerate(TIERS):
        label = f"【{_duration(tier)}】在线奖励"
        if index < len(rows) and rows[index] == "已领" + label:
            claimed.append(tier)
        else:
            expected.append((index, ("领取" if total >= tier else "查看") + label))
    choices = [
        (item["link_id"], "".join(cast(str, item["text"]).split())) for item in cast(list[JsonObject], page["choices"])
    ]
    if (
        len(rows) != len(TIERS)
        or any(rows[index] != text for index, text in expected)
        or choices != expected
        or page["dialog_type"] != (4 if expected else 0)
    ):
        raise ClientError("online_menu_changed", "在线奖励档位、状态与可选链接不符。", {"lines": page["lines"]})
    service.result.update(online_minutes=total, claimed_tiers=claimed)
    return page, total, claimed


def _online(service: _Service, tier: int) -> str:
    home, mesos, cash = service.center()
    service.result.update(mesos_before=mesos, cash_before=cash)
    menu, total, claimed = _online_menu(service, home)
    if tier in claimed:
        service.close(menu, verified=True)
        return "already_claimed"
    if total < tier:
        service.close(menu, verified=True)
        raise ClientError("insufficient_time", "在线时长不足。", {"lines": menu["lines"]})
    gain, credit, books, notes = _REWARDS[tier]
    if mesos + gain > 2_147_483_647 or cash + credit > 2_147_483_647:
        service.close(menu, verified=True)
        raise ClientError("reward_overflow", "当前余额无法完整接收在线奖励。")
    try:
        old_books, old_notes = _inventory(service)
    except ClientError:
        service.close(menu, verified=True)
        raise
    offer = service.select_link(menu, TIERS.index(tier), step="online_tier")
    # 金币名称由图标绘制，原生文本只投影乘号和数额。其他物品有具体名称。
    rewards = (
        f"×{gain}"
        + (f"点券×{credit}" if credit else "")
        + f"北斗卫星指导书×{books}"
        + (f"绝对音感×{notes}" if notes else "")
    )
    question = f"【{_duration(tier)}】在线奖励列表{rewards}你已满足领取条件，是否领取奖励？"
    if offer["dialog_type"] != 1 or offer["choices"] or _text(offer) != question:
        raise ClientError("offer_changed", "在线奖励确认页与指定档位不符。", {"lines": offer["lines"]})
    service.check_balance(offer, mesos)
    receipt = service.submit_reward(offer)
    text = _text(receipt)
    if receipt["dialog_type"] == 0 and text.startswith("背包空间不足，无法兑换以下物品："):
        service.result.update(
            reason="inventory_full",
            message="\n".join(cast(list[str], receipt["lines"])),
            details={"lines": receipt["lines"]},
        )
        service.close(receipt, verified=True)
        return "rejected"
    if receipt["dialog_type"] != 0 or receipt["choices"] or text != rewards:
        raise ClientError("receipt_changed", "在线奖励发放清单与确认页不符。", {"lines": receipt["lines"]})
    home, after, current_cash = service.reopen_after_reward(receipt)
    service.result.update(mesos_after=after, cash_after=current_cash)
    verified, _, current = _online_menu(service, home)
    service.close(verified, verified=True, rechecked_menu=True)
    new_books, new_notes = _inventory(service)
    service.result.update(
        quantity_before=old_books, quantity_after=new_books, notes_before=old_notes, notes_after=new_notes
    )
    if (
        set(current) != {*claimed, tier}
        or (after - mesos, current_cash - cash, new_books - old_books, new_notes - old_notes) != _REWARDS[tier]
    ):
        raise ClientError("reward_mismatch", "在线奖励领取标记、余额或物品增量与本档不符。")
    return "claimed"


def claim_daily(backend: Backend, *, request_id: str | None = None) -> JsonObject:
    return _run(backend, request_id, _daily, module="rewards", reward="daily")


def claim_online(backend: Backend, *, tier: int, request_id: str | None = None) -> JsonObject:
    if tier not in TIERS:
        raise ClientError("usage", "未知在线奖励档位。")
    result = _run(backend, request_id, lambda service: _online(service, tier), module="rewards", reward="online")
    return {**result, "tier": tier}
