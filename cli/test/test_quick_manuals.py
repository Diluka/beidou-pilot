"""按 1.12 开发服实测输入、确认和结果页回放；验证扣书、三栏物品和余额。"""

from unittest.mock import patch

from beidou_pilot import quick_manuals as manuals
from beidou_pilot.cli import dispatch, parser
from beidou_pilot.errors import ClientError
from .test_quick_service import CLOSED, REQUEST, QuickServiceCase, home, page

SINGLE = [
    "× 1000",
    "× 1000",
    "点券 × 10000",
    "白色药水 × 10",
    "活力神水 × 10",
    "万能疗伤药 × 1",
    "召回石 × 2",
    "高级快乐百宝券 × 1",
]
PROMPT = page(
    2,
    [
        "传说只要能集齐 1本  北斗卫星指导书 ",
        "即可获得以下奖励：",
        *SINGLE,
        "你当前最多可以兑换 26 份 奖励，你想兑换多少份奖励？",
        "目前单次兑换上限： 100 份",
    ],
    buttons=(1, 2),
)
PROMPT["keyboard_handler"] = {"vtables": ["0xaf2b5c"]}
OFFER = page(
    1,
    [
        "即将兑换 10 份 以下奖励：",
        "× 1000 × 10份 = 10000",
        "× 1000 × 10份 = 10000",
        "点券 × 10000 × 10份 = 100000",
        "白色药水 × 10 × 10份 = 100",
        "活力神水 × 10 × 10份 = 100",
        "万能疗伤药 × 1 × 10份 = 10",
        "召回石 × 2 × 10份 = 20",
        "高级快乐百宝券 × 1 × 10份 = 10",
        "是否使用   北斗卫星指导书 × 10 本 进行兑换？",
    ],
    buttons=(6, 7, 2),
)
RECEIPT = page(
    0,
    [
        "× 10000",
        "× 10000",
        "点券 × 100000",
        "白色药水 × 100",
        "活力神水 × 100",
        "万能疗伤药 × 10",
        "召回石 × 20",
        "高级快乐百宝券 × 10",
    ],
    buttons=(1, 2),
)


class TestManuals(QuickServiceCase):
    def setUp(self):
        super().setUp()
        self.enterContext(patch("beidou_pilot.quick_service.time.sleep"))
        self.state["character"].update(hp=50, on_ground=True)
        self.options.write_text("manage_manuals=1\n")
        self.inv = {
            "instance_id": "test",
            "client": {"run_id": "run"},
            "scene_generation": 5,
            "native_values_valid": True,
            "checksums_valid": True,
            "unavailable": [],
            "capacities": {"2": 8, "4": 1, "5": 1},
            "items": [],
        }
        self.books = self.add(2430033, 26)
        self.bag = self.enterContext(patch.object(manuals, "_toggle_bag", return_value="bag"))
        self.open = self.enterContext(patch.object(manuals, "_open_book", side_effect=self.open_book))
        self.pages = [home(1200, 3200), CLOSED, OFFER, self.receive, CLOSED, home(11200, 103200), CLOSED]

    def add(self, item, quantity):
        kind = item // 1000000
        slot = 1 + sum(row["inventory_type"] == kind for row in self.inv["items"])
        row = {"inventory_type": kind, "slot": slot, "item_id": item, "quantity": quantity}
        self.inv["items"].append(row)
        return row

    def read(self, domain, *args):
        if domain == "inventory":
            return self.inv
        if domain == "ui":
            return {"windows": [{"instance_ref": "bag"}], "unavailable": []}
        return super().read(domain)

    def open_book(self, service, slot, ref):
        self.assertEqual((slot, ref), (1, "bag"))
        self.dialog = PROMPT

    def receive(self):
        self.books["quantity"] -= 10
        self.mesos += 10000
        for item, n in ((2000016, 100), (2000018, 100), (2050004, 10), (4006001, 20), (5451000, 10)):
            self.add(item, n)
        return RECEIPT

    def test_redeem_real_pages_and_reread_stocks(self):
        self.inv["capacities"]["2"] = 4  # 指导书占一格，三种药刚好装满。
        args = parser().parse_args(["quick", "redeem", "--count", "10", "--request-id", REQUEST])
        result = dispatch(self.backend, args)
        self.assertEqual(result["status"], "claimed", result)
        self.assertEqual((result["items"]["2430033"], result["credit"], result["mesos"]), (-10, 100000, 10000))
        self.assertEqual(self.bag.call_count, 2)
        self.assertEqual(dispatch(self.backend, args)["status"], "duplicate")
        self.open.assert_called_once()

    def test_each_inventory_must_fit_before_opening(self):
        for kind, capacity in (("2", 3), ("4", 0), ("5", 0)):
            with self.subTest(kind=kind), patch.dict(self.inv["capacities"], {kind: capacity}):
                self.assertEqual(manuals.redeem(self.backend, 10, None)["reason"], "inventory_full")
        self.assertFalse(self.commands)
        self.bag.assert_not_called()

    def test_existing_partial_stacks_allow_one_but_not_two(self):
        self.inv["capacities"]["2"] = 4
        self.add(2000016, 90)
        self.add(2000018, 90)
        self.add(2050004, 99)
        self.add(4006001, 98)
        self.add(5451000, 99)
        self.assertEqual(manuals.redeem(self.backend, 2, None)["reason"], "inventory_full")
        self.pages[2:] = [OFFER, CLOSED]  # 客户端没有按预期输入 1 份，不点「是」。
        self.assertEqual(manuals.redeem(self.backend, 1, None)["reason"], "manual_offer_changed")
        self.assertEqual(self.books["quantity"], 26)
        self.assertNotIn(("click", 190, 190), self.commands)

    def test_revocation_on_offer_blocks_commit(self):
        def revoke():
            self.options.write_text("")
            return OFFER

        self.pages[2:] = [revoke, CLOSED]
        result = manuals.redeem(self.backend, 10, None)
        self.assertEqual((result["status"], result["reason"]), ("rejected", "management_disabled"))
        self.assertNotIn(("click", 190, 190), self.commands)
        self.assertEqual(self.dialog, CLOSED)

    def test_revocation_while_editing_quantity_closes_only_our_prompt(self):
        self.backend.desktop.side_effect = lambda actions: self.options.write_text("")
        self.pages[2:] = [CLOSED]
        result = manuals.redeem(self.backend, 10, None)
        self.assertEqual(result["reason"], "management_disabled")
        self.assertEqual(self.dialog, CLOSED)
        self.assertEqual(self.commands[-1], ("click", 70, 190))
        self.assertEqual(self.bag.call_count, 2)

    def test_rejected_confirmation_ends_verified_offer_without_second_attempt(self):
        def refused():
            raise ClientError("script_center_rejected", "未提交")

        self.pages[3:] = [refused, CLOSED]
        result = manuals.redeem(self.backend, 10, None)
        self.assertEqual((result["status"], result["reason"]), ("rejected", "script_center_rejected"))
        self.assertEqual(self.commands.count(("click", 190, 190)), 1)
        self.assertEqual(self.dialog, CLOSED)
        self.assertEqual(self.books["quantity"], 26)

    def test_remote_input_during_checkout_yields_both_payment_and_exit(self):
        self.options.write_text("manage_expand=1\nmanage_cash=1\n")

        def buy(backend, kind, *, guard, **kwargs):
            page = {"locker": {"character_id": 42}}
            guard(page, "buy")
            (self.options.parent / "remote-input").write_text("1000\n")
            guard(page, "confirm")
            self.fail("远控接管后不得授权付款")

        with (
            patch.object(manuals.cashshop, "expand", side_effect=buy),
            patch.object(manuals.cashshop, "close_shop") as close,
            patch.object(manuals.time, "time", return_value=1001),
        ):
            result = manuals.expand(self.backend, 8, REQUEST)
            self.assertEqual((result["status"], result["reason"]), ("rejected", "remote_input_active"))
            close.assert_not_called()

    def test_missing_cash_ticket_is_unknown_even_with_success_text(self):
        def partial():
            self.receive()
            self.inv["items"].pop()
            return RECEIPT

        self.pages[3] = partial
        result = manuals.redeem(self.backend, 10, REQUEST)
        self.assertEqual((result["status"], result["reason"]), ("unknown", "manual_mismatch"))
        self.assertEqual(manuals.redeem(self.backend, 10, REQUEST)["status"], "duplicate")
        self.assertEqual(self.commands.count(("click", 190, 190)), 1)

    def test_expand_requires_both_switches_and_unchanged_capacity(self):
        with patch.object(manuals.cashshop, "expand") as buy:
            for config in ("manage_expand=1", "manage_cash=1"):
                self.options.write_text(config)
                self.assertEqual(manuals.expand(self.backend, 8, None)["reason"], "management_disabled")
            self.options.write_text("manage_expand=1\nmanage_cash=1")
            self.assertEqual(manuals.expand(self.backend, 24, None)["reason"], "capacity_changed")
            buy.assert_not_called()

    def test_expand_post_payment_error_is_unknown(self):
        self.options.write_text("manage_expand=1\nmanage_cash=1\n")

        def buy(backend, kind, *, guard, **kwargs):
            guard({"locker": {"character_id": 42}}, "confirm")
            raise ClientError("cashshop_capacity_not_confirmed", "未确认容量。")

        with patch.object(manuals.cashshop, "expand", side_effect=buy), patch.object(manuals.cashshop, "close_shop"):
            self.assertEqual(manuals.expand(self.backend, 8, REQUEST)["status"], "unknown")
            self.assertEqual(manuals.expand(self.backend, 8, REQUEST)["status"], "duplicate")
