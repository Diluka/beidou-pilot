"""脚本中心的单次服务。调用方持有 control；只用当前对话的窗口消息点击，不直发选择包。"""

from collections.abc import Callable
import os
import re
import time
from typing import cast
import uuid

from . import dialogs, script_center
from .backend import Backend
from .bot_management import bot_root, require_management
from .bot_package import is_agent_manager
from .bridge import BridgeClient, BridgeSnapshot, require_input_idle
from .center_workflow import (
    _closed,
    _option,
    _text,
    focused_center,
    job_selection,
    open_center,
    page_changed,
    page_operation,
)
from .control_lease import CHARACTER_ENV
from .errors import ClientError, JsonObject
from .teleport_catalog import DESTINATIONS, destination_for
from .ui_workflow import Operation, Outcome, Workflow

_CATEGORIES = ("BOSS地图", "练级地图", "城镇地图", "活动跳跳坐牢地图")
_WAIT = 20.0
# 主控的 quick 命令预算为 150 秒；包含开窗和逐页点击，留出最后一次原生读取和返回时间。
_TRAVEL_BUDGET = 135.0
_TRAVEL_TRANSIENT = {
    "stale_bridge_state",
    "native_observation_timeout",
    "native_observation_busy",
    "native_observation_not_ready",
    "observation_unavailable",
    "backend_failed",
}
_CAMERA_WAIT = 3.0
_REWARD_CLOSE_WAIT = 1.5
# 脚本中心刚打开或翻页后，焦点与布局可能晚几拍才稳定；只在派发点击前有限等待。
_DIALOG_SETTLE = 5.0
_UNCONFIRMED = ("script_center_not_confirmed", "script_center_publish_failed")


def reward_map_blocked(map_id: object) -> bool:
    """组队任务关内地图不允许发起或提交签到和在线奖励。"""
    return isinstance(map_id, int) and (
        103000800 <= map_id <= 103000805
        or map_id == 103000890
        or 922010000 <= map_id <= 922011100
    )


# 脚本中心的选项文字与客户端职业名不完全一致，例如 110 在此页显示为“勇士”。
_JOB_MENU = {
    0: {100: "战士", 200: "法师", 300: "弓箭手", 400: "飞侠", 500: "海盗"},
    100: {110: "勇士", 120: "准骑士", 130: "枪战士"},
    200: {210: "法师(火,毒)", 220: "法师(冰,雷)", 230: "牧师"},
    300: {310: "猎手", 320: "弩弓手"},
    400: {410: "刺客", 420: "侠客"},
    500: {510: "拳手", 520: "火枪手"},
}
for _first in _JOB_MENU[0]:
    for _second in _JOB_MENU[_first]:
        _JOB_MENU[_second] = {_second + 1: "我要进行3转"}
        _JOB_MENU[_second + 1] = {_second + 2: "我要进行4转"}


def _choice_labels(page: JsonObject) -> list[tuple[int, str]]:
    return [(cast(int, c["link_id"]), cast(str, c["text"])) for c in cast(list[JsonObject], page["choices"])]


def _button_ids(page: JsonObject) -> list[int]:
    return [cast(int, b["control_id"]) for b in cast(list[JsonObject], page["buttons"])]


def _travel_page(page: JsonObject) -> bool:
    return (
        focused_center(page)
        and (page["registered_talk_count"] == 1 or page.get("script_dialog_open") is True)
        and page.get("dialog_type") == 4
        and bool(page.get("lines"))
        and bool(page.get("choices"))
    )


class _Service:
    def __init__(self, backend: Backend, request_id: str) -> None:
        self.backend = backend
        self.bot_root = bot_root(backend.root)
        self.bridge = BridgeClient(backend.root, backend.name, backend.instance)
        self.result: JsonObject = {"request_id": request_id}
        self.flow = Workflow(self.result, self._before_input)
        self.sent = False
        self.reward_reset_at: int | None = None

    def bind(self, module: str) -> None:
        self.modules: tuple[str, ...] = (module,)
        if module not in ("paid_travel", "gacha"):
            require_management(self.bot_root, module)
        self.source = self.bridge.snapshot()
        character = self.source["character"]
        if not self.source["ready"] or not character or self.source["map_id"] is None:
            raise ClientError("character_unavailable", "当前角色或地图未知。")
        self.cid = character["id"]
        self.result.update(character_id=self.cid, before=self.source["map_id"])
        if (
            module == "rewards"
            and self.result.get("reward") in ("daily", "online")
            and reward_map_blocked(self.source["map_id"])
        ):
            raise ClientError("party_quest_map", "组队任务地图内不领取奖励。")
        if module == "gacha":
            # 无托管开关：只允许原角色、原主控对本张券的显式交接。入口另核对独占租约。
            script = self.source.get("script")
            if (
                os.environ.get("BEIDOU_HANDOFF_FROM") != self.result["request_id"]
                or os.environ.get(CHARACTER_ENV) != str(self.cid)
                or not script
                or not is_agent_manager(script)
                or script["id"] != self.result["request_id"]
                or script["status"] != "completed"
                or script.get("return_reason") != "agent_handoff"
                or not script["control_released"]
            ):
                raise ClientError("gacha_handoff_invalid", "未确认本次抽奖的主控交接。")
            match script.get("return_value"):
                case {"kind": "agent_operation", "operation": {"kind": "gacha"}, "resume": {"kind": "gacha"}}:
                    return
            raise ClientError("gacha_handoff_invalid", "未确认本次抽奖的单券操作。")
        # 传送拒绝也需携带原角色，监督进程才能核实未消费并续启主控。
        if module in ("paid_travel", "manuals", "expand"):
            script = self.source.get("script")
            # 只继承同一请求、同一操作的主控授权，独立快捷操作不受上次任务影响。
            if script and script["id"] == self.result["request_id"] and is_agent_manager(script):
                match module, script.get("return_value"):
                    case "paid_travel", {"resume": {"kind": "follow_travel"}}:
                        self.modules += ("party", "travel")
                    case "manuals", {"operation": {"kind": "redeem"}, "resume": {"kind": "supply"}}:
                        self.modules += ("restock",)
                    case "expand", {"operation": {"kind": "expand"}, "resume": {"kind": "supply"}}:
                        self.modules += ("restock",)
            if module == "paid_travel":
                require_management(self.bot_root, *self.modules)

    def check(self, *, arrival: bool = False) -> BridgeSnapshot:
        require_input_idle(self.bridge, self.source["instance_id"], self.source["run_id"])
        state = self.bridge.snapshot()
        character = state["character"]
        if (
            state["pid"] != self.source["pid"]
            or state["instance_id"] != self.source["instance_id"]
            or state["run_id"] != self.source["run_id"]
            or (character and character["id"] != self.cid)
            or (state["ready"] and not character)
        ):
            raise ClientError("identity_changed", "脚本中心事务的客户端或角色已变化。")
        if (
            self.modules[0] == "rewards"
            and self.result.get("reward") in ("daily", "online")
            and not self.sent
            and reward_map_blocked(state.get("map_id"))
        ):
            raise ClientError("party_quest_map", "组队任务地图内不领取奖励。")
        if not arrival and (
            not state["ready"]
            or self.modules[0] not in ("manuals", "expand", "gacha", "rewards")
            and (
                state["scene_generation"] != self.source["scene_generation"]
                or state["map_id"] != self.source["map_id"]
            )
        ):
            raise ClientError("scene_changed", "脚本中心事务的场景已变化。")
        return state

    def _before_input(self) -> None:
        self.check()

    def read_dialog(self, *, bound: JsonObject | None = None) -> JsonObject:
        # 只把传送的临时缺读交给当前观察节点等待，空样本既非关窗，也不满足翻页。
        try:
            page = self.backend.read("dialog")
        except ClientError as error:
            if self.modules[0] != "paid_travel" or error.code not in _TRAVEL_TRANSIENT:
                raise
            return {}
        if self.modules[0] != "paid_travel":
            return page
        if bound is not None and (
            _closed(page)
            or any(
                page.get(k) is not None and page[k] != bound.get(k) for k in ("dialog_address", "npc_id", "dialog_type")
            )
        ):
            raise ClientError("dialog_changed", "传送窗口或对话类型已变化，未点击。")
        if _closed(page):
            return page
        if page.get("dialog_open") is not True or page.get("npc_id") is None:
            return {}
        if page["npc_id"] == script_center.SCRIPT_CENTER_NPC_ID and (
            not page.get("dialog_address")
            or page.get("dialog_type") is None
            or (page["dialog_type"] == 4 and (not page.get("lines") or not page.get("choices")))
        ):
            return {}
        return page

    def mesos(self) -> int:
        wallet = self.backend.read("character")
        amount = wallet.get("mesos")
        if (
            wallet.get("character_id") != self.cid
            or wallet.get("mesos_checksum_valid") is not True
            or type(amount) is not int
            or amount < 0
        ):
            raise ClientError("wallet_unavailable", "未读到同一角色的金币。")
        return amount

    def check_balance(self, page: JsonObject, mesos: int) -> None:
        try:
            if self.mesos() != mesos:
                raise ClientError("wallet_changed", "页面金币与角色余额不符。")
        except ClientError:
            # 自动领奖失败也要交还角色。只尝试结束本事务已核实、仍聚焦且未变化的页面。
            if self.reward_reset_at is not None:
                self.close(page, verified=True)
            raise

    def _start_center(self, *, settle_camera: bool = False) -> JsonObject:
        # 仅传送能从已有菜单开始；转职前还需两次相同的镜头观察。
        previous = None

        def observe() -> tuple[JsonObject, bool]:
            nonlocal previous
            dialog = self.read_dialog()
            if self.modules[0] == "paid_travel" and not dialog:
                return dialog, False
            if not _closed(dialog) and not (self.modules[0] == "paid_travel" and _travel_page(dialog)):
                raise ClientError("window_blocked", "当前对话不能接续脚本中心操作。")
            if self.backend.read("shop").get("open") is not False:
                raise ClientError("window_blocked", "对话或商店未确认关闭。")
            self.check()
            viewport = dialog.get("camera_viewport")
            settled = not settle_camera or (viewport is not None and viewport == previous)
            previous = viewport
            return dialog, settled

        dialog, _ = self.flow.wait_for(
            "center_ready",
            observe,
            lambda state: state[1],
            wait=_DIALOG_SETTLE if self.modules[0] == "paid_travel" else _CAMERA_WAIT,
            interval=0.2,
            failure=("window_blocked", "未读到传送前对话，未打开脚本中心。")
            if self.modules[0] == "paid_travel"
            else ("camera_unsettled", "未确认转职前镜头停稳，未打开脚本中心。"),
        )
        opened = self.flow.ensure(open_center(self), initial=Outcome(dialog, 0), wait=_WAIT)
        page = opened.state
        if opened.attempts and (page["dialog_type"] != 4 or "BeiDou脚本中心" not in _text(page)):
            raise ClientError("center_changed", "脚本中心首页不匹配。", {"lines": page["lines"]})
        return page

    def center(self, *, settle_camera: bool = False) -> tuple[JsonObject, int, int]:
        page = self._start_center(settle_camera=settle_camera)
        balance = re.findall(r"当前点券：([0-9]+)当前抵用券：[0-9]+当前信用券：[0-9]+当前金币：([0-9]+)", _text(page))
        if len(balance) != 1:
            raise ClientError("center_changed", "脚本中心首页或余额不匹配。", {"lines": page["lines"]})
        cash, mesos = map(int, balance[0])
        self.check_balance(page, mesos)
        return page, mesos, cash

    @staticmethod
    def _reward_identity(sample: JsonObject) -> tuple[object, ...]:
        if not focused_center(sample):
            raise ClientError("dialog_changed", "未能确认本次领奖的唯一聚焦对话。")
        return sample["dialog_address"], sample["dialog_type"], sample["lines"], _choice_labels(sample)

    def _reward_layout(self, page: JsonObject, link: int | None, button: int | None) -> JsonObject:
        # 脚本中心首页有时先出现正文，按钮坐标随后才稳定。只重读同一页，不重发开窗或选择。
        original = self._reward_identity(page)
        controls = _button_ids(page)
        current = page

        def observe() -> tuple[JsonObject, bool]:
            nonlocal current, controls
            previous = current
            if self.backend.read("shop").get("open") is not False:
                raise ClientError("window_blocked", "商店未确认关闭，未点击领奖页面。")
            current = self.backend.read("dialog")
            self.check()
            if self._reward_identity(current) != original:
                raise ClientError("dialog_changed", "领奖窗口、正文或选项已变化，未点击。")
            buttons = cast(list[JsonObject], current["buttons"])
            # 原生采集期间子控件变动会暂时清空按钮表。空帧不点击，也不据此改绑其他按钮。
            ids = _button_ids(current)
            if len(set(ids)) != len(ids) or (ids and controls and ids != controls):
                raise ClientError("dialog_changed", "领奖窗口的按钮编号变化或不唯一，未点击。")
            if button == 6 and ids and sorted(ids) != [2, 6, 7]:
                raise ClientError("offer_changed", "在线奖励确认页的按钮与是、否、结束不符。")
            controls = controls or ids
            if link is not None:
                located = _option(current, link).get("game_rect") is not None
            else:
                located = any(
                    b["control_id"] == button and b["game_x"] is not None and b["game_y"] is not None for b in buttons
                )
            stable = (
                bool(buttons)
                and located
                and bool(current.get("game_rect"))
                and all(current[k] == previous.get(k) for k in ("game_rect", "buttons", "choices"))
                and not any(b.get("layout_x") == b.get("layout_y") == 0 for b in buttons)
            )
            return current, stable

        try:
            return self.flow.wait_for(
                "reward_layout",
                observe,
                lambda state: state[1],
                wait=_REWARD_CLOSE_WAIT,
                failure=("reward_layout_changed", "领奖页面布局尚未稳定，未点击。"),
            )[0]
        except ClientError as error:
            if (
                error.code == "reward_layout_changed"
                and button != 2
                and any(b["control_id"] == 2 for b in cast(list[JsonObject], current["buttons"]))
            ):
                self.close(current, verified=True)
            raise

    def _prepare_click(
        self,
        page: JsonObject,
        link: int | None,
        button: int | None,
        verify_result: Callable[[JsonObject], None] | None = None,
        *,
        allow_progress: bool = False,
    ) -> JsonObject:
        if self.reward_reset_at is not None and verify_result is None:
            return self._reward_layout(page, link, button)

        layout = page
        fields = ("dialog_open", "dialog_address", "npc_id", "dialog_type", "lines")

        def observe() -> tuple[JsonObject, bool]:
            nonlocal layout
            travel = self.modules[0] == "paid_travel"
            if travel and self.backend.read("shop").get("open") is not False:
                raise ClientError("window_blocked", "商店未确认关闭，未点击传送页面。")
            current = self.read_dialog(bound=page)
            if travel and _travel_page(current) and _choice_labels(current) != _choice_labels(page):
                if allow_progress and page_changed(page, current, reward_result=False):
                    # 只交回新的候选页，由传送流程独立核实；绝不把旧点击投到新页。
                    self.check()
                    return current, True
                raise ClientError("dialog_changed", "传送选项已变化，未点击。")
            if verify_result:
                verify_result(current)
                if current["buttons"] != page["buttons"]:
                    raise ClientError("reward_layout_changed", "关窗按钮布局尚未稳定，未点击。")
            focused = (
                _travel_page(current)
                if travel
                else (
                    current.get("focused_talk_dialog_open") is True and current.get("registered_talk_count") in (0, 1)
                )
            )
            if not focused or any(current.get(k) != page.get(k) for k in fields):
                return current, False
            stable = current["choices"] == layout["choices"] and current["buttons"] == layout["buttons"]
            # 转职、传送的首帧坐标可能已过时。只更新同页同选项的布局，下一帧稳定后才使用新坐标。
            if (
                not stable
                and self.modules[0] in ("advance", "paid_travel")
                and _choice_labels(current) == _choice_labels(page)
                and _button_ids(current) == _button_ids(page)
            ):
                layout = current
            return current, stable

        return self.flow.wait_for(
            "center_layout",
            observe,
            lambda state: state[1],
            wait=0 if verify_result else _DIALOG_SETTLE,
            failure=("dialog_changed", "点击前对话、焦点或布局发生变化。"),
        )[0]

    def _dispatch_click(
        self,
        current: JsonObject,
        *,
        link: int | None = None,
        button: int | None = None,
        commit: bool = False,
    ) -> None:
        """只定位刚经流程复核的目标并点击一次；不翻下一页、不清理、不等待。"""
        if link is not None:
            rect = _option(current, link).get("game_rect")
            if not isinstance(rect, dict):
                raise ClientError("layout_unavailable", "选项没有游戏内矩形。")
            x = (cast(int, rect["left"]) + cast(int, rect["right"])) // 2
            y = (cast(int, rect["top"]) + cast(int, rect["bottom"])) // 2
        else:
            buttons = [b for b in cast(list[JsonObject], current["buttons"]) if b["control_id"] == button]
            if len(buttons) != 1 or buttons[0]["game_x"] is None or buttons[0]["game_y"] is None:
                raise ClientError("button_unavailable", "没有唯一且可定位的目标按钮。", {"button": button})
            x = cast(int, buttons[0]["game_x"]) + cast(int, buttons[0]["width"]) // 2
            y = cast(int, buttons[0]["game_y"]) + cast(int, buttons[0]["height"]) // 2
        # 长列表含滚动区外的布局项，不能把它们当作当前可点击的目标。
        bounds = cast(dict[str, int] | None, current.get("game_rect"))
        if not bounds or not (bounds["left"] <= x < bounds["right"] and bounds["top"] <= y < bounds["bottom"]):
            raise ClientError("target_offscreen", "目标不在当前对话窗口内。")
        # 在线奖励确认会把打开菜单时的领取标记写回当天。原生点击有效期为两秒，
        # 这段时间内即将重置或已经跨日时，只结束旧页，不能替新的一天提交。
        if commit and self.reward_reset_at is not None and time.time() + 2 >= self.reward_reset_at:
            raise ClientError("reward_day_changed", "奖励即将重置或已跨日，未提交领取。")
        # 事务中途关闭托管时，不再推进菜单或提交，仍允许核实后的关窗清理。
        if commit or link is not None or button == 8193:
            require_management(self.bot_root, *self.modules)
        try:
            self.bridge.script_center("click", x=x, y=y)
        except ClientError as error:
            # 最终点击的发布或回执不明也可能已经发奖，不得把它报告为未提交。
            if commit and error.code in _UNCONFIRMED:
                self.sent = True
            raise
        self.sent |= commit

    def click(
        self,
        page: JsonObject,
        *,
        link: int | None = None,
        button: int | None = None,
        commit: bool = False,
        verify_result: Callable[[JsonObject], None] | None = None,
    ) -> None:
        current = self._prepare_click(page, link, button, verify_result)
        self.check()
        try:
            self._dispatch_click(current, link=link, button=button, commit=commit)
        except ClientError as error:
            if (
                self.reward_reset_at is not None
                and not verify_result
                and button != 2
                and error.code in ("target_offscreen", "reward_day_changed")
            ):
                self.close(current, verified=True)
            raise

    def submit_reward(self, page: JsonObject, *, link: int | None = None) -> JsonObject:
        return self.turn_page(
            page,
            link=link,
            button=6 if link is None else None,
            commit=True,
            step="daily_sign" if link is not None else "reward_submit",
        )

    def turn_page(
        self,
        page: JsonObject,
        *,
        step: str,
        link: int | None = None,
        button: int | None = None,
        commit: bool = False,
        closing: bool = False,
    ) -> JsonObject:
        return self._page_outcome(page, step=step, link=link, button=button, commit=commit, closing=closing).state

    def _page_outcome(
        self,
        page: JsonObject,
        *,
        step: str,
        link: int | None = None,
        button: int | None = None,
        commit: bool = False,
        closing: bool = False,
    ) -> Outcome[JsonObject]:
        menu = self.modules[0] == "paid_travel" and not commit and not closing
        current = self._prepare_click(page, link, button, allow_progress=menu)
        started = 0.0
        latest = current

        def click_once(bound: JsonObject) -> None:
            nonlocal started
            self._dispatch_click(bound, link=link, button=button, commit=commit)
            started = time.monotonic()

        def observe() -> JsonObject:
            nonlocal latest
            latest = self._observe_page(page, started, closing=closing, reward_result=commit)
            return latest

        # 用原页判断是否已经翻页；只有仍在原页时才按复核后的布局输入。
        node = page_operation(step, page, observe, click_once, closing=closing, reward_result=commit)
        wait = min(_WAIT, _REWARD_CLOSE_WAIT) if closing and self.reward_reset_at else _WAIT
        try:
            # 领取回执丢失仍可能已经发奖，只等结果，不重发。
            return self.flow.ensure(
                node, initial=Outcome(current, 0), wait=wait, observe_on_error=_UNCONFIRMED if commit else ()
            )
        except ClientError as error:
            if error.code == "page_not_confirmed":
                error.details["lines"] = latest.get("lines")
            if (
                self.reward_reset_at is not None
                and button != 2
                and error.code in ("target_offscreen", "reward_day_changed")
            ):
                self.close(current, verified=True)
            raise

    def advance(
        self, page: JsonObject, link: int, label: str, *, commit: bool = False, step: str = "center_select"
    ) -> JsonObject:
        if _option(page, link)["text"] != label:
            raise ClientError("choice_changed", "选项编号与名称不匹配。", {"lines": page["lines"]})
        if commit:
            return self.submit_reward(page, link=link)
        return self.select_link(page, link, step=step)

    def select_link(self, page: JsonObject, link: int, *, step: str = "center_select") -> JsonObject:
        # 在线奖励的首页入口和选档只翻页。丢回执时不能重发，也不能让尚未过期的点击落到下一页。
        try:
            return self.turn_page(page, step=step, link=link)
        except ClientError as error:
            if self.result.get("reward") != "online":
                raise
            if error.code == "script_center_rejected":
                # 原生桥明确未发送选择，只复核并结束原页，关窗失败不覆盖拒绝原因。
                self.close(page, verified=True, rejected_selection=True)
                raise
            if error.code not in _UNCONFIRMED:
                raise
            deadline = error.details.get("deadline_ms")
            remaining = deadline / 1000 - time.time() if type(deadline) is int else 2.0
            if remaining > 2:
                raise  # 超过原生请求的最长有效期，时钟或回执异常，不能确认上一请求失效。
            if remaining > 0:
                time.sleep(remaining)
            resolved = self.wait_page(page, lost_selection=error)
            # 已核实翻页，丢失的选择回执不再是阻断。
            if self.result.get("workflow") is error.details.get("workflow"):
                self.result.pop("workflow", None)
            return resolved

    def _observe_page(self, previous: JsonObject, started: float, *, closing: bool, reward_result: bool) -> JsonObject:
        page = self.read_dialog()
        if _closed(page):
            if closing:
                return page
            # 转职和传送翻页也会先销毁旧窗再显示下一页。沿用奖励菜单的一秒空窗，不补点。
            allow_gap = self.result.get("reward") or self.modules[0] in ("advance", "paid_travel")
            if not reward_result and (not allow_gap or time.monotonic() - started >= 1):
                raise ClientError("dialog_closed", "脚本中心已关闭，不接续后来打开的页面。")
            self.check()
        elif page.get("dialog_open") is True:
            if page.get("npc_id") != (previous["npc_id"] if closing else script_center.SCRIPT_CENTER_NPC_ID):
                raise ClientError("dialog_changed", "脚本中心已切换到其他对话。")
            if not closing and page.get("lines") != previous["lines"]:
                self.check()
        return page

    def wait_page(
        self,
        previous: JsonObject,
        *,
        closing: bool = False,
        reward_result: bool = False,
        lost_selection: ClientError | None = None,
    ) -> JsonObject:
        started = time.monotonic()
        unchanged = True
        page = previous

        def observe() -> JsonObject:
            nonlocal unchanged, page
            page = self._observe_page(previous, started, closing=closing, reward_result=reward_result)
            if lost_selection:
                self.check()
                if page.get("dialog_open") is True:
                    self._reward_identity(page)
                unchanged = unchanged and all(
                    page.get(k) == previous.get(k)
                    for k in ("dialog_open", "dialog_address", "npc_id", "dialog_type", "lines", "choices", "buttons")
                )
            return page

        budget = min(_WAIT, _REWARD_CLOSE_WAIT) if lost_selection or (closing and self.reward_reset_at) else _WAIT
        try:
            return self.flow.wait_for(
                "center_wait",
                observe,
                _closed if closing else lambda page: page_changed(previous, page, reward_result=reward_result),
                wait=budget,
                failure=("reward_receipt_unconfirmed", "未确认发奖结果页，未重发领取。")
                if reward_result
                else ("page_not_confirmed", "未确认脚本中心页面切换。"),
            )
        except ClientError as error:
            if error.code != "page_not_confirmed":
                raise
            if not lost_selection:
                error.details["lines"] = page.get("lines")
                raise
            # 一直认得原页才允许结束；空窗、换页后不再认领原页。
            if unchanged:
                self.close(previous, verified=True)
            raise lost_selection

    def _close_reward_result(self, receipt: JsonObject) -> None:
        # 原生 click 成功只代表投递。仅在本次领取的输入锁内，针对已核实的结果页重试关闭。
        address = receipt.get("dialog_address")
        if not address:
            raise ClientError("reward_dialog_changed", "未能绑定唯一的奖励结果窗口。")

        def check_page(page: JsonObject) -> None:
            focus = page.get("focused_window")
            if (
                page.get("dialog_open") is not True
                or page.get("dialog_address") != address
                or page.get("npc_id") != script_center.SCRIPT_CENTER_NPC_ID
                or page.get("dialog_type") != 0
                or page.get("choices") != []
                or page.get("lines") != receipt["lines"]
                or page.get("focused_talk_dialog_open") is not True
                or page.get("registered_talk_count") not in (0, 1)
                or not isinstance(focus, dict)
                or focus.get("address") != address
                or focus.get("type_name") != "CUITalk"
                or any(b["control_id"] not in (1, 2) for b in cast(list[JsonObject], page["buttons"]))
            ):
                raise ClientError("reward_dialog_changed", "奖励结果窗口或焦点已变化，未继续点击。")

        check_page(receipt)
        transition = False

        def observe() -> JsonObject:
            nonlocal transition
            current = self.backend.read("dialog")
            self.check()
            if not _closed(current):
                if current.get("dialog_open") is None and current.get("dialog_address") is None:
                    # 空帧后只等关闭，不能把重新出现的窗口当成本次结果页重试。
                    transition = True
                else:
                    check_page(current)
            return current

        def layout() -> tuple[JsonObject, int | None]:
            if self.backend.read("shop").get("open") is not False:
                raise ClientError("window_blocked", "商店未确认关闭，停止处理奖励结果页。")
            page = self.backend.read("dialog")
            self.check()
            if _closed(page):
                return page, None
            check_page(page)
            buttons = cast(list[JsonObject], page["buttons"])
            ids = [b["control_id"] for b in buttons]
            button = 1 if attempt < 3 and 1 in ids else 2
            if ids.count(button) != 1 or any(
                b.get("game_x") is None or b.get("game_y") is None or b.get("layout_x") == b.get("layout_y") == 0
                for b in buttons
            ):
                return page, None
            # 子控件在采集中可能移动。只对连续两帧一致的按钮投递。
            current = self.backend.read("dialog")
            check_page(current)
            if current["buttons"] != buttons:
                return current, None
            return current, button

        for attempt in range(1, 4):
            bound, button = self.flow.wait_for(
                "reward_close_layout",
                layout,
                lambda state: _closed(state[0]) or state[1] is not None,
                wait=_REWARD_CLOSE_WAIT,
                failure=("button_unavailable", "没有稳定、可定位的奖励结果页关闭按钮。"),
            )
            if _closed(bound):
                return

            def dismiss(current: JsonObject) -> None:
                self.result["close_attempts"] = attempt
                self._dispatch_click(current, button=button)

            node = Operation(
                "reward_close",
                observe,
                _closed,
                dismiss,
                ("reward_close_unconfirmed", "奖励结果窗口仍未关闭，未重发领取。"),
            )
            try:
                self._close_once(node, bound, previous=attempt - 1, wait=_REWARD_CLOSE_WAIT, observe_lost=True)
                return
            except ClientError as error:
                if error.code != "reward_close_unconfirmed" or transition or button == 2:
                    raise

    def _close_once(
        self, node: Operation[JsonObject], bound: JsonObject, *, previous: int, wait: float, observe_lost: bool
    ) -> None:
        # 本轮超时可能由流程决定重定位后收尾。仅把最终未恢复的失败交给 close 记录。
        attempt = Workflow({}, self._before_input)
        try:
            attempt.ensure(node, initial=Outcome(bound, 0), wait=wait, observe_on_error=())
        except ClientError as error:
            # 每轮重新定位，但属于同一关窗步骤。输入守卫拦截时本轮尝试为零。
            step = cast(JsonObject, error.details["workflow"])
            step["attempts"] = previous + cast(int, step["attempts"])
            if not observe_lost or error.code not in _UNCONFIRMED:
                raise
            # 点击回执丢失时等满原生请求有效期或确认已关，不能同时有两次关窗在途。
            try:
                attempt.wait_for(node.name, node.observe, node.reached, wait=2.0, failure=node.failure)
            except ClientError as observation:
                cast(JsonObject, observation.details["workflow"])["attempts"] = step["attempts"]
                raise

    def _close_reward_menu(self, page: JsonObject, *, retry: bool) -> None:
        original = self._reward_identity(page)
        transition = False

        def observe() -> JsonObject:
            nonlocal transition
            if not can_retry or transition:
                return self._observe_page(page, 0, closing=True, reward_result=False)
            current = self.backend.read("dialog")
            self.check()
            if not _closed(current):
                if current.get("dialog_open") is None and current.get("dialog_address") is None:
                    transition = True
                elif self._reward_identity(current) != original:
                    raise ClientError("dialog_changed", "在线奖励菜单已变化，未重试关窗。")
            return current

        def dismiss(current: JsonObject) -> None:
            self.bridge.script_center("close", dialog_seq=cast(int, current.get("seq")))

        node = Operation(
            "reward_menu_close", observe, _closed, dismiss, ("page_not_confirmed", "未确认脚本中心页面切换。")
        )
        for attempt in range(2 if retry else 1):
            # 只有全程认得原页，才可重新核验布局、绑定新的观察序号再关一次。
            can_retry = retry and attempt == 0
            current = self._reward_layout(page, None, 2)
            try:
                wait = _REWARD_CLOSE_WAIT if can_retry else min(_WAIT, _REWARD_CLOSE_WAIT)
                self._close_once(node, current, previous=attempt, wait=wait, observe_lost=retry)
                return
            except ClientError as error:
                if error.code != "page_not_confirmed" or not can_retry:
                    raise
                if transition:
                    # 空帧后只观察，不把随后出现的同名菜单当成原窗口重新投递。
                    self.wait_page(page, closing=True)
                    return

    def close(
        self,
        page: JsonObject,
        *,
        verified: bool = False,
        rejected_selection: bool = False,
        rechecked_menu: bool = False,
    ) -> None:
        bound_menu = rejected_selection or rechecked_menu
        try:
            if self.result.get("reward") and page["dialog_type"] == 0:
                self._close_reward_result(page)
                return
            if bound_menu:
                self._close_reward_menu(page, retry=rechecked_menu)
                return
            self.turn_page(page, step="center_close", button=1 if page["dialog_type"] == 0 else 2, closing=True)
        except ClientError as error:
            # 已有明确领取结论时，单独报告关窗失败，不让调用方误判为可以再领。
            # 选择与收尾可能都被拒绝，分别保留原因。
            reason = error.details.get("reason") if bound_menu and error.code == "script_center_rejected" else None
            self.result.update(close_error=reason or error.code)
            if "workflow" in error.details:
                self.result.setdefault("workflow", error.details["workflow"])
            if not verified:
                raise

    def reopen_after_reward(self, receipt: JsonObject) -> tuple[JsonObject, int, int]:
        self.close(receipt)
        # 开发服 NPCScriptManager.action 会刷新最后对话时间；Client.canClickNPC 要求严格超过 500 ms。
        # 仅在领取后重查余额前等待，避免首页请求被丢弃，不重发领取动作。
        time.sleep(0.6)
        return self.center()

    def claim(self) -> str:
        home, mesos, cash = self.center()
        self.result.update(mesos_before=mesos, cash_before=cash)
        offer = self.advance(home, 0, "新人福利", step="newbie_offer")
        text = _text(offer)
        if offer["dialog_type"] == 0 and text == "您已经领取了新手奖励了。每个角色限领一次。":
            self.close(offer, verified=True)
            return "already_claimed"
        reward = re.fullmatch(r"您确定要领取新手礼包吗？一个角色限领一次。获得奖励：([0-9]+)万金币([0-9]+)万点券", text)
        # 上游 sendAcceptDecline 发 0x0C，但 dev 实测 CUITalk 投影为 1（是、否、结束）。
        if offer["dialog_type"] != 1 or not reward or offer["choices"]:
            raise ClientError("offer_unavailable", "未见新人福利确认页。", {"lines": offer["lines"]})
        gain, credit = (int(value) * 10000 for value in reward.groups())
        if not gain or not credit or self.mesos() != mesos:
            raise ClientError("offer_changed", "奖励数值或角色余额异常。")
        # 服务端先记已领取，再发放；溢出后无法靠重试补领。
        if mesos + gain > 2_147_483_647 or cash + credit > 2_147_483_647:
            raise ClientError("reward_overflow", "当前余额无法完整接收奖励，未确认领取。")
        receipt = self.submit_reward(offer)
        expected = f"恭喜您获得：{reward[1]}万金币{reward[2]}万点券祝您游戏愉快！"
        if receipt["dialog_type"] != 0 or _text(receipt) != expected:
            raise ClientError("receipt_changed", "领取结果与确认页不符。", {"lines": receipt["lines"]})
        # 只重读首页余额，不再进入领取页。到账文字本身不能证明点券实际变化。
        home, after, current_cash = self.reopen_after_reward(receipt)
        self.result.update(mesos_after=after, cash_after=current_cash)
        if after - mesos != gain or current_cash - cash != credit:
            raise ClientError("reward_mismatch", "金币或点券变化与确认页不符。")
        self.close(home, verified=True)
        return "claimed"

    def change_job(self, job: int) -> str:
        actor = self.source["character"]
        assert actor is not None
        before = actor["job"]
        self.result.update(before=before, target=job)
        label = _JOB_MENU.get(before, {}).get(job)
        if not label:
            raise ClientError("invalid_job", "目标不是当前冒险家的下一转职业。")
        home, _, _ = self.center(settle_camera=True)
        guide = self.advance(home, 69, "快速转职", step="job_open")
        if guide["dialog_type"] != 0 or _text(guide) != "嗨，我是全职业转职官我可以帮助你快速转职哦~~！":
            raise ClientError("guide_changed", "未见转职官引导页。", {"lines": guide["lines"]})
        menu = self.turn_page(guide, button=8193, step="job_guide")
        if not _text(menu).startswith("你想转职为一名？") or _option(menu, job)["text"] != label:
            raise ClientError("choice_changed", "转职选项与目标不符。", {"lines": menu["lines"]})
        bound = self._prepare_click(menu, job, None)
        current = self.check()["character"]
        if not current or current["job"] != before:
            raise ClientError("job_changed", "选择前职业已变化。")
        page, after = self.flow.ensure(
            job_selection(self, menu, before, job),
            initial=Outcome((bound, before), 0),
            wait=_WAIT,
            observe_on_error=("script_center_not_confirmed",),
        ).state
        if _closed(page):
            return "changed"
        # 新手转职后可能直接弹出任务传话列表。仅在实际职业已匹配时结束该列表，
        # 不选其中的任务，也不把任意其他 NPC 页面当作转职成功。
        if (
            after == job
            and page.get("npc_id") == dialogs.TASK_DIALOG_PROXY
            and page.get("script_dialog_open") is False
            and page.get("dialog_type") == 4
            and cast(list[str], page["lines"])[:1] == ["冒险岛上有人要给你传话。"]
        ):
            self.close(page, verified=True)
            return "changed"
        if (
            page.get("npc_id") == script_center.SCRIPT_CENTER_NPC_ID
            and page.get("dialog_type") == 0
            and _text(page) == "你还没有满足转职条件！"
            and after == before
        ):
            self.result.update(reason="requirements_not_met", message=_text(page))
            self.close(page, verified=True)
            return "rejected"
        raise ClientError("receipt_changed", "转职结果页无法确认。", {"lines": page.get("lines")})

    def _wait_landing(self, destination: int, until: float, loading_until: float, state: BridgeSnapshot | None) -> str:
        # 仅在离开原场景或出现长帧后进入。换图加载、过期快照可多等一轮，绝不重新付费。
        while True:
            if state is not None:
                if (
                    state["ready"]
                    and state["map_id"] == destination
                    and state["scene_generation"] != self.source["scene_generation"]
                ):
                    self.result.update(map_id=destination)
                    return "arrived"
                if time.monotonic() >= (until if state["ready"] else loading_until):
                    raise ClientError("arrival_not_confirmed", "未确认换场到达目标地图。", {"map_id": state["map_id"]})
            time.sleep(0.05)
            try:
                state = self.check(arrival=True)
            except ClientError as error:
                if error.code not in _TRAVEL_TRANSIENT or time.monotonic() >= loading_until:
                    raise
                state = None

    def teleport(self, destination: int) -> str:
        deadline = time.monotonic() + _TRAVEL_BUDGET
        target = destination_for(destination)
        if target is None:
            raise ClientError("unknown_destination", "目标不在超级传送目录内。")
        if target.map_id == self.source["map_id"]:
            raise ClientError("already_there", "角色已在目标地图。")
        if target.requires_scroll:
            raise ClientError("target_offscreen", "目标不在城镇首屏，当前无法核对滚动后的选项，未打开菜单。")
        # 开窗或翻页回执也可能超时。请求目的地不代表实到，落点只由 _wait_landing 记录。
        self.result.update(destination=target.map_id)

        page = self._start_center()
        from_home = "BeiDou脚本中心" in _text(page)
        if from_home:
            page = self.advance(page, 71, "超级传送", step="teleport_menu")
        selected = False
        if _choice_labels(page) == list(enumerate(_CATEGORIES)):
            category = self._page_outcome(page, step="teleport_category", link=target.category_index)
            page, selected = category.state, category.attempts > 0
        elif from_home:
            raise ClientError("choice_changed", "未确认完整的传送分类。")
        text = "".join(cast(str, _option(page, target.index)["text"]).split())
        if not selected:
            # 已有目的地页缺少本次翻页的分类凭据，按正文、选项编号和同类目录别名复核。
            labels = {d.index: d.label for d in DESTINATIONS if d.category == target.category}
            if text not in _text(page) or any(
                index not in labels or not "".join(label.split()).startswith(labels[index] + "（")
                for index, label in _choice_labels(page)
            ):
                raise ClientError("destination_changed", "无法确认当前列表属于目标传送分类。")
        suffix = r"适合[0-9]+~[0-9]+级玩家" if target.category == "leveling" else ""
        price = re.fullmatch(re.escape(target.label) + r"（(?:消耗)?([0-9]+)([百千万]?)金币）" + suffix, text)
        if not price:
            raise ClientError("destination_changed", "目标名称或页面标价无法核实。", {"option": text})
        fare = int(price[1]) * {"": 1, "百": 100, "千": 1000, "万": 10000}[price[2]]
        self.result.update(price=fare)
        bound = self._prepare_click(page, target.index, None)
        origin = self.check()
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ClientError("page_not_confirmed", "核对传送页面超时，未选择目的地。")
        confirmed = False
        until = loading_until = deadline

        def pay(_: BridgeSnapshot | None) -> None:
            nonlocal confirmed, until, loading_until
            try:
                self._dispatch_click(bound, link=target.index, commit=True)
                confirmed = True
            finally:
                until = min(deadline, time.monotonic() + _WAIT)
                loading_until = min(deadline, until + _WAIT)

        def observe() -> BridgeSnapshot | None:
            try:
                return self.check(arrival=True)
            except ClientError as error:
                if error.code not in _TRAVEL_TRANSIENT or time.monotonic() >= loading_until:
                    raise
                return None

        departure = Operation(
            "teleport_pay",
            observe,
            lambda state: state is None
            or not state["ready"]
            or state["map_id"] != origin["map_id"]
            or state["scene_generation"] != origin["scene_generation"],
            pay,
            ("arrival_not_confirmed", "未确认换场到达目标地图。"),
        )
        try:
            state = self.flow.ensure(
                departure, initial=Outcome(origin, 0), wait=min(remaining, _WAIT), observe_on_error=_UNCONFIRMED
            ).state
        except ClientError as error:
            # 只有点击回执明确且全程留在原场景，才可报告路线阻断。
            if error.code != "arrival_not_confirmed":
                raise
            if not confirmed:
                error.details["map_id"] = origin["map_id"]
                raise
            self.result.update(reason="teleport_blocked")
            return "blocked"
        return self._wait_landing(destination, until, loading_until, state)


def _run(
    backend: Backend,
    request_id: str | None,
    action: Callable[[_Service], str],
    *,
    module: str,
    reward: str | None = None,
) -> JsonObject:
    if request_id is None:
        request_id = uuid.uuid4().hex
    elif not re.fullmatch(r"[0-9a-f]{32}", request_id):
        raise ClientError("usage", "request-id 必须是 32 位小写十六进制。")
    service = _Service(backend, request_id)
    if reward:
        service.result.update(reward=reward)
    if reward in ("daily", "online"):
        day = (int(time.time()) + 8 * 3600) // 86400
        service.reward_reset_at = (day + 1) * 86400 - 8 * 3600
    # 首次输入之前占用事务号；进程退出或后验未知也不能让同号再发。
    marker = backend.paths.runtime_directory / "quick-service" / request_id
    try:
        marker.parent.mkdir(exist_ok=True)
        marker.touch(exist_ok=False)
    except FileExistsError:
        return {**service.result, "status": "duplicate"}
    except OSError as error:
        raise ClientError("reservation_failed", "无法保留快捷服务请求号，未发送。") from error
    try:
        service.bind(module)
        status = action(service)
    except ClientError as error:
        # 转职和传送只有最终选择才会改变职业或扣费。开窗、翻页丢回执不等于已尝试提交。
        unknown = service.sent or (module not in ("advance", "paid_travel") and error.code in _UNCONFIRMED)
        status = "unknown" if unknown else "rejected"
        if reward and not service.sent:
            service.result.update(reward_submitted=False)
        # 工作流摘要单列，保留原生拒绝 details 的原有契约。
        details = error.details.copy()
        if "workflow" in details:
            service.result.setdefault("workflow", details.pop("workflow"))
        service.result.update(reason=error.code, message=error.message, details=details)
    return {**service.result, "status": status}


def claim_newbie(backend: Backend, *, request_id: str | None = None) -> JsonObject:
    return _run(backend, request_id, _Service.claim, module="rewards", reward="newbie")


def advance_job(backend: Backend, *, job: int, request_id: str | None = None) -> JsonObject:
    return _run(backend, request_id, lambda service: service.change_job(job), module="advance")


def teleport_apply(backend: Backend, *, destination: int, request_id: str | None = None) -> JsonObject:
    return _run(backend, request_id, lambda service: service.teleport(destination), module="paid_travel")
