"""脚本中心的签到与单档在线奖励。只核对现有脚本的奖励，不根据本机时钟推断可领状态。"""

import re
from typing import cast

from .backend import Backend
from .errors import ClientError, JsonObject
from .quick_service import _run, _Service, _text

# 开发服 1.12：分钟 → 金币、点券。顺序也是固定选项编号。
_REWARDS = {
    10: (10_000, 0),
    30: (50_000, 1_000),
    60: (100_000, 1_000),
    120: (150_000, 3_000),
    240: (200_000, 4_000),
    360: (400_000, 5_000),
    480: (500_000, 6_000),
}
TIERS = tuple(_REWARDS)


def _require_consumable_slot(service: _Service) -> None:
    # 签到先登记再发物品；只要求消耗栏还有一格，不核验奖励物品本身。
    report = service.backend.read("inventory")
    service.check()
    if (
        report.get("native_values_valid") is not True
        or report.get("instance_id") != service.source["instance_id"]
        or cast(JsonObject, report["client"])["run_id"] != service.source["run_id"]
    ):
        raise ClientError("inventory_unavailable", "无法核对当前角色的背包。")
    capacity = cast(dict[str, int], report["capacities"]).get("2")
    items = cast(list[JsonObject], report["items"])
    if not capacity or not isinstance(items, list):
        raise ClientError("inventory_unavailable", "消耗栏容量未知。")
    if sum(item.get("inventory_type") == 2 for item in items) >= capacity:
        raise ClientError("inventory_full", "消耗栏没有空位，未提交每日签到。")


def _daily(service: _Service) -> str:
    _require_consumable_slot(service)
    home, _, _ = service.center()
    page = service.advance(home, 1, "每日签到", commit=True)
    text = _text(page)
    if page["dialog_type"] != 0 or page["choices"] or text not in ("签到成功", "您已经签到过了，请明天再来"):
        raise ClientError("receipt_changed", "未识别每日签到结果。", {"lines": page["lines"]})
    service.close(page, verified=True)
    if text != "签到成功":
        return "already_claimed"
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
    gain, credit = _REWARDS[tier]
    if mesos + gain > 2_147_483_647 or cash + credit > 2_147_483_647:
        service.close(menu, verified=True)
        raise ClientError("reward_overflow", "当前余额无法完整接收在线奖励。")
    offer = service.select_link(menu, TIERS.index(tier), step="online_tier")
    # 只确认页面对应本档和领取询问，不再解析具体奖励清单。
    offer_text = _text(offer)
    if (
        offer["dialog_type"] != 1
        or offer["choices"]
        or f"【{_duration(tier)}】在线奖励列表" not in offer_text
        or "是否领取奖励" not in offer_text
    ):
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
    if receipt["dialog_type"] != 0 or receipt["choices"] or not text:
        raise ClientError("receipt_changed", "在线奖励结果页不可确认。", {"lines": receipt["lines"]})
    # 只确认游戏给出了领取结果；具体物品和数量不作为成功条件。
    service.close(receipt, verified=True)
    return "claimed"


def claim_daily(backend: Backend, *, request_id: str | None = None) -> JsonObject:
    return _run(backend, request_id, _daily, module="rewards", reward="daily")


def claim_online(backend: Backend, *, tier: int, request_id: str | None = None) -> JsonObject:
    if tier not in TIERS:
        raise ClientError("usage", "未知在线奖励档位。")
    result = _run(backend, request_id, lambda service: _online(service, tier), module="rewards", reward="online")
    return {**result, "tier": tier}
