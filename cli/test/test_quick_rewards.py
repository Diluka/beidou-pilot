"""按 1.12 原生对话回放签到及分档奖励；不以点击成功代替到账。"""

from unittest.mock import patch

from beidou_pilot.cli import dispatch, parser
from beidou_pilot.errors import ClientError
from beidou_pilot.quick_rewards import TIERS, claim_daily, claim_online
from beidou_pilot.quick_service import claim_newbie
from .test_quick_service import CLOSED, OFFER, REQUEST, QuickServiceCase, home, page

SIGN = page(0, ["签到成功"], buttons=(1, 2))
SIGNED = page(0, ["您已经签到过了，请明天再来"], buttons=(1, 2))
LABELS = {10: "10分钟", 30: "30分钟", 60: "  1小时", 120: "  2小时", 240: "  4小时", 360: "  6小时", 480: "  8小时"}


def menu(minutes, clock, claimed=()):
    lines = [
        "亲爱的玩家：测试，感谢您持续在线支持！",
        "今日已累积在线：" + clock,
        "我们为您准备了丰厚的在线时长奖励，点击领取下方的奖励：",
    ]
    choices = []
    for link, (tier, label) in enumerate(LABELS.items()):
        action = "\t  已领" if tier in claimed else "领取" if minutes >= tier else "查看"
        lines.append(f"{action}【{label}】在线奖励 ")
        if tier not in claimed:
            choices.append((link, lines[-1]))
    lines.extend(["【领取说明】", " · 每日0点重置累计时长", " · 背包空间不足将不会发放奖励"])
    return page(4 if choices else 0, lines, tuple(choices), (2,) if choices else (1, 2))


def offer(tier, lines):
    return page(1, [f"【{LABELS[tier]}】在线奖励列表", *lines, "你已满足领取条件，是否领取奖励？"], buttons=(6, 7, 2))


TEN = ["     × 10000", "    北斗卫星指导书 × 5"]
HOUR = ["     × 100000", "    点券 × 1000", "    北斗卫星指导书 × 15"]
FOUR = ["     × 200000", "    点券 × 4000", "    北斗卫星指导书 × 25", "    绝对音感 × 1"]


class TestQuickRewards(QuickServiceCase):
    def setUp(self):
        super().setUp()
        self.options.write_text("manage_rewards=1\n")
        self.enterContext(patch("beidou_pilot.quick_service.time.sleep"))
        self.enterContext(patch("beidou_pilot.quick_service._REWARD_CLOSE_WAIT", 0))
        self.clock = self.enterContext(patch("beidou_pilot.quick_service.time.time", return_value=1234))
        self.books = {"inventory_type": 2, "item_id": 2430033, "slot": 1, "quantity": 5}
        self.notes = {"inventory_type": 4, "item_id": 4310000, "slot": 1, "quantity": 2}
        self.inventory = {
            "instance_id": "test",
            "client": {"run_id": "run"},
            "scene_generation": 5,
            "native_values_valid": True,
            "capacities": {"2": 40, "4": 40},
            "items": [self.books, self.notes],
        }

    def read(self, domain):
        if domain == "inventory":
            return self.inventory
        return super().read(domain)

    def test_disabled_rewards_skip_daily_and_online_submission(self):
        self.options.write_text("")
        for result in (claim_daily(self.backend), claim_online(self.backend, tier=10)):
            self.assertEqual(result["reason"], "management_disabled")
            self.assertFalse(result["reward_submitted"])
        self.assertEqual(self.commands, [])

    def test_daily_immediate_grant_and_preexisting_stack(self):
        def sign():
            self.books["quantity"] += 1
            return SIGN

        self.pages = [home(1200, 300), sign, CLOSED]
        result = dispatch(self.backend, parser().parse_args(["quick", "claim", "daily", "--request-id", REQUEST]))
        self.assertEqual(
            (result["status"], result["reward"], result["item"], result["item_id"], result["quantity"]),
            ("claimed", "daily", "北斗卫星指导书", 2430033, 1),
        )
        self.assertEqual((result["quantity_before"], result["quantity_after"]), (5, 6))
        self.assertEqual(claim_daily(self.backend, request_id=REQUEST)["status"], "duplicate")
        self.assertEqual(self.commands, [("open", None, None), ("click", 35, 60), ("click", 40, 190)])
        self.pages = [home(1200, 300), SIGNED, CLOSED]
        self.assertEqual(claim_daily(self.backend)["status"], "already_claimed")
        self.assertEqual(self.dialog, CLOSED)

    def test_signing_needs_trustworthy_free_consumable_slot_before_registration(self):
        for change, reason in (
            ({"capacities": {"2": 1}}, "inventory_full"),
            ({"capacities": {}}, "inventory_unavailable"),
            ({"native_values_valid": False}, "inventory_unavailable"),
            ({"client": {"run_id": "other"}}, "inventory_unavailable"),
            ({"scene_generation": 6}, "inventory_unavailable"),
        ):
            with self.subTest(change=change), patch.dict(self.inventory, change):
                result = claim_daily(self.backend)
                self.assertEqual((result["status"], result["reason"]), ("rejected", reason))
        self.assertFalse(self.commands)

    def test_daily_interrupted_by_other_dialog_does_not_replay_or_answer_it(self):
        guide = {**page(0, ["教程"], buttons=(2, 8193)), "npc_id": 9010000}
        self.pages = [home(1200, 300), guide]
        result = claim_daily(self.backend, request_id=REQUEST)
        self.assertEqual((result["status"], result["reason"]), ("unknown", "dialog_changed"))
        self.assertNotIn("reward_submitted", result)
        self.assertEqual(claim_daily(self.backend, request_id=REQUEST)["status"], "duplicate")
        self.assertEqual(self.commands, [("open", None, None), ("click", 35, 60)])

    def test_signing_text_alone_is_unknown_and_never_repeated(self):
        self.pages = [home(1200, 300), SIGN, CLOSED]
        result = claim_daily(self.backend, request_id=REQUEST)
        self.assertEqual(result["status"], "unknown")
        self.assertEqual(result["workflow"], {"step": "daily_books", "attempts": 0, "reason": "reward_mismatch"})
        self.assertNotIn("reward_submitted", result)
        self.assertEqual(claim_daily(self.backend, request_id=REQUEST)["status"], "duplicate")
        self.assertEqual(len(self.commands), 3)

    def test_delayed_book_only_rereads_inventory_after_sign_in(self):
        self.pages = [home(1200, 300), SIGN, CLOSED]
        quantities = iter((5, 5, 5, 6))

        def read(domain):
            if domain == "inventory":
                self.books["quantity"] = next(quantities)
            return self.read(domain)

        self.backend.read.side_effect = read
        with patch("beidou_pilot.quick_service._WAIT", 1):
            result = claim_daily(self.backend)
        self.assertEqual((result["status"], result["quantity_after"]), ("claimed", 6))
        self.assertEqual(self.commands, [("open", None, None), ("click", 35, 60), ("click", 40, 190)])

    def test_online_home_rechecks_layout_without_reopening_or_replaying(self):
        first, moved = home(1200, 300), home(1200, 300)
        first["buttons"][0].update(layout_x=0, layout_y=0)
        moved["buttons"][0].update(game_x=100, layout_x=90, layout_y=170)
        moved["choices"][-1]["game_rect"].update(left=80, right=100)
        self.pages = [first, menu(10, "10分钟", (10,)), CLOSED]

        def read(domain):
            current = self.read(domain)
            if domain == "dialog" and current is first:
                self.dialog = moved
            return current

        self.backend.read.side_effect = read
        with patch("beidou_pilot.quick_service._REWARD_CLOSE_WAIT", 1):
            result = claim_online(self.backend, tier=10)
        self.assertEqual(result["status"], "already_claimed")
        self.assertEqual(self.commands, [("open", None, None), ("click", 90, 60), ("click", 70, 190)])

    def test_reward_layout_timeout_only_ends_stable_bound_home(self):
        first, moved = home(1200, 300), home(1200, 300)
        moved["buttons"][0]["game_x"] = 105
        frames = iter([first, moved, moved])
        self.pages = [first, CLOSED]

        def read(domain):
            if domain == "dialog" and len(self.commands) == 1:
                return next(frames)
            return self.read(domain)

        self.backend.read.side_effect = read
        result = claim_online(self.backend, tier=10, request_id=REQUEST)
        self.assertEqual(
            (result["status"], result["reason"], result["reward_submitted"]),
            ("rejected", "reward_layout_changed", False),
        )
        self.assertNotIn("close_error", result)
        self.assertEqual(self.dialog, CLOSED)
        self.assertEqual(self.commands, [("open", None, None), ("click", 115, 190)])
        self.assertEqual(claim_online(self.backend, tier=10, request_id=REQUEST)["status"], "duplicate")

    def test_reward_cleanup_stops_on_replacement_or_scene_change(self):
        first, moved = home(1200, 300), home(1200, 300)
        moved["buttons"][0]["game_x"] = 105
        for reason in ("scene_changed", "dialog_changed", "window_blocked"):
            with self.subTest(reason=reason):
                self.dialog = CLOSED
                self.commands.clear()
                self.pages = [first]
                frames = iter([first, moved])

                def read(domain):
                    if len(self.commands) == 1:
                        if domain == "dialog":
                            frame = next(frames, None)
                            if frame:
                                self.dialog = frame
                                return frame
                            if reason == "scene_changed":
                                self.state["scene_generation"] += 1
                            return {**moved, "focused_talk_dialog_open": False}
                        if domain == "shop" and self.dialog is moved and reason == "window_blocked":
                            return {"open": True}
                    return self.read(domain)

                self.state["scene_generation"] = 5
                self.backend.read.side_effect = read
                result = claim_daily(self.backend)
                self.assertEqual((result["reason"], result["close_error"]), ("reward_layout_changed", reason))
                self.assertEqual(self.commands, [("open", None, None)])

    def test_daily_link_without_coordinates_only_ends_its_own_page(self):
        first = home(1200, 300)
        first["choices"][-2]["game_rect"] = None
        self.pages = [first, CLOSED]
        result = claim_daily(self.backend)
        self.assertEqual((result["status"], result["reward_submitted"]), ("rejected", False))
        self.assertEqual(self.commands, [("open", None, None), ("click", 70, 190)])

    def test_reward_drift_or_lost_focus_never_grants_or_closes(self):
        first = home(1200, 300)
        for change in (
            {"dialog_address": "0x87654321"},
            {"npc_id": 9010000},
            {"dialog_type": 1},
            {"lines": ["其他页面"]},
            {"choices": first["choices"][:-1]},
            {"buttons": [{"control_id": 6}]},
            {"buttons": first["buttons"] * 2},
            {"focused_talk_dialog_open": False},
            {"focused_window": {"address": "0x87654321", "type_name": "CUITalk"}},
            {"registered_talk_count": 2},
            CLOSED,
        ):
            with self.subTest(change=change):
                self.dialog = CLOSED
                self.commands.clear()
                self.pages = [first]

                def read(domain):
                    current = self.read(domain)
                    if domain == "dialog" and current is first:
                        self.dialog = {**first, **change}
                    return current

                self.backend.read.side_effect = read
                result = claim_daily(self.backend)
                self.assertEqual(
                    (result["status"], result["reason"], result["reward_submitted"]),
                    ("rejected", "dialog_changed", False),
                )
                self.assertEqual(self.commands, [("open", None, None)])

    def test_menu_handoff_can_have_one_empty_observation(self):
        self.pages = [home(1200, 300), CLOSED, CLOSED]

        def read(domain):
            current = self.read(domain)
            if domain == "dialog" and len(self.commands) == 2 and current == CLOSED:
                self.dialog = menu(22, "22分钟", (10,))
            return current

        self.backend.read.side_effect = read
        with patch("beidou_pilot.quick_service._WAIT", 1):
            result = claim_online(self.backend, tier=10)
        self.assertEqual((result["status"], result["claimed_tiers"]), ("already_claimed", [10]))
        self.assertEqual(self.commands, [("open", None, None), ("click", 40, 60), ("click", 70, 190)])

    def test_online_lost_link_ack_uses_exact_menu_and_offer_once(self):
        # 入口、档位、领后复查均可能在回执超时时已经翻页；只有确认页的“是”发奖。
        def lost(next_page):
            def select():
                self.dialog = next_page
                raise ClientError("script_center_not_confirmed", "未确认选择。", {"deadline_ms": 1234500})

            return select

        def grant():
            self.books["quantity"] += 5
            self.mesos += 10000
            return page(0, TEN, buttons=(1, 2))

        self.pages = [
            home(1200, 300),
            lost(menu(10, "10分钟")),
            lost(offer(10, TEN)),
            grant,
            CLOSED,
            home(11200, 300),
            lost(menu(10, "10分钟", (10,))),
            CLOSED,
        ]
        with patch("beidou_pilot.quick_service.time.sleep") as wait:
            result = claim_online(self.backend, tier=10, request_id=REQUEST)
        self.assertEqual((result["status"], result["claimed_tiers"]), ("claimed", [10]))
        self.assertNotIn("workflow", result)
        self.assertEqual([call.args[0] for call in wait.call_args_list], [0.5, 0.5, 0.6, 0.5])
        self.assertEqual(self.commands.count(("click", 40, 60)), 2)
        self.assertEqual(self.commands.count(("click", 30, 60)), 1)
        self.assertEqual(self.commands.count(("click", 190, 190)), 1)
        self.assertEqual(claim_online(self.backend, tier=10, request_id=REQUEST)["status"], "duplicate")

    def test_online_lost_selection_does_not_grant_on_unrelated_or_ambiguous_page(self):
        for after in (
            offer(60, HOUR),
            {**offer(10, TEN), "npc_id": 9010000},
            {**offer(10, TEN), "focused_talk_dialog_open": False},
            {**offer(10, TEN), "buttons": [{"control_id": 6}]},
            {**offer(10, TEN), "lines": ["其他交易"]},
        ):
            with self.subTest(after=after):

                def lost():
                    self.dialog = after
                    raise ClientError("script_center_not_confirmed", "未确认选择。")

                self.dialog = CLOSED
                self.commands.clear()
                self.pages = [home(1200, 300), menu(10, "10分钟"), lost]
                result = claim_online(self.backend, tier=10)
                self.assertEqual(result["reward_submitted"], False)
                self.assertEqual(len(self.commands), 3)

    def reject_selection(self):
        raise ClientError("script_center_rejected", "未发送选择。", {"step": "select"})

    def test_rejected_online_link_only_ends_original_page_without_replay(self):
        for pages, clicks in (
            ([home(1200, 300)], [("click", 40, 60)]),
            ([home(1200, 300), menu(30, "30分钟")], [("click", 40, 60), ("click", 35, 60)]),
        ):
            with self.subTest(clicks=clicks):
                self.commands.clear()
                self.dialog = CLOSED
                pages[-1]["seq"] = 47
                self.pages = [*pages, self.reject_selection, CLOSED]
                request = str(len(pages)) * 32
                result = claim_online(self.backend, tier=30, request_id=request)
                self.assertEqual((result["status"], result["reason"]), ("rejected", "script_center_rejected"))
                self.assertFalse(result["reward_submitted"])
                self.assertNotIn("close_error", result)
                self.assertEqual(self.dialog, CLOSED)
                self.assertEqual(claim_online(self.backend, tier=30, request_id=request)["status"], "duplicate")
                self.assertEqual(self.commands[1:], [*clicks, ("close", 47, None)])

    def test_rejected_online_link_keeps_reason_when_close_unconfirmed(self):
        self.pages = [{**home(1200, 300), "seq": 48}, self.reject_selection, home(1200, 300)]
        result = claim_online(self.backend, tier=30)
        self.assertEqual((result["status"], result["reason"]), ("rejected", "script_center_rejected"))
        self.assertEqual((result["message"], result["details"]), ("未发送选择。", {"step": "select"}))
        self.assertEqual(result["close_error"], "page_not_confirmed")
        self.assertEqual(self.commands[1:], [("click", 40, 60), ("close", 48, None)])

    def test_rejected_online_link_reports_changed_target_separately(self):
        def changed():
            raise ClientError("script_center_rejected", "关窗目标已变化。", {"reason": "npc_page_mismatch"})

        self.pages = [{**home(1200, 300), "seq": 49}, self.reject_selection, changed]
        result = claim_online(self.backend, tier=30)
        self.assertEqual((result["reason"], result["close_error"]), ("script_center_rejected", "npc_page_mismatch"))
        self.assertFalse(result["reward_submitted"])
        self.assertEqual(self.commands[1:], [("click", 40, 60), ("close", 49, None)])

    def test_rejected_online_link_never_ends_changed_or_blocked_page(self):
        for after, reason in (
            (menu(30, "30分钟"), "dialog_changed"),
            ({**home(1200, 300), "focused_talk_dialog_open": False}, "dialog_changed"),
            ({**home(1200, 300), "registered_talk_count": 2}, "dialog_changed"),
            (home(1200, 300), "window_blocked"),
        ):
            with self.subTest(after=after):

                def blocked(domain):
                    return {"open": True} if domain == "shop" else self.read(domain)

                def reject():
                    self.dialog = after
                    if reason == "window_blocked":
                        self.backend.read.side_effect = blocked
                    self.reject_selection()

                self.backend.read.side_effect = self.read
                self.dialog = CLOSED
                self.commands.clear()
                self.pages = [home(1200, 300), reject]
                result = claim_online(self.backend, tier=30)
                self.assertEqual((result["reason"], result["close_error"]), ("script_center_rejected", reason))
                self.assertEqual(self.commands[1:], [("click", 40, 60)])

    def test_unconfirmed_selection_still_on_menu_only_ends_after_expiry(self):
        def lost():
            raise ClientError("script_center_publish_failed", "选择结果未知。")

        self.pages = [home(1200, 300), menu(10, "10分钟"), lost, CLOSED]
        with patch("beidou_pilot.quick_service.time.sleep") as wait:
            result = claim_online(self.backend, tier=10)
        self.assertGreaterEqual(sum(call.args[0] for call in wait.call_args_list), 2.0)
        self.assertEqual((result["status"], result["reward_submitted"]), ("unknown", False))
        self.assertEqual(self.commands[-2:], [("click", 30, 60), ("click", 70, 190)])
        self.assertEqual(self.dialog, CLOSED)

    def test_confirmation_waits_for_receipt_after_short_empty_frame(self):
        def grant():
            self.books["quantity"] += 5
            self.mesos += 10000
            return CLOSED

        def read(domain):
            current = self.read(domain)
            if domain == "dialog" and len(self.commands) == 4 and current == CLOSED:
                self.dialog = page(0, TEN, buttons=(1, 2))
            return current

        self.pages = [
            home(1200, 300),
            menu(10, "10分钟"),
            offer(10, TEN),
            grant,
            CLOSED,
            home(11200, 300),
            menu(10, "10分钟", (10,)),
            CLOSED,
        ]
        self.backend.read.side_effect = read
        with patch("beidou_pilot.quick_service._WAIT", 1):
            self.assertEqual(claim_online(self.backend, tier=10)["status"], "claimed")
        self.assertEqual(self.commands.count(("click", 190, 190)), 1)

    def half_hour_claim(self, *after_close):
        rows = ["× 50000", "点券 × 1000", "北斗卫星指导书 × 10"]

        def grant():
            self.mesos += 50000
            self.books["quantity"] += 10
            return page(0, rows, buttons=(1, 2))

        self.dialog = CLOSED
        self.commands.clear()
        self.pages = [
            home(self.mesos, 300),
            menu(30, "30分钟", (10,)),
            offer(30, rows),
            grant,
            CLOSED,
            home(self.mesos + 50000, 1300),
            {**menu(30, "30分钟", (10, 30)), "seq": 71},
            *after_close,
        ]
        return claim_online(self.backend, tier=30)

    def test_online_recheck_retries_only_end_on_same_claimed_menu(self):
        stuck = {**menu(30, "30分钟", (10, 30)), "seq": 78}
        stuck["buttons"][0]["game_x"] += 5
        with (
            patch("beidou_pilot.quick_service.time.monotonic", side_effect=range(100)),
            patch("beidou_pilot.quick_service._REWARD_CLOSE_WAIT", 2),
        ):
            result = self.half_hour_claim(stuck, CLOSED)
        self.assertEqual(
            (result["status"], result["claimed_tiers"], result["close_attempts"]), ("claimed", [10, 30], 1)
        )
        self.assertNotIn("close_error", result)
        self.assertEqual(self.commands[7:], [("close", 71, None), ("close", 78, None)])
        self.assertEqual(self.commands.count(("click", 190, 190)), 1)
        self.assertEqual(self.dialog, CLOSED)

    def test_online_recheck_stops_after_one_retry_without_losing_claim(self):
        stuck = {**menu(30, "30分钟", (10, 30)), "seq": 78}
        result = self.half_hour_claim(stuck, stuck)
        self.assertEqual((result["status"], result["close_error"]), ("claimed", "page_not_confirmed"))
        self.assertEqual(
            result["workflow"], {"step": "reward_menu_close", "attempts": 2, "reason": "page_not_confirmed"}
        )
        self.assertEqual(result["close_attempts"], 1)  # 结果页与复查菜单独立计数。
        self.assertEqual(self.commands[7:], [("close", 71, None), ("close", 78, None)])

    def test_online_recheck_lost_end_ack_waits_for_closure_without_replay(self):
        def lost():
            raise ClientError("script_center_not_confirmed", "未收到关窗回执。")

        def read(domain):
            current = self.read(domain)
            if domain == "dialog" and len(self.commands) == 8:
                self.dialog = CLOSED
            return current

        self.backend.read.side_effect = read
        result = self.half_hour_claim(lost)
        self.assertEqual(result["status"], "claimed")
        self.assertNotIn("close_error", result)
        self.assertEqual(self.commands[7:], [("close", 71, None)])

    def test_online_recheck_never_rebinds_to_changed_page(self):
        original = menu(30, "30分钟", (10, 30))
        other = {**original, "dialog_address": "0x11", "focused_window": {"address": "0x11", "type_name": "CUITalk"}}
        for changed, reason in (
            (other, "dialog_changed"),
            ({**original, "focused_talk_dialog_open": False}, "dialog_changed"),
            ({**original, "lines": ["其他页面"]}, "dialog_changed"),
            ({**original, "choices": original["choices"][1:]}, "dialog_changed"),
            ({**original, "buttons": [{"control_id": 8193}]}, "dialog_changed"),
            ({"dialog_open": None, "dialog_address": None}, "page_not_confirmed"),
        ):
            with self.subTest(reason=reason, changed=changed):
                result = self.half_hour_claim(changed)
                self.assertEqual((result["status"], result["close_error"]), ("claimed", reason))
                self.assertEqual(self.commands[7:], [("close", 71, None)])

    def hour_claim(self, *after_confirm):
        def grant():
            self.books["quantity"] += 15
            self.mesos += 100000
            return page(0, HOUR, buttons=(1, 2))

        self.pages = [
            home(self.mesos, 300),
            menu(106, "1小时46分钟", (10, 30)),
            offer(60, HOUR),
            grant,
            *after_confirm,
            home(self.mesos + 100000, 1300),
            menu(106, "1小时46分钟", (10, 30, 60)),
            CLOSED,
        ]
        return claim_online(self.backend, tier=60, request_id=REQUEST)

    def test_same_receipt_relocates_confirm_then_ends_without_reclaiming(self):
        moved = page(0, HOUR, buttons=(1, 2))
        moved["buttons"][0]["game_x"] = 210
        moved["buttons"][1]["game_x"] = 80
        result = self.hour_claim(moved, moved, CLOSED)
        self.assertEqual((result["status"], result["close_attempts"]), ("claimed", 3))
        self.assertEqual(result["claimed_tiers"], [10, 30, 60])
        self.assertEqual(self.commands[4:7], [("click", 40, 190), ("click", 220, 190), ("click", 90, 190)])
        self.assertEqual(self.commands.count(("click", 190, 190)), 1)
        self.assertEqual((result["quantity_after"], result["mesos_after"], result["cash_after"]), (20, 101200, 1300))
        self.assertEqual(self.dialog, CLOSED)
        self.assertFalse(self.pages)

    def test_lost_grant_ack_still_recognizes_and_closes_exact_receipt(self):
        def grant_without_ack():
            self.books["quantity"] += 1
            self.dialog = SIGN
            raise ClientError("script_center_not_confirmed", "未收到签到点击回执")

        self.pages = [home(1200, 300), grant_without_ack, SIGN, CLOSED]
        result = claim_daily(self.backend)
        self.assertEqual((result["status"], result["close_attempts"]), ("claimed", 2))
        self.assertEqual(self.commands.count(("click", 35, 60)), 1)
        self.assertEqual(self.dialog, CLOSED)

    def test_lost_close_ack_observes_closed_before_any_retry(self):
        def missed_ack():
            self.dialog = CLOSED
            raise ClientError("script_center_not_confirmed", "未收到关窗回执")

        result = self.hour_claim(missed_ack)
        self.assertEqual((result["status"], result["close_attempts"]), ("claimed", 1))
        self.assertEqual(self.commands[5], ("open", None, None))
        self.assertFalse(self.pages)

    def test_receipt_waits_for_buttons_and_rechecks_moving_layout_before_dispatch(self):
        # 原生采集中控件列表变动时先有正文，没有按钮；随后按钮还会移动一次。
        moved = page(0, HOUR, buttons=(1, 2))
        moved["buttons"][0]["game_x"] = 125
        frames = iter([page(0, HOUR), page(0, HOUR), page(0, HOUR, buttons=(1, 2)), moved])

        def read(domain):
            if domain == "dialog" and len(self.commands) == 4:
                return next(frames, moved)
            return self.read(domain)

        self.backend.read.side_effect = read
        with patch("beidou_pilot.quick_service._REWARD_CLOSE_WAIT", 1):
            result = self.hour_claim(CLOSED)
        self.assertEqual((result["status"], result["close_attempts"]), ("claimed", 1))
        self.assertEqual(self.commands[4], ("click", 135, 190))
        self.assertEqual(self.commands.count(("click", 190, 190)), 1)

    def test_null_transition_after_click_can_only_observe_closure(self):
        transition = {"dialog_open": None, "dialog_address": None, "buttons": [], "lines": [], "choices": []}

        def read(domain):
            current = self.read(domain)
            if domain == "dialog" and current is transition:
                self.dialog = CLOSED
            return current

        self.backend.read.side_effect = read
        with patch("beidou_pilot.quick_service._REWARD_CLOSE_WAIT", 1):
            result = self.hour_claim(transition)
        self.assertEqual((result["status"], result["close_attempts"]), ("claimed", 1))
        self.assertEqual(self.commands[5], ("open", None, None))

    def test_null_transition_does_not_allow_retry_on_reappearing_page(self):
        transition = {"dialog_open": None, "dialog_address": None, "buttons": [], "lines": [], "choices": []}

        def read(domain):
            current = self.read(domain)
            if domain == "dialog" and current is transition:
                self.dialog = page(0, HOUR, buttons=(1, 2))
            return current

        self.backend.read.side_effect = read
        with (
            patch("beidou_pilot.quick_service.time.monotonic", side_effect=range(100)),
            patch("beidou_pilot.quick_service._REWARD_CLOSE_WAIT", 2),
        ):
            result = self.hour_claim(transition)
        self.assertEqual((result["status"], result["close_attempts"]), ("unknown", 1))
        self.assertEqual(self.commands[4:], [("click", 40, 190)])

    def test_persistent_receipt_stops_after_end_and_never_reopens_or_repeats(self):
        stuck = page(0, HOUR, buttons=(1, 2))
        result = self.hour_claim(stuck, stuck, stuck)
        self.assertEqual((result["status"], result["reason"]), ("unknown", "reward_close_unconfirmed"))
        self.assertEqual(result["close_attempts"], 3)
        self.assertEqual(
            result["workflow"], {"step": "reward_close", "attempts": 3, "reason": "reward_close_unconfirmed"}
        )
        self.assertEqual(result["close_error"], "reward_close_unconfirmed")
        self.assertNotIn("reward_submitted", result)
        self.assertEqual(claim_online(self.backend, tier=60, request_id=REQUEST)["status"], "duplicate")
        self.assertEqual(self.commands[4:], [("click", 40, 190), ("click", 40, 190), ("click", 70, 190)])
        self.assertEqual(self.commands.count(("click", 190, 190)), 1)

    def test_lost_final_close_ack_counts_all_inputs_not_just_the_last_wait(self):
        def lost():
            raise ClientError("script_center_not_confirmed", "结束回执丢失")

        stuck = page(0, HOUR, buttons=(1, 2))
        with patch("time.monotonic", side_effect=range(100)):
            result = self.hour_claim(stuck, stuck, lost)
        self.assertEqual(self.commands[4:], [("click", 40, 190), ("click", 40, 190), ("click", 70, 190)])
        self.assertEqual(result["close_attempts"], 3)
        self.assertEqual(
            result["workflow"], {"step": "reward_close", "attempts": 3, "reason": "reward_close_unconfirmed"}
        )
        self.assertEqual(result["status"], "unknown")

    def test_replaced_receipt_or_changed_focus_must_not_be_clicked(self):
        for change in (
            {"dialog_address": "0x98765432"},
            {"npc_id": 9010000},
            {"lines": TEN},
            {"dialog_type": 1},
            {"choices": [{"link_id": 0}]},
            {"focused_talk_dialog_open": False},
            {"focused_window": {"address": "0x98765432", "type_name": "CUITalk"}},
            {"registered_talk_count": 2},
            {"buttons": [{"control_id": 6}]},
        ):
            with self.subTest(change=change):
                self.dialog = CLOSED
                self.commands.clear()
                self.pages = [home(1200, 300), SIGNED, {**SIGNED, **change}]
                result = claim_daily(self.backend)
                self.assertEqual(
                    (result["status"], result["close_error"]), ("already_claimed", "reward_dialog_changed")
                )
                self.assertEqual(len(self.commands), 3)

    def test_identity_change_during_close_wait_prevents_more_input(self):
        def switch_scene():
            self.state["scene_generation"] += 1
            return page(0, HOUR, buttons=(1, 2))

        result = self.hour_claim(switch_scene)
        self.assertEqual((result["status"], result["close_error"]), ("unknown", "scene_changed"))
        self.assertEqual(len(self.commands), 5)

    def test_midnight_cannot_confirm_a_previous_days_offer(self):
        midnight = 86400 - 8 * 3600

        def late_page():
            self.clock.return_value = midnight + 1
            return offer(10, TEN)

        self.pages = [home(1200, 300), menu(10, "10分钟"), late_page, CLOSED]
        result = claim_online(self.backend, tier=10)
        self.assertEqual((result["reason"], result["reward_submitted"]), ("reward_day_changed", False))
        self.assertNotIn(("click", 190, 190), self.commands)
        self.assertEqual(self.dialog, CLOSED)
        self.clock.return_value = midnight - 1
        self.pages = [home(1200, 300), CLOSED]
        self.assertEqual(claim_daily(self.backend)["reason"], "reward_day_changed")
        self.assertEqual(self.dialog, CLOSED)

    def test_wallet_drift_releases_only_the_recognized_page(self):
        self.pages = [home(1199, 300), CLOSED]
        self.assertEqual(claim_daily(self.backend)["reason"], "wallet_changed")
        self.assertEqual(self.dialog, CLOSED)
        self.pages = [home(1200, 300), menu(10, "10分钟"), offer(10, TEN), CLOSED]

        def read(domain):
            if domain == "character" and self.dialog.get("dialog_type") == 1:
                raise ClientError("wallet_unavailable", "未能读取金币。")
            return self.read(domain)

        self.backend.read.side_effect = read
        result = claim_online(self.backend, tier=10)
        self.assertEqual((result["reason"], result["reward_submitted"]), ("wallet_unavailable", False))
        self.assertNotIn(("click", 190, 190), self.commands)
        self.assertEqual(self.dialog, CLOSED)

    def test_menu_returns_duration_and_previous_tiers_without_clicking_view(self):
        for mins, clock, done in ((0, " 0分钟", ()), (60, "  1小时", (10,)), (62, "  1小时 2分钟", (10, 60))):
            self.pages = [home(1200, 300), menu(mins, clock, done), CLOSED]
            result = claim_online(self.backend, tier=240)
            self.assertEqual(
                (result["status"], result["reason"], result["online_minutes"], result["claimed_tiers"]),
                ("rejected", "insufficient_time", mins, list(done)),
            )
            self.assertEqual(self.commands[-1], ("click", 70, 190))
        self.assertEqual(len(self.commands), 9)

    def test_all_tiers_claimed_page_is_message_not_menu(self):
        self.pages = [home(1200, 300), menu(480, "  8小时", LABELS), CLOSED]
        result = claim_online(self.backend, tier=480)
        self.assertEqual((result["status"], result["claimed_tiers"]), ("already_claimed", list(LABELS)))
        self.assertEqual(self.commands[-1], ("click", 40, 190))

    def test_online_reset_and_invalid_tier(self):
        for arguments in (
            ["daily", "--tier", "10"],
            ["newbie", "--tier", "60"],
            ["online"],
            ["online", "--tier", "45"],
        ):
            with self.subTest(arguments=arguments), self.assertRaises(ClientError) as error:
                dispatch(self.backend, parser().parse_args(["quick", "claim", *arguments]))
            self.assertEqual(error.exception.code, "usage")
        self.assertFalse(self.commands)
        with self.assertRaises(ClientError):
            claim_online(self.backend, tier=180)
        self.pages = [home(1200, 300), page(0, ["在线奖励正在初始化中，请稍后再试..."], buttons=(1, 2)), CLOSED]
        result = claim_online(self.backend, tier=60)
        self.assertEqual((result["status"], result["reason"]), ("rejected", "reward_initializing"))
        self.assertEqual(self.dialog, CLOSED)

    def test_online_checks_all_tiers_contents_and_reopens_for_claim_status(self):
        self.assertEqual(tuple(TIERS), tuple(LABELS))
        for index, (tier, mesos, cash, books, notes) in enumerate(
            (
                (10, 10000, 0, 5, 0),
                (30, 50000, 1000, 10, 0),
                (60, 100000, 1000, 15, 0),
                (120, 150000, 3000, 20, 0),
                (240, 200000, 4000, 25, 1),
                (360, 400000, 5000, 30, 2),
                (480, 500000, 6000, 35, 3),
            )
        ):
            with self.subTest(tier=tier):
                rows = [f"     × {mesos}"]
                if cash:
                    rows.append(f"    点券 × {cash}")
                rows.append(f"    北斗卫星指导书 × {books}")
                if notes:
                    rows.append(f"    绝对音感 × {notes}")

                def give():
                    self.mesos += mesos
                    self.books["quantity"] += books
                    self.notes["quantity"] += notes
                    return page(0, rows, buttons=(1, 2))

                self.pages = [
                    home(self.mesos, 300),
                    menu(480, "  8小时", TIERS[:index]),
                    offer(tier, rows),
                    give,
                    CLOSED,
                    home(self.mesos + mesos, 300 + cash),
                    menu(481, "  8小时 1分钟", TIERS[: index + 1]),
                    CLOSED,
                ]
                args = parser().parse_args(["quick", "claim", "online", "--tier", str(tier)])
                result = dispatch(self.backend, args)
                self.assertEqual(
                    (
                        result["reward"],
                        result["status"],
                        result["tier"],
                        result["online_minutes"],
                        result["claimed_tiers"],
                    ),
                    ("online", "claimed", tier, 481, list(TIERS[: index + 1])),
                )
                self.assertEqual(self.commands[-6:-4], [("click", 30 + index * 5, 60), ("click", 190, 190)])
                self.assertEqual(self.dialog, CLOSED)

    def test_full_bag_message_is_reported_verbatim_after_confirmation(self):
        lines = [" 背包空间不足，无法兑换以下物品：", "    绝对音感 × 1"]
        self.pages = [home(1200, 300), menu(240, "4小时"), offer(240, FOUR), page(0, lines, buttons=(1, 2)), CLOSED]
        result = claim_online(self.backend, tier=240)
        self.assertEqual(
            (result["status"], result["reason"], result["details"]["lines"]), ("rejected", "inventory_full", lines)
        )
        self.assertEqual(self.dialog, CLOSED)

    def test_drifted_menu_or_confirmation_cannot_claim(self):
        for broken in ("wrong_link", "wrong_text", "missing", "bad_time", "contradiction", "offer"):
            with self.subTest(broken=broken):
                self.dialog = CLOSED
                self.commands.clear()
                current = menu(60, "1小时")
                self.pages = [home(1200, 300), current]
                if broken == "wrong_link":
                    current["choices"][0]["link_id"] = 2
                if broken == "wrong_text":
                    current["choices"][2]["text"] = "领取【4小时】在线奖励"
                if broken == "missing":
                    current["lines"].pop(4)
                if broken == "bad_time":
                    current["lines"][1] = "今日已累积在线：1小时99分钟"
                if broken == "contradiction":
                    current["lines"][1] = "今日已累积在线：0分钟"
                if broken == "offer":
                    self.pages.append(offer(60, TEN))
                result = claim_online(self.backend, tier=60)
                self.assertEqual(result["status"], "rejected")
                self.assertNotIn(("click", 190, 190), self.commands)

    def test_online_refuses_overflow_on_either_balance_before_selecting(self):
        for self.mesos, cash in ((2147483640, 0), (100, 2147483640)):
            self.pages = [home(self.mesos, cash), menu(60, "1小时"), CLOSED]
            self.assertEqual(claim_online(self.backend, tier=60)["reason"], "reward_overflow")
            self.assertEqual(self.dialog, CLOSED)

    def test_every_online_delta_and_claim_marker_are_required(self):
        for missing in ("mesos", "cash", "books", "notes", "marker", "receipt"):
            with self.subTest(missing=missing):
                self.dialog = CLOSED
                self.commands.clear()
                self.mesos = 1200

                def give():
                    if missing != "mesos":
                        self.mesos += 200000
                    if missing != "books":
                        self.books["quantity"] += 25
                    if missing != "notes":
                        self.notes["quantity"] += 1
                    return page(0, TEN if missing == "receipt" else FOUR, buttons=(1, 2))

                self.pages = [
                    home(1200, 300),
                    menu(240, "4小时"),
                    offer(240, FOUR),
                    give,
                    CLOSED,
                    home(1200 if missing == "mesos" else 201200, 300 if missing == "cash" else 4300),
                    menu(240, "4小时", () if missing == "marker" else (240,)),
                    CLOSED,
                ]
                result = claim_online(self.backend, tier=240)
                self.assertEqual(result["status"], "unknown")
                self.assertNotIn("reward_submitted", result)
                self.assertEqual(
                    claim_online(self.backend, tier=240, request_id=result["request_id"])["status"], "duplicate"
                )
                self.assertEqual(self.commands.count(("click", 190, 190)), 1)

    def test_only_pre_grant_uncertainty_proves_not_submitted(self):
        def lost():
            raise ClientError("script_center_not_confirmed", "未确认点击。")

        for claim, before in (
            (claim_newbie, [home(1200, 300), OFFER]),
            (claim_daily, [home(1200, 300)]),
            (lambda backend: claim_online(backend, tier=10), [home(1200, 300), menu(10, "10分钟"), offer(10, TEN)]),
        ):
            for index in range(len(before) + 1):
                self.dialog = CLOSED
                self.pages = [*before[:index], lost, CLOSED]
                result = claim(self.backend)
                self.assertEqual(result["status"], "unknown")
                self.assertEqual(result.get("reward_submitted"), False if index < len(before) else None)
