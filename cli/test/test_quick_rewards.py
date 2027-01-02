"""领奖只以脚本中心的结果页为成功证据，不核对具体物品、数量或地图。"""

from unittest.mock import patch

from beidou_pilot.errors import ClientError
from beidou_pilot.quick_rewards import TIERS, claim_daily, claim_online
from .test_quick_service import CLOSED, REQUEST, QuickServiceCase, home, page

SIGN = page(0, ["签到成功"], buttons=(1, 2))
SIGNED = page(0, ["您已经签到过了，请明天再来"], buttons=(1, 2))
LABELS = {10: "10分钟", 30: "30分钟", 60: "  1小时", 120: "  2小时", 240: "  4小时", 360: "  6小时", 480: "  8小时"}


def menu(minutes: int, clock: str, claimed: tuple[int, ...] = ()) -> dict:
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


def offer(tier: int, lines: list[str]) -> dict:
    return page(1, [f"【{LABELS[tier]}】在线奖励列表", *lines, "你已满足领取条件，是否领取奖励？"], buttons=(6, 7, 2))


class TestQuickRewards(QuickServiceCase):
    def setUp(self):
        super().setUp()
        self.options.write_text("manage_rewards=1\n")
        self.enterContext(patch("beidou_pilot.quick_service.time.sleep"))
        self.enterContext(patch("beidou_pilot.quick_service._REWARD_CLOSE_WAIT", 0))
        self.clock = self.enterContext(patch("beidou_pilot.quick_service.time.time", return_value=1234))
        self.inventory = {
            "instance_id": "test",
            "client": {"run_id": "run"},
            "scene_generation": 5,
            "native_values_valid": True,
            "capacities": {"2": 40, "4": 40},
            "items": [{"inventory_type": 2, "item_id": 2430033, "slot": 1, "quantity": 5}],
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

    def test_daily_result_text_is_sufficient(self):
        self.pages = [home(1200, 300), SIGN, CLOSED]
        result = claim_daily(self.backend, request_id=REQUEST)
        self.assertEqual((result["status"], result["reward"]), ("claimed", "daily"))
        self.assertEqual(claim_daily(self.backend, request_id=REQUEST)["status"], "duplicate")
        self.pages = [home(1200, 300), SIGNED, CLOSED]
        self.assertEqual(claim_daily(self.backend)["status"], "already_claimed")

    def test_daily_lost_commit_ack_still_recognizes_success_page(self):
        def lost():
            self.dialog = SIGN
            raise ClientError("script_center_not_confirmed", "未收到签到点击回执。")

        self.pages = [home(1200, 300), lost, CLOSED]
        result = claim_daily(self.backend)
        self.assertEqual((result["status"], result["close_attempts"]), ("claimed", 1))
        self.assertEqual(self.commands.count(("click", 35, 60)), 1)
        self.assertEqual(self.dialog, CLOSED)

    def test_daily_scene_change_does_not_block_claim(self):
        self.pages = [
            home(1200, 300),
            lambda: (self.state.update(scene_generation=6), SIGN)[1],
            CLOSED,
        ]
        self.assertEqual(claim_daily(self.backend)["status"], "claimed")

    def test_signing_needs_trustworthy_free_consumable_slot(self):
        for change, reason in (
            ({"capacities": {"2": 1}}, "inventory_full"),
            ({"capacities": {}}, "inventory_unavailable"),
            ({"native_values_valid": False}, "inventory_unavailable"),
            ({"client": {"run_id": "other"}}, "inventory_unavailable"),
        ):
            with self.subTest(change=change), patch.dict(self.inventory, change):
                result = claim_daily(self.backend)
                self.assertEqual((result["status"], result["reason"]), ("rejected", reason))
        self.assertFalse(self.commands)

    def test_daily_interrupted_by_other_dialog_does_not_replay(self):
        guide = {**page(0, ["教程"], buttons=(2, 8193)), "npc_id": 9010000}
        self.pages = [home(1200, 300), guide]
        result = claim_daily(self.backend, request_id=REQUEST)
        self.assertEqual((result["status"], result["reason"]), ("unknown", "dialog_changed"))
        self.assertEqual(claim_daily(self.backend, request_id=REQUEST)["status"], "duplicate")

    def test_online_result_page_is_sufficient(self):
        self.pages = [
            home(1200, 300),
            menu(10, "10分钟"),
            offer(10, ["     × 10000"]),
            page(0, ["任何奖励文案"], buttons=(1, 2)),
            CLOSED,
        ]
        result = claim_online(self.backend, tier=10)
        self.assertEqual((result["status"], result["online_minutes"]), ("claimed", 10))
        self.assertEqual(result["claimed_tiers"], [])

    def test_online_does_not_require_specific_item_or_amount(self):
        self.pages = [
            home(1200, 300),
            menu(60, "1小时"),
            offer(60, ["     × 1"]),
            page(0, ["    星星 × 1"], buttons=(1, 2)),
            CLOSED,
        ]
        self.assertEqual(claim_online(self.backend, tier=60)["status"], "claimed")

    def test_online_scene_change_does_not_block_claim(self):
        self.pages = [
            home(1200, 300),
            menu(10, "10分钟"),
            offer(10, ["     × 1"]),
            lambda: (self.state.update(scene_generation=6), page(0, ["领取完成"], buttons=(1, 2)))[1],
            CLOSED,
        ]
        self.assertEqual(claim_online(self.backend, tier=10)["status"], "claimed")

    def test_online_invalid_result_page_is_not_claimed(self):
        self.pages = [
            home(1200, 300),
            menu(10, "10分钟"),
            offer(10, ["     × 1"]),
            page(1, ["不是结果页"], buttons=(1, 2)),
        ]
        result = claim_online(self.backend, tier=10)
        self.assertEqual((result["status"], result["reason"]), ("unknown", "receipt_changed"))

    def test_persistent_result_page_keeps_claim_and_records_close_error(self):
        result_page = page(0, ["领取完成"], buttons=(1, 2))
        self.pages = [
            home(1200, 300),
            menu(10, "10分钟"),
            offer(10, ["     × 1"]),
            result_page,
            *([result_page] * 3),
        ]
        result = claim_online(self.backend, tier=10)
        self.assertEqual((result["status"], result["close_error"]), ("claimed", "reward_close_unconfirmed"))
        self.assertEqual(result["close_attempts"], 3)

    def test_lost_close_ack_observes_closed_without_retry(self):
        def lost():
            self.dialog = CLOSED
            raise ClientError("script_center_not_confirmed", "未收到关窗回执。")

        self.pages = [
            home(1200, 300),
            menu(10, "10分钟"),
            offer(10, ["     × 1"]),
            page(0, ["领取完成"], buttons=(1, 2)),
            lost,
        ]
        result = claim_online(self.backend, tier=10)
        self.assertEqual((result["status"], result["close_attempts"]), ("claimed", 1))
        self.assertNotIn("close_error", result)

    def test_party_quest_map_blocks_new_claim(self):
        for map_id in (103000800, 103000805, 103000890, 922010000, 922011100):
            with self.subTest(map_id=map_id):
                self.state["map_id"] = map_id
                self.dialog = CLOSED
                self.commands.clear()
                self.pages = []
                result = claim_daily(self.backend)
                self.assertEqual((result["status"], result["reason"]), ("rejected", "party_quest_map"))
                self.assertFalse(result["reward_submitted"])
                self.assertEqual(self.commands, [])

    def test_party_quest_map_blocks_claim_before_submit(self):
        self.pages = [
            home(1200, 300),
            menu(10, "10分钟"),
            lambda: (self.state.update(map_id=103000800), offer(10, ["     × 1"]))[1],
            CLOSED,
        ]
        result = claim_online(self.backend, tier=10)
        self.assertEqual((result["status"], result["reason"]), ("rejected", "party_quest_map"))
        self.assertEqual(result["character_id"], 42)
        self.assertFalse(result["reward_submitted"])
        self.assertNotIn(("click", 190, 190), self.commands)

    def test_party_quest_map_after_grant_still_recognizes_result(self):
        self.pages = [
            home(1200, 300),
            menu(10, "10分钟"),
            offer(10, ["     × 1"]),
            lambda: (self.state.update(map_id=103000800), page(0, ["领取完成"], buttons=(1, 2)))[1],
            CLOSED,
        ]
        self.assertEqual(claim_online(self.backend, tier=10)["status"], "claimed")

    def test_online_menu_or_offer_drift_is_rejected(self):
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
                    self.pages.append(offer(10, ["     × 1"]))
                result = claim_online(self.backend, tier=60)
                self.assertEqual(result["status"], "rejected")
                self.assertNotIn(("click", 190, 190), self.commands)

    def test_online_insufficient_time_and_already_claimed(self):
        self.pages = [home(1200, 300), menu(0, "0分钟"), CLOSED]
        result = claim_online(self.backend, tier=10)
        self.assertEqual((result["status"], result["reason"]), ("rejected", "insufficient_time"))
        self.pages = [home(1200, 300), menu(480, "8小时", tuple(TIERS)), CLOSED]
        result = claim_online(self.backend, tier=480)
        self.assertEqual((result["status"], result["claimed_tiers"]), ("already_claimed", list(TIERS)))

    def test_online_full_bag_message_is_reported(self):
        lines = [" 背包空间不足，无法兑换以下物品：", "    绝对音感 × 1"]
        self.pages = [
            home(1200, 300),
            menu(240, "4小时"),
            offer(240, ["     × 1"]),
            page(0, lines, buttons=(1, 2)),
            CLOSED,
        ]
        result = claim_online(self.backend, tier=240)
        self.assertEqual(
            (result["status"], result["reason"], result["details"]["lines"]), ("rejected", "inventory_full", lines)
        )
        self.assertEqual(self.dialog, CLOSED)

    def test_online_refuses_overflow_before_selecting(self):
        for self.mesos, cash in ((2147483640, 0), (100, 2147483640)):
            self.pages = [home(self.mesos, cash), menu(60, "1小时"), CLOSED]
            self.assertEqual(claim_online(self.backend, tier=60)["reason"], "reward_overflow")
            self.assertEqual(self.dialog, CLOSED)

    def test_online_initializing_page_is_rejected(self):
        self.pages = [
            home(1200, 300),
            page(0, ["在线奖励正在初始化中，请稍后再试..."], buttons=(1, 2)),
            CLOSED,
        ]
        result = claim_online(self.backend, tier=60)
        self.assertEqual((result["status"], result["reason"]), ("rejected", "reward_initializing"))
        self.assertEqual(self.dialog, CLOSED)

    def test_pre_grant_uncertainty_is_unknown_and_not_replayed(self):
        def lost():
            raise ClientError("script_center_not_confirmed", "未确认点击。")

        self.pages = [home(1200, 300), lost, CLOSED]
        result = claim_daily(self.backend, request_id=REQUEST)
        self.assertEqual(result["status"], "unknown")
        self.assertNotEqual(result.get("reward_submitted"), True)
        self.assertEqual(claim_daily(self.backend, request_id=REQUEST)["status"], "duplicate")

    def test_online_midnight_guard_still_applies(self):
        midnight = 86400 - 8 * 3600

        def late_page():
            self.clock.return_value = midnight + 1
            return offer(10, ["     × 1"])

        self.clock.return_value = midnight - 1
        self.pages = [home(1200, 300), menu(10, "10分钟"), late_page, CLOSED]
        result = claim_online(self.backend, tier=10)
        self.assertEqual((result["reason"], result["reward_submitted"]), ("reward_day_changed", False))
        self.assertNotIn(("click", 190, 190), self.commands)
        self.assertEqual(self.dialog, CLOSED)
