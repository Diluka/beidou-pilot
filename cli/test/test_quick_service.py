"""回放脚本中心逐页观察，只有原生桥和 Backend.read 使用替身。"""

import os
from pathlib import Path
from tempfile import TemporaryDirectory
import time
from unittest import TestCase
from unittest.mock import Mock, patch

from beidou_pilot.backend import Backend
from beidou_pilot.bridge import BridgeClient
from beidou_pilot.center_workflow import open_center
from beidou_pilot.cli import dispatch, parser
from beidou_pilot.control_lease import TOKEN_ENV
from beidou_pilot.errors import ClientError, JsonObject
from beidou_pilot.instances import InstancePaths
from beidou_pilot.quick_service import _Service, advance_job, claim_newbie, teleport_apply

CLOSED = {
    "camera_viewport": {"left": -606, "top": -88, "right": 674, "bottom": 632},
    "dialog_open": None,
    "script_dialog_open": False,
    "focused_talk_dialog_open": False,
    "registered_talk_dialog_open": False,
    "registered_talk_count": 0,
}
REQUEST = "e" * 32


def page(
    kind: int, lines: list[str], options: tuple[tuple[int, str], ...] = (), buttons: tuple[int, ...] = ()
) -> JsonObject:
    return {
        "npc_id": 9900001,
        "dialog_open": True,
        "dialog_address": "0x12345678",
        "focused_window": {"address": "0x12345678", "type_name": "CUITalk"},
        "focused_talk_dialog_open": True,
        "registered_talk_count": 1,
        "dialog_type": kind,
        "lines": lines,
        "game_rect": {"left": 10, "top": 10, "right": 540, "bottom": 400},
        "choices": [
            {"link_id": key, "text": label, "game_rect": {"left": x, "right": x + 20, "top": 50, "bottom": 70}}
            for key, label in options
            for x in (20 + key % 100 * 5,)
        ],
        "buttons": [
            {"control_id": key, "game_x": key * 30, "game_y": 180, "width": 20, "height": 20} for key in buttons
        ],
    }


def home(mesos: int, cash: int) -> JsonObject:
    return page(
        4,
        ["欢迎来到BeiDou脚本中心", f"当前点券：{cash}", "当前抵用券：40", "当前信用券：50", f"当前金币：{mesos}"],
        ((0, "新人福利"), (71, "超级传送"), (61, "超级传送"), (69, "快速转职"), (1, "每日签到"), (2, "在线奖励")),
        (2,),
    )


OFFER = page(
    1, ["您确定要领取新手礼包吗？一个角色限领一次。\n\n", "获得奖励：\n580 万金币\n150 万点券"], buttons=(6, 7, 2)
)
RECEIPT = page(0, ["恭喜您获得：", "580 万金币", "150 万点券", "祝您游戏愉快！"], buttons=(1,))
GUIDE = page(0, ["嗨，我是 全职业转职官 我可以帮助你快速转职哦~~！"], buttons=(8193, 2))
GUIDE["buttons"][0]["game_x"] = 400
JOBS = page(4, ["你想转职为一名？", "勇士 准骑士 枪战士"], ((110, "勇士"), (120, "准骑士"), (130, "枪战士")))
MENU = page(
    4, ["尊贵的GM大人，您想去哪里呢？"], tuple(enumerate(("BOSS地图", "练级地图", "城镇地图", "活动跳跳坐牢地图")))
)
TOWNS = page(4, ["魔法密林（消耗8百金币）"], ((2, "魔法密林             （消耗8百金币）"),))


class QuickServiceCase(TestCase):
    def setUp(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        self.backend = Mock(spec=Backend, root=root, instance="default", paths=InstancePaths(root))
        self.backend.name = "beidou"
        self.backend.paths.runtime_directory.mkdir()
        self.options = root / "bot/management.state"
        self.options.parent.mkdir()
        self.state = {
            "instance_id": "test",
            "run_id": "run",
            "pid": 9,
            "character": {"id": 42},
            "scene_generation": 5,
            "map_id": 100000000,
            "ready": True,
            "command": {"status": "idle"},
            "held_keys": [],
            "scripts": [],
        }
        self.real_snapshot = BridgeClient.snapshot
        self.enterContext(patch.object(BridgeClient, "snapshot", side_effect=lambda: self.state.copy()))
        self.enterContext(patch.object(BridgeClient, "script_center", side_effect=self.dispatch))
        self.enterContext(patch("beidou_pilot.quick_service._WAIT", 0))
        self.enterContext(patch("beidou_pilot.quick_service._DIALOG_SETTLE", 0))
        self.backend.read.side_effect = self.read
        self.commands = []
        self.pages = []
        self.dialog = CLOSED
        self.mesos = 1200

    def agent_handoff(self, request, operation, resume):
        self.state["script"] = {
            "id": request,
            "status": "completed",
            "control_released": True,
            "reason": "script_returned",
            "return_reason": "agent_handoff",
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.agent.manager"}],
            "return_value": {"kind": "agent_operation", "operation": operation, "resume": resume},
        }
        self.state["scripts"] = [self.state["script"]]

    def read(self, domain):
        wallet = {"mesos": self.mesos, "character_id": 42, "mesos_checksum_valid": True}
        return {"dialog": self.dialog, "shop": {"open": False}, "character": wallet}[domain]

    def dispatch(self, action, *, x=None, y=None, timeout=2.0, dialog_seq=None):
        if action == "close":
            self.assertIsNone(x)
            self.assertIsNone(y)
            self.commands.append((action, dialog_seq, None))
        else:
            self.commands.append((action, x, y))
        next_page = self.pages.pop(0)
        if callable(next_page):
            next_page = next_page()
        self.dialog = next_page


class TestQuickService(QuickServiceCase):
    def setUp(self):
        super().setUp()
        self.options.write_text("manage_paid_travel=1\nmanage_rewards=1\nmanage_advance=1\ntarget_job=112\n")

    def reward(self):
        self.mesos += 5_800_000
        return RECEIPT

    def arrive(self):
        self.mesos -= 800
        self.state.update(map_id=101000000, scene_generation=6)
        return CLOSED

    def apply(self):
        return teleport_apply(self.backend, destination=101000000, request_id=REQUEST)

    def test_open_only_then_select_only_and_do_not_take_over_an_existing_dialog(self):
        service = _Service(self.backend, REQUEST)
        service.bind("rewards")
        self.pages = [home(1200, 300), OFFER]
        node = open_center(service)
        first = service.flow.ensure(node)
        self.assertEqual(first.attempts, 1)
        self.assertEqual(service.flow.ensure(node).attempts, 0)
        self.assertEqual(self.commands, [("open", None, None)])
        self.assertEqual(claim_newbie(self.backend)["reason"], "window_blocked")
        self.assertEqual(service.advance(first.state, 0, "新人福利"), OFFER)
        self.assertEqual(self.commands, [("open", None, None), ("click", 30, 60)])
        self.assertFalse(service.sent)

    def test_job_selection_lost_ack_waits_for_actual_job_without_replaying(self):
        self.state["character"]["job"] = 100

        def lost():
            self.dialog = CLOSED
            raise ClientError("script_center_not_confirmed", "丢失回执")

        self.pages = [home(1200, 300), GUIDE, JOBS, lost]

        def settle(_):
            if len(self.commands) == 4:
                self.state["character"]["job"] = 110

        with patch("beidou_pilot.quick_service._WAIT", 1), patch("time.sleep", side_effect=settle):
            result = advance_job(self.backend, job=110)
        self.assertEqual((result["status"], result["after"]), ("changed", 110))
        self.assertNotIn("workflow", result)
        self.assertEqual(self.commands.count(("click", 80, 60)), 1)

    def test_disabled_services_never_open_center(self):
        self.options.write_text("")
        for key, action in (
            ("rewards", lambda: claim_newbie(self.backend)),
            ("advance", lambda: advance_job(self.backend, job=110)),
            ("paid_travel", self.apply),
        ):
            with self.subTest(key=key):
                result = action()
                self.assertEqual((result["status"], result["reason"]), ("rejected", "management_disabled"))
                self.assertEqual(self.commands, [])

    def test_disable_after_fare_display_blocks_payment(self):
        def disable():
            self.options.write_text("")
            return TOWNS

        self.pages = [home(1200, 300), MENU, disable, self.arrive]
        result = self.apply()
        self.assertEqual((result["status"], result["reason"]), ("rejected", "management_disabled"))
        self.assertEqual(len(self.commands), 3)
        self.assertEqual(self.mesos, 1200)

    def follow_handoff(self, request):
        self.agent_handoff(request, {"kind": "teleport", "destination": 101000000}, {"kind": "follow_travel"})

    def test_follow_rechecks_party_and_travel_before_each_menu_click_and_payment(self):
        permissions = "manage_paid_travel=1\nmanage_party=1\nmanage_travel=1\n"
        for index, key in enumerate(("party", "travel")):
            for step in (1, 2, 3):
                with self.subTest(key=key, step=step):
                    self.options.write_text(permissions)
                    self.state.update(map_id=100000000, scene_generation=5)
                    self.mesos = 1200
                    self.dialog = CLOSED
                    self.commands.clear()
                    request = f"{index}{step}" + "a" * 30
                    self.follow_handoff(request)
                    self.pages = [home(1200, 300), MENU, TOWNS, self.arrive]

                    def disable(page=self.pages[step - 1], key=key):
                        self.options.write_text(permissions.replace(f"manage_{key}=1\n", ""))
                        return page

                    self.pages[step - 1] = disable
                    result = teleport_apply(self.backend, destination=101000000, request_id=request)
                    self.assertEqual((result["status"], result.get("reason")), ("rejected", "management_disabled"))
                    self.assertEqual(len(self.commands), step)
                    self.assertEqual(self.mesos, 1200)

    def test_unrelated_handoffs_do_not_add_restock_to_quick_operations(self):
        self.options.write_text("manage_manuals=1\nmanage_expand=1\nmanage_cash=1\n")
        for module, operation, other in (("manuals", "redeem", "expand"), ("expand", "expand", "redeem")):
            for request, kind, job, manager in (
                ("f" * 32, operation, "supply", True),
                (REQUEST, other, "supply", True),
                (REQUEST, operation, operation, True),
                (REQUEST, operation, "supply", False),
            ):
                with self.subTest(module=module, request=request, kind=kind, job=job, manager=manager):
                    self.agent_handoff(request, {"kind": kind}, {"kind": job})
                    if not manager:
                        self.state["script"]["modules"] = []
                    service = _Service(self.backend, REQUEST)
                    service.bind(module)
                    self.assertEqual(service.modules, (module,))

    def test_independent_teleport_does_not_inherit_previous_follow_permissions(self):
        self.follow_handoff("f" * 32)
        self.options.write_text("manage_paid_travel=1\n")
        self.pages = [home(1200, 300), MENU, TOWNS, self.arrive]
        self.assertEqual(self.apply()["status"], "arrived")

    def test_advance_verifies_job_and_current_menu_for_each_stage(self):
        for before, target, text in (
            (0, 100, "战士"),
            (100, 110, "勇士"),
            (110, 111, "我要进行3转"),
            (111, 112, "我要进行4转"),
        ):
            self.state["character"]["job"] = before

            def change():
                self.state["character"]["job"] = target
                return CLOSED

            menu = page(4, ["你想转职为一名？", text], ((target, text),))
            self.pages = [home(1200, 300), GUIDE, menu, change]
            result = dispatch(self.backend, parser().parse_args(["quick", "advance", "--job", str(target)]))
            self.assertEqual((result["status"], result["before"], result["after"]), ("changed", before, target))
            self.assertEqual(self.commands[-4:-1], [("open", None, None), ("click", 375, 60), ("click", 410, 190)])
            self.assertEqual(
                advance_job(self.backend, job=target, request_id=result["request_id"])["status"], "duplicate"
            )

    def test_advance_waits_for_camera_before_opening_once(self):
        self.state["character"]["job"] = 100
        self.pages = [home(1200, 300), GUIDE, JOBS, page(0, ["你还没有满足转职条件！"], buttons=(1,)), CLOSED]
        views = iter((-82, -86, -88, -88))

        def read(domain):
            if domain == "dialog" and not self.commands:
                top = next(views)
                return {**CLOSED, "camera_viewport": {"left": -606, "top": top, "right": 674, "bottom": top + 720}}
            return self.read(domain)

        self.backend.read.side_effect = read
        with patch("beidou_pilot.quick_service.time.sleep"):
            self.assertEqual(advance_job(self.backend, job=110)["reason"], "requirements_not_met")
        self.assertEqual(list(views), [])
        self.assertEqual([action for action, _, _ in self.commands], ["open", "click", "click", "click", "click"])

    def test_advance_never_opens_on_unknown_camera_or_intervening_dialog(self):
        self.state["character"]["job"] = 100
        self.dialog = {**CLOSED, "camera_viewport": None}
        with patch("beidou_pilot.quick_service._CAMERA_WAIT", 0):
            self.assertEqual(advance_job(self.backend, job=110)["reason"], "camera_unsettled")
        self.dialog = CLOSED
        with patch("beidou_pilot.quick_service.time.sleep", side_effect=lambda _: setattr(self, "dialog", GUIDE)):
            self.assertEqual(advance_job(self.backend, job=110)["reason"], "window_blocked")
        self.assertEqual(self.commands, [])

    def test_advance_waits_for_initial_button_layout_without_a_second_click(self):
        self.state["character"]["job"] = 100
        self.pages = [home(1200, 300), GUIDE, JOBS, page(0, ["你还没有满足转职条件！"], buttons=(1,)), CLOSED]

        def read(domain):
            if domain == "dialog" and self.dialog is JOBS:
                self.dialog = {**JOBS, "buttons": [{"control_id": 2, "layout_x": 10, "layout_y": 180}]}
                return {**JOBS, "buttons": [{"control_id": 2, "layout_x": 0, "layout_y": 0}]}
            return self.read(domain)

        self.backend.read.side_effect = read
        with patch("beidou_pilot.quick_service._WAIT", 1):
            self.assertEqual(advance_job(self.backend, job=110)["reason"], "requirements_not_met")
        self.assertEqual(len(self.commands), 5)

    def test_second_job_waits_through_closed_frames_and_uses_the_settled_guide_button(self):
        self.state["character"].update(job=200, level=30)
        jobs = page(4, ["你想转职为一名？", "法师(冰,雷)"], ((220, "法师(冰,雷)"),))
        guide = {**GUIDE, "buttons": [{**GUIDE["buttons"][0], "game_x": 357}, GUIDE["buttons"][1]]}

        def changed():
            self.state["character"]["job"] = 220
            return CLOSED

        self.pages = [home(1200, 300), guide, jobs, changed]
        frames = iter([CLOSED, CLOSED, GUIDE])

        def read(domain):
            if domain == "dialog" and self.dialog is guide:
                return next(frames, guide)
            return self.read(domain)

        self.backend.read.side_effect = read
        with (
            patch("beidou_pilot.quick_service._WAIT", 1),
            patch("beidou_pilot.quick_service._DIALOG_SETTLE", 1),
            patch("time.sleep"),
        ):
            result = advance_job(self.backend, job=220)
        self.assertEqual((result["status"], result.get("after")), ("changed", 220))
        self.assertEqual(
            self.commands, [("open", None, None), ("click", 375, 60), ("click", 367, 190), ("click", 130, 60)]
        )

    def test_advance_relocation_does_not_rebind_a_new_window_or_replaced_button(self):
        self.state["character"]["job"] = 200
        for change in (
            {"dialog_address": "0x22222222"},
            {"buttons": [{**GUIDE["buttons"][0], "control_id": 6}, GUIDE["buttons"][1]]},
        ):
            with self.subTest(change=change):
                self.dialog = CLOSED
                self.commands.clear()
                self.pages = [home(1200, 300), GUIDE]

                def read(domain):
                    value = self.read(domain)
                    if domain == "dialog" and value is GUIDE:
                        self.dialog = {**GUIDE, **change}
                    return value

                self.backend.read.side_effect = read
                with patch("beidou_pilot.quick_service._DIALOG_SETTLE", 0.2), patch("time.sleep"):
                    result = advance_job(self.backend, job=220)
                self.assertEqual((result["status"], result["reason"]), ("rejected", "dialog_changed"))
                self.assertEqual(self.commands, [("open", None, None), ("click", 375, 60)])

    def test_job_only_a_lost_final_selection_makes_the_job_unknown(self):
        self.state["character"]["job"] = 100

        def lost():
            raise ClientError("script_center_publish_failed", "请求发布结果未知")

        for index, expected in enumerate(("rejected", "rejected", "rejected", "unknown")):
            with self.subTest(step=index):
                self.dialog = CLOSED
                self.commands.clear()
                self.pages = [home(1200, 300), GUIDE, JOBS][:index] + [lost]
                request = f"{index:032x}"
                result = advance_job(self.backend, job=110, request_id=request)
                self.assertEqual((result["status"], result["reason"]), (expected, "script_center_publish_failed"))
                self.assertEqual(advance_job(self.backend, job=110, request_id=request)["status"], "duplicate")
                self.assertEqual(len(self.commands), index + 1)

    def test_advance_reports_game_rejection_and_closes_message(self):
        self.state["character"].update(job=100, level=10)
        self.pages = [home(1200, 300), GUIDE, JOBS, page(0, ["你还没有满足转职条件！"], buttons=(1,)), CLOSED]
        result = advance_job(self.backend, job=110)
        self.assertEqual(
            (result["status"], result["after"], result["message"]), ("rejected", 100, "你还没有满足转职条件！")
        )
        self.assertEqual(self.commands[-2:], [("click", 80, 60), ("click", 40, 190)])

    def test_advance_refuses_missing_mismatched_or_changed_choice_and_active_script(self):
        self.state["character"]["job"] = 100
        self.state["scripts"] = [{"status": "running", "control_released": True}]
        self.assertEqual(advance_job(self.backend, job=110)["reason"], "input_busy")
        self.state["scripts"] = []
        self.assertEqual(advance_job(self.backend, job=112)["status"], "rejected")
        self.assertFalse(self.commands)
        for menu in (page(4, JOBS["lines"], ((120, "准骑士"),)), page(4, JOBS["lines"], ((110, "其他"),)), JOBS):
            self.dialog = CLOSED
            self.pages = [home(1200, 300), GUIDE, menu]
            self.commands.clear()

            def read(domain):
                value = self.read(domain)
                if domain == "dialog" and value is JOBS:
                    self.dialog = {**JOBS, "dialog_address": "drift"}
                return value

            self.backend.read.side_effect = read
            self.assertEqual(advance_job(self.backend, job=110)["status"], "rejected")
            self.assertEqual(len(self.commands), 3)

    def test_job_notice_is_only_dismissed_after_actual_change(self):
        notice = {
            **page(4, ["冒险岛上有人要给你传话。", "新手法师的第一次修炼"], ((1, "修炼"),), (2,)),
            "npc_id": 9010000,
            "script_dialog_open": False,
            "registered_talk_count": 0,
        }
        menu = page(4, ["你想转职为一名？", "战士 法师"], ((100, "战士"), (200, "法师")))
        for job, message, expected in (
            (0, notice, "unknown"),
            (200, {**notice, "lines": ["其他任务"]}, "unknown"),
            (200, notice, "changed"),
        ):
            self.dialog = CLOSED
            self.state["character"]["job"] = 0

            def result():
                self.state["character"]["job"] = job
                return message

            self.pages = [home(1200, 300), GUIDE, menu, result, CLOSED]
            self.assertEqual(advance_job(self.backend, job=200)["status"], expected)
            self.assertEqual(len(self.pages), 0 if expected == "changed" else 1)
        self.assertEqual(self.commands[-1], ("click", 70, 190))

    def test_advance_does_not_replay_after_unknown_or_wrong_result(self):
        for after in (100, 120):
            self.state["character"]["job"] = 100

            def changed():
                self.state["character"]["job"] = after
                return CLOSED

            self.pages = [home(1200, 300), GUIDE, JOBS, changed]
            result = advance_job(self.backend, job=110)
            self.assertEqual(result["status"], "unknown")
            self.assertEqual(advance_job(self.backend, job=110, request_id=result["request_id"])["status"], "duplicate")
        self.assertEqual(len(self.commands), 8)

    def test_newbie_confirms_both_balances_without_reentering_reward(self):
        self.pages = [home(1200, 300), OFFER, self.reward, CLOSED, home(5801200, 1500300), CLOSED]
        with patch("beidou_pilot.quick_service.time.sleep") as pause:
            result = dispatch(self.backend, parser().parse_args(["quick", "claim", "newbie", "--request-id", REQUEST]))
        self.assertGreater(sum(call.args[0] for call in pause.call_args_list), 0.5)
        self.assertEqual(result["status"], "claimed")
        self.assertEqual((result["mesos_after"], result["cash_after"]), (5801200, 1500300))
        self.assertEqual(claim_newbie(self.backend, request_id=REQUEST)["status"], "duplicate")
        self.assertEqual(
            self.commands,
            [
                ("open", None, None),
                ("click", 30, 60),
                ("click", 190, 190),
                ("click", 40, 190),
                ("open", None, None),
                ("click", 70, 190),
            ],
        )

    def test_already_claimed_never_confirms(self):
        self.pages = [home(1200, 300), page(0, ["您已经领取了新手奖励了。每个角色限领一次。"], buttons=(1,)), CLOSED]
        self.assertEqual(claim_newbie(self.backend)["status"], "already_claimed")
        self.assertEqual(self.commands[-1], ("click", 40, 190))

    def test_already_claimed_stays_known_when_close_button_missing(self):
        self.pages = [home(1200, 300), page(0, ["您已经领取了新手奖励了。每个角色限领一次。"])]
        result = claim_newbie(self.backend)
        self.assertEqual((result["status"], result["close_error"]), ("already_claimed", "button_unavailable"))
        self.assertEqual(len(self.commands), 2)

    def test_unrecognized_confirmation_button_cannot_grant_reward(self):
        self.pages = [home(1200, 300), {**OFFER, "buttons": []}]
        self.assertEqual(claim_newbie(self.backend)["status"], "rejected")
        self.assertEqual(len(self.commands), 2)

    def test_unverified_dialog_type_never_confirms(self):
        self.pages = [home(1200, 300), {**OFFER, "dialog_type": 12}]
        self.assertEqual(claim_newbie(self.backend)["reason"], "offer_unavailable")
        self.assertEqual(len(self.commands), 2)

    def test_invalid_mesos_checksum_still_blocks_newbie_reward(self):
        self.pages = [home(1200, 300)]
        self.backend.read.side_effect = lambda domain: (
            {**self.read(domain), "mesos_checksum_valid": False} if domain == "character" else self.read(domain)
        )
        self.assertEqual(claim_newbie(self.backend)["reason"], "wallet_unavailable")
        self.assertEqual(len(self.commands), 1)

    def test_newbie_missing_balance_or_changed_receipt_is_unknown(self):
        self.pages = [home(1200, 300), OFFER, self.reward, CLOSED, home(5801200, 300)]
        self.assertEqual(claim_newbie(self.backend)["status"], "unknown")
        self.dialog = CLOSED
        self.pages = [home(5801200, 300), OFFER, page(0, ["恭喜您获得：581 万金币150 万点券祝您游戏愉快！"])]
        self.assertEqual(claim_newbie(self.backend)["status"], "unknown")

    def test_unexpected_offer_preserves_page(self):
        for lines in (["背包空间不足，请先整理。"], ["您确定要领取其他礼包吗？"]):
            self.dialog = CLOSED
            self.pages = [home(1200, 300), page(0, lines)]
            result = claim_newbie(self.backend)
            self.assertEqual(result["status"], "rejected")
            self.assertEqual(result["details"]["lines"], lines)

    def test_arrival_uses_non_gm_link_and_actual_cost(self):
        self.pages = [home(1200, 300), MENU, TOWNS, self.arrive]
        args = parser().parse_args(
            ["quick", "teleport", "apply", "--destination", "101000000", "--request-id", REQUEST]
        )
        result = dispatch(self.backend, args)
        self.assertEqual(
            (result["status"], result["before"], result["map_id"], result["price"]),
            ("arrived", 100000000, 101000000, 800),
        )
        self.assertEqual(
            self.commands, [("open", None, None), ("click", 385, 60), ("click", 40, 60), ("click", 40, 60)]
        )
        self.assertEqual(self.apply()["status"], "duplicate")

    def test_teleport_continues_from_confirmed_page_without_open_or_close(self):
        for start in range(3):
            with self.subTest(start=start):
                self.state.update(map_id=100000000, scene_generation=5)
                self.mesos = 1200
                self.commands.clear()
                pages = [{**home(1200, 300), "registered_talk_count": 0, "script_dialog_open": True}, MENU, TOWNS]
                self.dialog = pages[start]
                self.pages = [*pages[start + 1 :], self.arrive]
                result = teleport_apply(self.backend, destination=101000000)
                self.assertEqual((result["status"], result["map_id"], result["price"]), ("arrived", 101000000, 800))
                self.assertEqual(self.commands, [("click", 385, 60), ("click", 40, 60), ("click", 40, 60)][start:])

    def test_teleport_skips_menu_click_when_same_window_already_advanced(self):
        for start, advanced, remaining in ((home(1200, 300), MENU, [TOWNS]), (MENU, TOWNS, [])):
            with self.subTest(start=start["lines"]):
                self.state.update(map_id=100000000, scene_generation=5)
                self.commands.clear()
                self.mesos = 1200
                self.dialog = start
                self.pages = [*remaining, self.arrive]

                def read(domain):
                    observed = self.read(domain)
                    if observed is start:
                        self.dialog = advanced
                    return observed

                self.backend.read.side_effect = read
                result = teleport_apply(self.backend, destination=101000000)
                self.assertEqual(result["status"], "arrived", result)
                self.assertEqual(self.commands, [("click", 40, 60)] * (len(remaining) + 1))
                self.assertEqual(self.mesos, 400)

    def test_teleport_never_rebinds_a_replaced_window_or_another_npc(self):
        for replacement in (
            {**MENU, "dialog_address": "0x9999", "focused_window": {"address": "0x9999", "type_name": "CUITalk"}},
            {**MENU, "dialog_address": "0x9999", "choices": []},
            {**TOWNS, "npc_id": 9000066},
            JOBS,
            {**TOWNS, "lines": ["其他功能"]},
            {**TOWNS, "choices": [*TOWNS["choices"], {"link_id": 0, "text": "新人福利"}]},
            CLOSED,
        ):
            with self.subTest(replacement=replacement):
                self.commands.clear()
                frames = iter([MENU, replacement])
                self.dialog = MENU
                self.pages = [TOWNS, self.arrive]
                self.backend.read.side_effect = (
                    lambda domain: next(frames, MENU) if domain == "dialog" else self.read(domain)
                )
                with patch("beidou_pilot.quick_service._DIALOG_SETTLE", 1), patch("time.sleep"):
                    result = teleport_apply(self.backend, destination=101000000)
                self.assertEqual(self.commands, [])
                self.assertEqual(result["status"], "rejected")

    def test_teleport_waits_for_missing_dialog_samples_without_replaying(self):
        for gap in range(7):
            with self.subTest(gap=gap):
                self.state.update(map_id=100000000, scene_generation=5)
                self.dialog = CLOSED
                self.commands.clear()
                self.mesos = 1200
                self.pages = [home(1200, 300), MENU, TOWNS, self.arrive]
                reads = 0

                def read(domain):
                    nonlocal reads
                    if domain == "dialog":
                        reads += 1
                        if reads == gap + 1:
                            raise ClientError("native_observation_not_ready", "暂缺对话读数")
                    return self.read(domain)

                self.backend.read.side_effect = read
                with (
                    patch("beidou_pilot.quick_service._DIALOG_SETTLE", 1),
                    patch("beidou_pilot.quick_service._WAIT", 1),
                    patch("time.sleep"),
                ):
                    result = teleport_apply(self.backend, destination=101000000)
                self.assertEqual(result["status"], "arrived", result)
                self.assertEqual(
                    self.commands, [("open", None, None), ("click", 385, 60), ("click", 40, 60), ("click", 40, 60)]
                )

    def test_teleport_partial_dialog_is_neither_closed_nor_permission_to_click(self):
        incomplete = {**TOWNS, "choices": []}
        frames = iter([{**CLOSED, "registered_talk_count": None}, MENU, MENU, incomplete, TOWNS, incomplete])
        self.backend.read.side_effect = lambda domain: next(frames, TOWNS) if domain == "dialog" else self.read(domain)
        self.pages = [TOWNS, self.arrive]
        with (
            patch("beidou_pilot.quick_service._DIALOG_SETTLE", 1),
            patch("beidou_pilot.quick_service._WAIT", 1),
            patch("time.sleep"),
        ):
            result = self.apply()
        self.assertEqual(result["status"], "arrived", result)
        self.assertEqual(self.commands, [("click", 40, 60), ("click", 40, 60)])

    def test_teleport_missing_payment_layout_expires_without_input(self):
        frames = iter([TOWNS])
        self.backend.read.side_effect = (
            lambda domain: next(frames, {**TOWNS, "choices": []}) if domain == "dialog" else self.read(domain)
        )
        result = self.apply()
        self.assertEqual(result["workflow"], {"step": "center_layout", "attempts": 0, "reason": "dialog_changed"})
        self.assertEqual(self.commands, [])

    def test_teleport_does_not_pay_when_category_dispatch_is_unknown_even_if_list_appears(self):
        def lost():
            self.dialog = TOWNS
            raise ClientError("script_center_publish_failed", "分类选择派发不明")

        self.dialog = MENU
        self.pages = [lost, self.arrive]
        result = self.apply()
        self.assertEqual((result["status"], result["reason"]), ("rejected", "script_center_publish_failed"))
        self.assertEqual(self.apply()["status"], "duplicate")
        self.assertEqual(self.commands, [("click", 40, 60)])
        self.assertEqual(self.mesos, 1200)

    def test_existing_destination_uses_actual_price_once_even_when_payment_ack_is_lost(self):
        def lost():
            raise ClientError("script_center_not_confirmed", "未知")

        label = "射手训练场（710金币）　　 　　适合 1 ~ 15 级玩家"
        self.dialog = page(4, [label], ((0, label), (1, "大木林（580金币）适合15~20级玩家")))
        self.pages = [lost]
        result = teleport_apply(self.backend, destination=104040000, request_id=REQUEST)
        self.assertEqual((result["status"], result["price"]), ("unknown", 710))
        self.assertEqual(result["workflow"], {"step": "teleport_pay", "attempts": 1, "reason": "arrival_not_confirmed"})
        self.assertEqual(teleport_apply(self.backend, destination=104040000, request_id=REQUEST)["status"], "duplicate")
        self.assertEqual(self.commands, [("click", 30, 60)])

    def test_existing_dialog_must_identify_the_requested_teleport_page(self):
        for self.dialog in (
            {**CLOSED, "registered_talk_count": None},
            {**home(1200, 300), "npc_id": 9000066},
            {**home(1200, 300), "choices": [{"link_id": 61, "text": "超级传送"}]},
            {**MENU, "choices": MENU["choices"][2:3]},
            {**MENU, "dialog_type": 1},
            {**MENU, "focused_talk_dialog_open": False},
            {**TOWNS, "focused_window": {"address": "0x9999", "type_name": "CUITalk"}},
            {**TOWNS, "registered_talk_count": 0, "script_dialog_open": False},
            {**TOWNS, "registered_talk_count": 2},
            {**TOWNS, "lines": ["其他功能"]},
            {**TOWNS, "choices": TOWNS["choices"] * 2},
            {**TOWNS, "choices": [*TOWNS["choices"], {"link_id": 0, "text": "新人福利"}]},
            page(4, ["扎昆BOSS（消耗38万金币）"], ((2, "扎昆BOSS（消耗38万金币）"),)),
            page(4, ["魔法密林"], ((2, "魔法密林"),)),
            OFFER,
            JOBS,
        ):
            with self.subTest(dialog=self.dialog):
                self.assertEqual(teleport_apply(self.backend, destination=101000000)["status"], "rejected")
                self.assertEqual(self.commands, [])

    def test_existing_page_cannot_authorize_payment_after_focus_or_shop_changes(self):
        for changed in ("dialog", "shop"):
            with self.subTest(changed=changed):
                self.dialog = TOWNS
                reads = 0

                def read(domain):
                    nonlocal reads
                    if domain == changed:
                        reads += 1
                        if reads > 1:
                            return {"open": True} if domain == "shop" else {**TOWNS, "focused_window": None}
                    return self.read(domain)

                self.backend.read.side_effect = read
                self.assertEqual(teleport_apply(self.backend, destination=101000000)["status"], "rejected")
                self.assertEqual(self.commands, [])

    def test_existing_pages_do_not_authorize_rewards_or_job_changes(self):
        self.state["character"]["job"] = 100
        for self.dialog in (home(1200, 300), MENU, TOWNS, OFFER, JOBS):
            with self.subTest(dialog=self.dialog):
                self.assertEqual(claim_newbie(self.backend)["reason"], "window_blocked")
                self.assertEqual(advance_job(self.backend, job=110)["reason"], "window_blocked")
                self.assertEqual(self.commands, [])

    def test_expired_frame_between_menu_and_payment_does_not_restart_teleport(self):
        self.pages = [home(1200, 300), MENU, TOWNS, self.arrive]
        expired = []

        def sample(run_id):
            self.assertEqual(run_id, "run")
            stale = self.dialog is TOWNS and not expired
            if stale:
                expired.append(len(self.commands))
            return {**self.state, "observed_at_ms": int(time.time() * 1000) - (2000 if stale else 0)}

        with (
            patch.dict(os.environ, {TOKEN_ENV: "fixture"}),
            patch("beidou_pilot.bridge.load_runtime", return_value=Mock(running=True, run_id="run")),
            patch.object(BridgeClient, "snapshot", self.real_snapshot),
            patch.object(BridgeClient, "_read_state", side_effect=sample),
        ):
            result = self.apply()
        self.assertEqual(expired, [3])
        self.assertEqual((result["status"], result["map_id"]), ("arrived", 101000000))
        self.assertEqual(len(self.commands), 4)

    def test_confirmed_click_staying_at_origin_blocks_route(self):
        self.pages = [home(1200, 300), MENU, TOWNS, CLOSED]
        result = self.apply()
        self.assertEqual((result["status"], result["reason"]), ("blocked", "teleport_blocked"))
        self.assertNotIn("map_id", result)
        self.assertEqual(self.apply()["status"], "duplicate")
        self.assertEqual(len(self.commands), 4)

    def test_live_price_replaces_catalog_even_on_success(self):
        def arrival():
            self.state.update(map_id=104040000, scene_generation=6)
            self.mesos -= 710
            return CLOSED

        maps = page(4, ["射手训练场"], ((0, "射手训练场（710金币）　　 　　适合 1 ~ 15 级玩家"),))
        self.pages = [home(1200, 300), MENU, maps, arrival]
        result = teleport_apply(self.backend, destination=104040000)
        self.assertEqual((result["status"], result["price"], result["map_id"]), ("arrived", 710, 104040000))

    def test_same_map_or_unknown_destination_does_not_open_center(self):
        for target in (100000000, 999999999):
            self.assertEqual(teleport_apply(self.backend, destination=target)["status"], "rejected")
        with self.assertRaises(ClientError):
            claim_newbie(self.backend, request_id="../bad")
        self.assertEqual(self.commands, [])

    def test_offscreen_choice_and_wrong_category_do_not_dispatch(self):
        for target in (551000000, 130000200):
            result = teleport_apply(self.backend, destination=target)
            self.assertEqual((result["status"], result["reason"]), ("rejected", "target_offscreen"))
            self.assertEqual(self.commands, [])
        self.pages = [
            home(1200, 300),
            MENU,
            {**TOWNS, "game_rect": {"left": 70, "right": 200, "top": 10, "bottom": 400}},
        ]
        self.assertEqual(self.apply()["reason"], "target_offscreen")
        self.dialog = CLOSED
        self.pages = [home(1200, 300), page(4, ["分类"], ((2, "BOSS地图"),))]
        self.assertEqual(teleport_apply(self.backend, destination=101000000)["reason"], "choice_changed")

    def test_reject_closed_wrong_destination_or_unpriced(self):
        for item in (CLOSED, page(4, ["其他"], ((2, "射手村（消耗8百金币）"),)), page(4, ["目标"], ((2, "魔法密林"),))):
            self.dialog = CLOSED
            self.pages = [home(1200, 300), MENU, item]
            result = teleport_apply(self.backend, destination=101000000)
            self.assertEqual(result["status"], "rejected")
            self.assertEqual(self.pages, [])

    def test_page_changes_before_click(self):
        self.pages = [home(1200, 300), MENU, TOWNS]

        def read(domain):
            observed = self.read(domain)
            if observed is TOWNS:
                self.dialog = MENU
            return observed

        self.backend.read.side_effect = read
        self.assertEqual(self.apply()["reason"], "dialog_changed")
        self.assertEqual(len(self.commands), 3)

    def test_teleport_relocates_the_same_fare_after_a_page_gap_but_does_not_change_the_order(self):
        for change in ({}, {"text": "魔法密林（消耗9百金币）"}, {"link_id": 3}):
            with self.subTest(change=change):
                self.state.update(map_id=100000000, scene_generation=5)
                self.commands.clear()
                self.dialog = CLOSED
                self.mesos = 1200
                choice = {
                    **TOWNS["choices"][0],
                    **change,
                    "game_rect": {"left": 130, "right": 150, "top": 70, "bottom": 90},
                }
                relocated = {**TOWNS, "choices": [choice]}
                self.pages = [home(1200, 300), MENU, relocated, self.arrive]
                frames = iter([CLOSED, TOWNS])

                def read(domain):
                    if domain == "dialog" and self.dialog is relocated:
                        return next(frames, relocated)
                    return self.read(domain)

                self.backend.read.side_effect = read
                with (
                    patch("beidou_pilot.quick_service._WAIT", 1),
                    patch("beidou_pilot.quick_service._DIALOG_SETTLE", 0.2),
                ):
                    result = teleport_apply(self.backend, destination=101000000)
                if change:
                    self.assertEqual((result["status"], result["reason"]), ("rejected", "dialog_changed"))
                    self.assertEqual((len(self.commands), self.mesos), (3, 1200))
                else:
                    self.assertEqual((result["status"], result["price"]), ("arrived", 800))
                    self.assertEqual((self.commands[-1], len(self.commands)), (("click", 140, 80), 4))

    def test_another_npc_after_a_short_gap_is_not_a_destination(self):
        self.pages = [home(1200, 300), MENU, CLOSED]

        def show_other(_):
            self.dialog = {**TOWNS, "npc_id": 9000066}

        with patch("beidou_pilot.quick_service._WAIT", 1), patch("time.sleep", side_effect=show_other):
            result = self.apply()
        self.assertEqual((result["status"], result["reason"]), ("rejected", "dialog_changed"))
        self.assertEqual(len(self.commands), 3)

    def test_teleport_retries_unsettled_dialog_before_click(self):
        cases = [
            (step, change)
            for step in range(3)
            for change in ({"focused_talk_dialog_open": False}, {"lines": ["页面尚未稳定"]})
        ]
        for attempt, (step, change) in enumerate(cases):
            with self.subTest(step=step, change=change):
                self.dialog = CLOSED
                self.mesos = 1200
                self.state.update(map_id=100000000, scene_generation=5)
                self.commands = []
                self.pages = [home(1200, 300), MENU, TOWNS, self.arrive]
                target = self.pages[step]
                reads = 0

                def read(domain):
                    nonlocal reads
                    observed = self.read(domain)
                    if domain == "dialog" and observed is target:
                        reads += 1
                        if reads == 2:
                            return {**observed, **change}
                    return observed

                self.backend.read.side_effect = read
                with (
                    patch("beidou_pilot.quick_service._DIALOG_SETTLE", 1.0),
                    patch("beidou_pilot.quick_service.time.sleep"),
                ):
                    result = teleport_apply(self.backend, destination=101000000, request_id=f"{attempt:032x}")
                self.assertEqual((result["status"], result["map_id"]), ("arrived", 101000000))
                self.assertEqual(reads, 3)
                self.assertEqual(
                    self.commands,
                    [("open", None, None), ("click", 385, 60), ("click", 40, 60), ("click", 40, 60)],
                )

    def test_reject_identity_change_or_lua(self):
        self.state["scripts"] = [{"status": "running", "control_released": False}]
        self.assertEqual(self.apply()["reason"], "input_busy")
        self.assertEqual(self.commands, [])
        self.state["scripts"] = []

        def change():
            self.state["scene_generation"] = 6
            return MENU

        self.pages = [home(1200, 300), change]
        self.assertEqual(teleport_apply(self.backend, destination=101000000)["reason"], "scene_changed")

    def test_unknown_not_replayed(self):
        def lost():
            raise ClientError("script_center_not_confirmed", "未知")

        self.pages = [home(1200, 300), MENU, TOWNS, lost]
        result = self.apply()
        self.assertEqual(result["status"], "unknown")
        self.assertEqual(result["workflow"], {"step": "teleport_pay", "attempts": 1, "reason": "arrival_not_confirmed"})
        self.assertEqual(self.apply()["status"], "duplicate")
        self.assertEqual(len(self.commands), 4)

    def test_arrival_can_precede_final_click_receipt(self):
        def lost_after_arrival():
            self.arrive()
            raise ClientError("script_center_not_confirmed", "换图时点击回执未到")

        self.pages = [home(1200, 300), MENU, TOWNS, lost_after_arrival]
        result = self.apply()
        self.assertEqual((result["status"], result["map_id"]), ("arrived", 101000000))
        self.assertEqual(len(self.commands), 4)

    def test_menu_timeout_preserves_requested_destination_without_claiming_arrival(self):
        def lost():
            raise ClientError("script_center_not_confirmed", "翻页未确认")

        self.pages = [home(1200, 300), lost]
        result = self.apply()
        self.assertEqual((result["status"], result["destination"]), ("rejected", 101000000))
        self.assertEqual(result["reason"], "script_center_not_confirmed")
        self.assertNotIn("map_id", result)
        self.assertNotIn("price", result)
        self.assertEqual(len(self.commands), 2)

    def test_long_load_waits_for_destination(self):
        elapsed = 0

        def loading():
            self.state.update(ready=False, character=None)
            raise ClientError("script_center_publish_failed", "发布结果未知")

        def tick(seconds):
            nonlocal elapsed
            elapsed += 5
            if elapsed == 30:
                self.state.update(ready=True, character={"id": 42}, map_id=101000000, scene_generation=6)

        self.pages = [home(1200, 300), MENU, TOWNS, loading]
        with patch("beidou_pilot.quick_service.time") as clock, patch("beidou_pilot.quick_service._WAIT", 20):
            clock.monotonic.side_effect = lambda: elapsed
            clock.sleep.side_effect = tick
            result = self.apply()
        self.assertEqual((result["status"], result["map_id"], elapsed), ("arrived", 101000000, 30))
        self.assertEqual(self.apply()["status"], "duplicate")
        self.assertEqual(len(self.commands), 4)

    def test_stale_bridge_cannot_renew_loading_budget_or_replay(self):
        elapsed = 0

        def open_menu():
            nonlocal elapsed
            elapsed += 10
            return home(1200, 300)

        def snapshot():
            if len(self.commands) == 4:
                raise ClientError("stale_bridge_state", "长帧")
            return self.state.copy()

        def tick(seconds):
            nonlocal elapsed
            elapsed += 5
            self.assertLessEqual(elapsed, 35)

        self.pages = [open_menu, MENU, TOWNS, CLOSED]
        with (
            patch.object(BridgeClient, "snapshot", side_effect=snapshot),
            patch("beidou_pilot.quick_service.time") as clock,
            patch("beidou_pilot.quick_service._WAIT", 20),
            patch("beidou_pilot.quick_service._TRAVEL_BUDGET", 35),
        ):
            clock.monotonic.side_effect = lambda: elapsed
            clock.sleep.side_effect = tick
            result = self.apply()
        self.assertEqual((elapsed, result["status"], result["reason"]), (35, "unknown", "stale_bridge_state"))
        self.assertNotIn("map_id", result)
        self.assertEqual(self.apply()["status"], "duplicate")
        self.assertEqual(len(self.commands), 4)

    def test_landing_must_belong_to_same_character(self):
        def changed():
            self.state.update(character={"id": 43}, map_id=101000000, scene_generation=6)
            return CLOSED

        self.pages = [home(1200, 300), MENU, TOWNS, changed]
        result = self.apply()
        self.assertEqual((result["status"], result["reason"]), ("unknown", "identity_changed"))

    def test_closed_page_cannot_be_replaced_by_a_new_dialog(self):
        self.pages = [home(1200, 300), MENU, CLOSED]
        with patch("beidou_pilot.quick_service._WAIT", 3):
            self.assertEqual(self.apply()["reason"], "dialog_closed")
        self.assertEqual(len(self.commands), 3)

    def test_reject_unfocused_or_ambiguous_destination_before_payment(self):
        for change in ({"focused_talk_dialog_open": False}, {"registered_talk_count": 2}):
            self.dialog = CLOSED
            self.pages = [home(1200, 300), MENU, {**TOWNS, **change}]
            self.assertEqual(teleport_apply(self.backend, destination=101000000)["reason"], "dialog_changed")
        self.assertEqual(len(self.commands), 6)

    def test_focused_script_dialog_may_not_be_in_the_normal_dialog_list(self):
        menu = {**home(1200, 300), "registered_talk_count": 0, "script_dialog_open": True}
        self.pages = [menu, MENU, TOWNS, self.arrive]
        self.assertEqual(self.apply()["status"], "arrived")

    def test_cannot_accept_reward_above_either_wallet_limit(self):
        for self.mesos, cash in ((2_147_000_000, 0), (0, 2_147_000_000)):
            self.dialog = CLOSED
            self.pages = [home(self.mesos, cash), OFFER]
            self.assertEqual(claim_newbie(self.backend)["reason"], "reward_overflow")
        self.assertEqual(len(self.commands), 4)

    def test_wrong_landing_is_not_a_blocked_route(self):
        def elsewhere():
            self.state.update(map_id=102000000, scene_generation=6)
            return CLOSED

        self.pages = [home(1200, 300), MENU, TOWNS, elsewhere]
        result = self.apply()
        self.assertEqual((result["status"], result["reason"]), ("unknown", "arrival_not_confirmed"))
        self.assertNotIn("map_id", result)
