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
from .control_lease import CHARACTER_ENV
from .errors import ClientError, JsonObject
from .teleport_catalog import destination_for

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
_UNCONFIRMED = {"script_center_not_confirmed", "script_center_publish_failed"}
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


def _option(page: JsonObject, index: int) -> JsonObject:
    found = [item for item in cast(list[JsonObject], page["choices"]) if item["link_id"] == index]
    if page["dialog_type"] != 4 or len(found) != 1:
        raise ClientError("choice_unavailable", "当前页面没有唯一的目标选项。", {"lines": page["lines"]})
    return found[0]


class _Service:
    def __init__(self, backend: Backend, request_id: str) -> None:
        self.backend = backend
        self.bot_root = bot_root(backend.root)
        self.bridge = BridgeClient(backend.root, backend.name, backend.instance)
        self.result: JsonObject = {"request_id": request_id}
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
        if module == "paid_travel":
            script = self.source.get("script")
            # 只继承同一请求的主控交接；独立快捷传送不受上一次跟随影响。
            if script and script["id"] == self.result["request_id"] and is_agent_manager(script):
                match script.get("return_value"):
                    case {"resume": {"kind": "follow_travel"}}:
                        self.modules += ("party", "travel")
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
        if not arrival and (
            not state["ready"]
            or state["scene_generation"] != self.source["scene_generation"]
            or state["map_id"] != self.source["map_id"]
        ):
            raise ClientError("scene_changed", "脚本中心事务的场景已变化。")
        return state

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

    def open_home(self, *, settle_camera: bool = False) -> JsonObject:
        # 角色已挂稳时镜头仍可能滑动，导致首页按钮向量随之变化。开窗前只读等待，
        # 不放宽 click 对当前页面、选项和完整按钮布局的复核，也不重发开窗请求。
        previous = None
        until = time.monotonic() + _CAMERA_WAIT
        while True:
            dialog = self.backend.read("dialog")
            if not _closed(dialog) or self.backend.read("shop").get("open") is not False:
                raise ClientError("window_blocked", "对话或商店未确认关闭。")
            self.check()
            viewport = dialog.get("camera_viewport")
            if not settle_camera or (viewport is not None and viewport == previous):
                break
            if time.monotonic() >= until:
                raise ClientError("camera_unsettled", "未确认转职前镜头停稳，未打开脚本中心。")
            previous = viewport
            time.sleep(0.2)
        require_management(self.bot_root, *self.modules)
        page = cast(JsonObject, script_center.open_center(self.backend)["dialog"])
        if page["dialog_type"] != 4 or "BeiDou脚本中心" not in _text(page):
            raise ClientError("center_changed", "脚本中心首页不匹配。", {"lines": page["lines"]})
        return page

    def center(self, *, settle_camera: bool = False) -> tuple[JsonObject, int, int]:
        page = self.open_home(settle_camera=settle_camera)
        balance = re.findall(r"当前点券：([0-9]+)当前抵用券：[0-9]+当前信用券：[0-9]+当前金币：([0-9]+)", _text(page))
        if len(balance) != 1:
            raise ClientError("center_changed", "脚本中心首页或余额不匹配。", {"lines": page["lines"]})
        cash, mesos = map(int, balance[0])
        self.check_balance(page, mesos)
        return page, mesos, cash

    @staticmethod
    def _reward_identity(sample: JsonObject) -> tuple[object, ...]:
        address, focus = sample.get("dialog_address"), sample.get("focused_window")
        if (
            not address
            or sample.get("dialog_open") is not True
            or sample.get("npc_id") != script_center.SCRIPT_CENTER_NPC_ID
            or sample.get("focused_talk_dialog_open") is not True
            or sample.get("registered_talk_count") not in (0, 1)
            or not isinstance(focus, dict)
            or focus.get("address") != address
            or focus.get("type_name") != "CUITalk"
        ):
            raise ClientError("dialog_changed", "未能确认本次领奖的唯一聚焦对话。")
        choices = [(c["link_id"], c["text"]) for c in cast(list[JsonObject], sample["choices"])]
        return address, sample["dialog_type"], sample["lines"], choices

    def _reward_layout(self, page: JsonObject, link: int | None, button: int | None) -> JsonObject:
        # 脚本中心首页有时先出现正文，按钮坐标随后才稳定。只重读同一页，不重发开窗或选择。
        original = self._reward_identity(page)
        controls = [b["control_id"] for b in cast(list[JsonObject], page["buttons"])]
        deadline = time.monotonic() + _REWARD_CLOSE_WAIT
        while True:
            if self.backend.read("shop").get("open") is not False:
                raise ClientError("window_blocked", "商店未确认关闭，未点击领奖页面。")
            current = self.backend.read("dialog")
            self.check()
            if self._reward_identity(current) != original:
                raise ClientError("dialog_changed", "领奖窗口、正文或选项已变化，未点击。")
            buttons = cast(list[JsonObject], current["buttons"])
            # 原生采集期间子控件变动会暂时清空按钮表。空帧不点击，也不据此改绑其他按钮。
            ids = [b["control_id"] for b in buttons]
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
            if (
                buttons
                and located
                and current.get("game_rect")
                and all(current[k] == page.get(k) for k in ("game_rect", "buttons", "choices"))
                and not any(b.get("layout_x") == b.get("layout_y") == 0 for b in buttons)
            ):
                return current
            if time.monotonic() >= deadline:
                # 尚未发布点击。用本轮最后一帧重新核验一次结束按钮，失败时只记 close_error。
                if button != 2 and ids.count(2) == 1:
                    self.close(current, verified=True)
                raise ClientError("reward_layout_changed", "领奖页面布局尚未稳定，未点击。")
            page = current
            time.sleep(0.05)

    def click(
        self,
        page: JsonObject,
        *,
        link: int | None = None,
        button: int | None = None,
        commit: bool = False,
        verify_result: Callable[[JsonObject], None] | None = None,
    ) -> None:
        if self.reward_reset_at is not None and verify_result is None:
            current = self._reward_layout(page, link, button)
        else:
            # 换页后相同序号可能代表另一个付费目标，非领奖入口仍要求完整布局不变。
            current = self.backend.read("dialog")
            if verify_result:
                verify_result(current)
                if current["buttons"] != page["buttons"]:
                    raise ClientError("reward_layout_changed", "关窗按钮布局尚未稳定，未点击。")
            fields = ("dialog_open", "dialog_address", "npc_id", "dialog_type", "lines", "choices", "buttons")
            if verify_result is None:
                # 对话刚出现或翻页时，焦点和布局可能短暂未就绪。此时尚未派发点击，可等待到稳定再点。
                until = time.monotonic() + _DIALOG_SETTLE
                while (
                    any(current.get(key) != page.get(key) for key in fields)
                    or current.get("focused_talk_dialog_open") is not True
                    or current.get("registered_talk_count") not in (0, 1)
                ):
                    if time.monotonic() >= until:
                        break
                    time.sleep(0.05)
                    current = self.backend.read("dialog")
            if any(current.get(key) != page.get(key) for key in fields):
                raise ClientError("dialog_changed", "点击前对话或布局发生变化。")
        # 原生观察优先取焦点 CUITalk；脚本中心可能不在普通对话登记表中。
        if current.get("focused_talk_dialog_open") is not True or current.get("registered_talk_count") not in (0, 1):
            raise ClientError("dialog_changed", "脚本中心不是当前唯一聚焦的对话。")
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
            if self.reward_reset_at is not None and not verify_result and button != 2:
                self.close(current, verified=True)
            raise ClientError("target_offscreen", "目标不在当前对话窗口内。")
        self.check()
        # 在线奖励确认会把打开菜单时的领取标记写回当天。原生点击有效期为两秒，
        # 这段时间内即将重置或已经跨日时，只结束旧页，不能替新的一天提交。
        if commit and self.reward_reset_at is not None and time.time() + 2 >= self.reward_reset_at:
            self.close(page, verified=True)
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

    def submit_reward(self, page: JsonObject, *, link: int | None = None) -> JsonObject:
        # 发奖点击的回执超时也可能已经弹出结果。只观察后继页，由调用方逐字核实奖励；
        # 不因点击回执丢失而直接退出留下窗口，更不能再发一次确认。
        try:
            self.click(page, link=link, button=6 if link is None else None, commit=True)
        except ClientError as error:
            if error.code not in _UNCONFIRMED:
                raise
        return self.wait_page(page, reward_result=True)

    def advance(self, page: JsonObject, link: int, label: str, *, commit: bool = False) -> JsonObject:
        if _option(page, link)["text"] != label:
            raise ClientError("choice_changed", "选项编号与名称不匹配。", {"lines": page["lines"]})
        if commit:
            return self.submit_reward(page, link=link)
        return self.select_link(page, link)

    def select_link(self, page: JsonObject, link: int) -> JsonObject:
        # 在线奖励的首页入口和选档只翻页。丢回执时不能重发，也不能让尚未过期的点击落到下一页。
        try:
            self.click(page, link=link)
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
            return self.wait_page(page, lost_selection=error)
        return self.wait_page(page)

    def wait_page(
        self,
        previous: JsonObject,
        *,
        closing: bool = False,
        reward_result: bool = False,
        lost_selection: ClientError | None = None,
    ) -> JsonObject:
        started = time.monotonic()
        budget = min(_WAIT, _REWARD_CLOSE_WAIT) if lost_selection or (closing and self.reward_reset_at) else _WAIT
        unchanged = True
        while True:
            page = self.backend.read("dialog")
            if lost_selection:
                self.check()
                if page.get("dialog_open") is True:
                    self._reward_identity(page)
                unchanged = unchanged and all(
                    page.get(k) == previous.get(k)
                    for k in ("dialog_open", "dialog_address", "npc_id", "dialog_type", "lines", "choices", "buttons")
                )
            if _closed(page):
                if closing:
                    return page
                # 进入在线列表仅容许一秒空窗。提交发奖后在原等待预算内只读等待精确清单，
                # 不再点击领取；其他操作一旦明确关窗就不接续后来打开的页面。
                if not reward_result and (not self.result.get("reward") or time.monotonic() - started >= 1):
                    raise ClientError("dialog_closed", "脚本中心已关闭，不接续后来打开的页面。")
                self.check()
            if page.get("dialog_open") is True:
                expected_npc = previous["npc_id"] if closing else script_center.SCRIPT_CENTER_NPC_ID
                if page.get("npc_id") != expected_npc:
                    raise ClientError("dialog_changed", "脚本中心已切换到其他对话。")
                if not closing and page.get("lines") and page["lines"] != previous["lines"]:
                    # 转职页首帧文字先到，结束按钮的局部坐标仍为 (0, 0)。等布局就绪后
                    # 才锁定本页，click 仍逐项复核，不能把后续真实漂移当作初始化。
                    if (reward_result and page.get("dialog_type") == 0) or not any(
                        b.get("layout_x") == b.get("layout_y") == 0 for b in cast(list[JsonObject], page["buttons"])
                    ):
                        self.check()
                        return page
            if time.monotonic() - started >= budget:
                if lost_selection:
                    # 一直停在已绑定原页，才允许以新鲜的焦点与布局复核结束。空窗、换页后不再认领原页。
                    if unchanged:
                        self.close(previous, verified=True)
                    raise lost_selection
                if reward_result:
                    raise ClientError("reward_receipt_unconfirmed", "未确认发奖结果页，未重发领取。")
                raise ClientError("page_not_confirmed", "未确认脚本中心页面切换。", {"lines": page.get("lines")})
            time.sleep(0.05)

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
        for attempt in range(1, 4):
            # 采集时子控件变化会清空按钮而保留正文。只在已绑定的同一窗口内等新布局。
            layout_deadline = time.monotonic() + _REWARD_CLOSE_WAIT
            while True:
                if self.backend.read("shop").get("open") is not False:
                    raise ClientError("window_blocked", "商店未确认关闭，停止处理奖励结果页。")
                page = self.backend.read("dialog")
                self.check()
                if _closed(page):
                    return
                check_page(page)
                buttons = cast(list[JsonObject], page["buttons"])
                ids = [b["control_id"] for b in buttons]
                button = 1 if attempt < 3 and 1 in ids else 2
                if ids.count(button) == 1 and all(
                    b.get("game_x") is not None
                    and b.get("game_y") is not None
                    and not (b.get("layout_x") == b.get("layout_y") == 0)
                    for b in buttons
                ):
                    try:
                        self.click(page, button=button, verify_result=check_page)
                    except ClientError as error:
                        if error.code in _UNCONFIRMED:
                            # 回执丢失时，至少等原生点击的两秒有效期过去再决定是否重试。
                            wait = 2.0
                            break
                        if error.code != "reward_layout_changed":
                            raise
                    else:
                        wait = _REWARD_CLOSE_WAIT
                        break
                if time.monotonic() >= layout_deadline:
                    raise ClientError("button_unavailable", "没有稳定、可定位的奖励结果页关闭按钮。")
                time.sleep(0.05)
            self.result["close_attempts"] = attempt
            deadline = time.monotonic() + wait
            transition = False
            while True:
                page = self.backend.read("dialog")
                self.check()
                if _closed(page):
                    return
                # 原生采集中焦点或登记表恰好变化会使所有引用暂时为 null。
                # 此后只等确认关闭，不再把重新出现的窗口当成本次结果页。
                if page.get("dialog_open") is None and page.get("dialog_address") is None:
                    transition = True
                else:
                    check_page(page)
                if time.monotonic() >= deadline:
                    break
                time.sleep(0.05)
            if transition or button == 2:
                break
        raise ClientError("reward_close_unconfirmed", "奖励结果窗口仍未关闭，未重发领取。")

    def _close_reward_menu(self, page: JsonObject, *, retry: bool) -> None:
        original = self._reward_identity(page)
        for attempt in range(2):
            # 每次都绑定新观察序号；原生桥在移动和按下前复核同一菜单、结束按钮和远控状态。
            current = self._reward_layout(page, None, 2)
            try:
                self.bridge.script_center("close", dialog_seq=cast(int, current.get("seq")))
            except ClientError as error:
                if not retry or error.code not in _UNCONFIRMED:
                    raise
                wait = 2.0  # 丢回执时等原生请求过期，不能让两次关窗同时在途。
            else:
                wait = _REWARD_CLOSE_WAIT
            if not retry or attempt == 1:
                self.wait_page(page, closing=True)
                return
            # 首次投递后必须连续认得原页才可再关。出现空帧只等关闭，不接管后来出现的同名菜单。
            deadline = time.monotonic() + wait
            while True:
                observed = self.backend.read("dialog")
                self.check()
                if _closed(observed):
                    return
                if observed.get("dialog_open") is None and observed.get("dialog_address") is None:
                    self.wait_page(page, closing=True)
                    return
                if self._reward_identity(observed) != original:
                    raise ClientError("dialog_changed", "在线奖励菜单已变化，未重试关窗。")
                if time.monotonic() >= deadline:
                    break
                time.sleep(0.05)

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
            self.click(page, button=1 if page["dialog_type"] == 0 else 2)
            self.wait_page(page, closing=True)
        except ClientError as error:
            # 已有明确领取结论时，单独报告关窗失败，不让调用方误判为可以再领。
            # 选择与收尾可能都被拒绝。保留收尾的具体原因，区分远控让出与换页等情况。
            reason = error.details.get("reason") if bound_menu and error.code == "script_center_rejected" else None
            self.result.update(close_error=reason or error.code)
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
        offer = self.advance(home, 0, "新人福利")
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
        guide = self.advance(home, 69, "快速转职")
        if guide["dialog_type"] != 0 or _text(guide) != "嗨，我是全职业转职官我可以帮助你快速转职哦~~！":
            raise ClientError("guide_changed", "未见转职官引导页。", {"lines": guide["lines"]})
        self.click(guide, button=8193)
        menu = self.wait_page(guide)
        if not _text(menu).startswith("你想转职为一名？") or _option(menu, job)["text"] != label:
            raise ClientError("choice_changed", "转职选项与目标不符。", {"lines": menu["lines"]})
        current = self.check()["character"]
        if not current or current["job"] != before:
            raise ClientError("job_changed", "选择前职业已变化。")
        try:
            self.click(menu, link=job, commit=True)
        except ClientError as error:
            if error.code != "script_center_not_confirmed":
                raise
            self.sent = True
        until = time.monotonic() + _WAIT
        while True:
            page = self.backend.read("dialog")
            current = self.check()["character"]
            assert current is not None
            after = current["job"]
            self.result.update(after=after)
            if _closed(page):
                if after == job:
                    return "changed"
            elif page.get("dialog_open") is True and page.get("lines") != menu["lines"]:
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
            if after not in (before, job) or time.monotonic() >= until:
                raise ClientError("job_not_confirmed", "未确认目标职业和转职对话结束。")
            time.sleep(0.05)

    def _wait_landing(self, destination: int, deadline: float, *, click_confirmed: bool) -> str:
        # 长帧中桥快照可能已过期，换图也可能尚未就绪。只给这两种状态额外一轮，原图停滞不续期。
        until = min(deadline, time.monotonic() + _WAIT)
        loading_until = min(deadline, until + _WAIT)
        stayed_at_origin = True
        while True:
            try:
                state = self.check(arrival=True)
            except ClientError as error:
                if error.code not in _TRAVEL_TRANSIENT or time.monotonic() >= loading_until:
                    raise
                stayed_at_origin = False
            else:
                if (
                    state["ready"]
                    and state["map_id"] == destination
                    and state["scene_generation"] != self.source["scene_generation"]
                ):
                    self.result.update(map_id=destination)
                    return "arrived"
                if (
                    not state["ready"]
                    or state["map_id"] != self.source["map_id"]
                    or state["scene_generation"] != self.source["scene_generation"]
                ):
                    stayed_at_origin = False
                if time.monotonic() >= (until if state["ready"] else loading_until):
                    if click_confirmed and stayed_at_origin:
                        self.result.update(reason="teleport_blocked")
                        return "blocked"
                    raise ClientError("arrival_not_confirmed", "未确认换场到达目标地图。", {"map_id": state["map_id"]})
            time.sleep(0.05)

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
        home = self.open_home()
        menu = self.advance(home, 71, "超级传送")
        page = self.advance(menu, target.category_index, _CATEGORIES[target.category_index])
        text = "".join(cast(str, _option(page, target.index)["text"]).split())
        suffix = r"适合[0-9]+~[0-9]+级玩家" if target.category == "leveling" else ""
        price = re.fullmatch(re.escape(target.label) + r"（(?:消耗)?([0-9]+)([百千万]?)金币）" + suffix, text)
        if not price:
            raise ClientError("destination_changed", "目标名称或页面标价无法核实。", {"option": text})
        fare = int(price[1]) * {"": 1, "百": 100, "千": 1000, "万": 10000}[price[2]]
        self.result.update(price=fare)
        if time.monotonic() >= deadline:
            raise ClientError("page_not_confirmed", "核对传送页面超时，未选择目的地。")
        try:
            self.click(page, link=target.index, commit=True)
        except ClientError as error:
            if error.code not in _UNCONFIRMED:
                raise
            # 回执不明仍可能到图，但不能据此认定传送不通。
            return self._wait_landing(destination, deadline, click_confirmed=False)
        return self._wait_landing(destination, deadline, click_confirmed=True)


def _run(
    backend: Backend, request_id: str | None, action: Callable[[_Service], str], *, module: str, reward: str | None = None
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
        unknown = service.sent or error.code in _UNCONFIRMED
        status = "unknown" if unknown else "rejected"
        if reward and not service.sent:
            service.result.update(reward_submitted=False)
        service.result.update(reason=error.code, message=error.message, details=error.details)
    return {**service.result, "status": status}


def claim_newbie(backend: Backend, *, request_id: str | None = None) -> JsonObject:
    return _run(backend, request_id, _Service.claim, module="rewards", reward="newbie")


def advance_job(backend: Backend, *, job: int, request_id: str | None = None) -> JsonObject:
    return _run(backend, request_id, lambda service: service.change_job(job), module="advance")


def teleport_apply(backend: Backend, *, destination: int, request_id: str | None = None) -> JsonObject:
    return _run(backend, request_id, lambda service: service.teleport(destination), module="paid_travel")
