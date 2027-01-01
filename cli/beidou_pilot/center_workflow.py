"""脚本中心节点。执行一次当前页面的输入，不决定是否继续翻页、重试或清理。"""

from collections.abc import Callable
from typing import TYPE_CHECKING, cast

from . import script_center
from .bot_management import require_management
from .errors import ClientError, JsonObject
from .ui_workflow import Operation

if TYPE_CHECKING:
    from .quick_service import _Service


def _closed(page: JsonObject) -> bool:
    # 原生观察无 CUITalk 时 dialog_open 可能为 null，需三个独立来源都确认关闭。
    return page.get("dialog_open") is False or (
        page.get("dialog_open") is None
        and page.get("script_dialog_open") is False
        and page.get("focused_talk_dialog_open") is False
        and page.get("registered_talk_dialog_open") is False
        and page.get("registered_talk_count") == 0
    )


def _text(page: JsonObject) -> str:
    return "".join("".join(cast(list[str], page["lines"])).split())


def focused_center(page: JsonObject) -> bool:
    address, focus = page.get("dialog_address"), page.get("focused_window")
    return (
        bool(address)
        and page.get("dialog_open") is True
        and page.get("npc_id") == script_center.SCRIPT_CENTER_NPC_ID
        and page.get("focused_talk_dialog_open") is True
        and page.get("registered_talk_count") in (0, 1)
        and isinstance(focus, dict)
        and focus.get("address") == address
        and focus.get("type_name") == "CUITalk"
    )


def _option(page: JsonObject, index: int) -> JsonObject:
    found = [item for item in cast(list[JsonObject], page["choices"]) if item["link_id"] == index]
    if page["dialog_type"] != 4 or len(found) != 1:
        raise ClientError("choice_unavailable", "当前页面没有唯一的目标选项。", {"lines": page["lines"]})
    return found[0]


def open_center(service: "_Service") -> Operation[JsonObject]:
    def open_once(dialog: JsonObject) -> None:
        if not _closed(dialog) or service.backend.read("shop").get("open") is not False:
            raise ClientError("window_blocked", "对话或商店未确认关闭。")
        require_management(service.bot_root, *service.modules)
        service.bridge.script_center("open")

    return Operation(
        "center_open",
        lambda: service.backend.read("dialog"),
        lambda page: page.get("dialog_open") is True and page.get("npc_id") == script_center.SCRIPT_CENTER_NPC_ID,
        open_once,
        ("script_center_not_confirmed", "脚本中心对话页未出现，未自动重放。"),
    )


def page_changed(previous: JsonObject, page: JsonObject, *, reward_result: bool) -> bool:
    if page.get("dialog_open") is not True or not page.get("lines") or page["lines"] == previous["lines"]:
        return False
    # 转职页首帧正文可能先于按钮布局；领奖结果正文可先核实，关窗再定位按钮。
    return (reward_result and page.get("dialog_type") == 0) or not any(
        b.get("layout_x") == b.get("layout_y") == 0 for b in cast(list[JsonObject], page["buttons"])
    )


def page_operation(
    step: str,
    previous: JsonObject,
    observe: Callable[[], JsonObject],
    perform: Callable[[JsonObject], None],
    *,
    closing: bool = False,
    reward_result: bool = False,
) -> Operation[JsonObject]:
    """对话内点击和背包双击共用页面后验条件，不以消息投递为成功。"""
    return Operation(
        step,
        observe,
        _closed if closing else lambda page: page_changed(previous, page, reward_result=reward_result),
        perform,
        ("reward_receipt_unconfirmed", "未确认发奖结果页，未重发领取。")
        if reward_result
        else ("page_not_confirmed", "未确认脚本中心页面切换。"),
    )


def job_selection(service: "_Service", menu: JsonObject, before: int, job: int) -> Operation[tuple[JsonObject, int]]:
    def observe() -> tuple[JsonObject, int]:
        page = service.backend.read("dialog")
        current = service.check()["character"]
        assert current is not None
        after = current["job"]
        service.result.update(after=after)
        if after not in (before, job):
            raise ClientError("job_not_confirmed", "未确认目标职业和转职对话结束。")
        return page, after

    def reached(state: tuple[JsonObject, int]) -> bool:
        page, after = state
        return (_closed(page) and after == job) or (
            page.get("dialog_open") is True and page.get("lines") != menu["lines"]
        )

    def select(state: tuple[JsonObject, int]) -> None:
        service._dispatch_click(state[0], link=job, commit=True)

    return Operation("job_select", observe, reached, select, ("job_not_confirmed", "未确认目标职业和转职对话结束。"))
