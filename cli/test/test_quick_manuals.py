"""按 1.12 开发服实测输入、确认和结果页回放；验证扣书、三栏物品和余额。"""

from unittest.mock import patch

from beidou_pilot import quick_manuals as manuals
from beidou_pilot.bridge import BridgeClient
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
        self.prompt = PROMPT
        self.bag = {
            "address": "bag-address",
            "instance_ref": "bag",
            "vtables": ["0xb39108"],
            "width": 175,
            "height": 289,
            "root_rect": {"left": 347, "top": 142},
            "inventory": {"selected_type": 5, "first_slot": 1, "expanded": False},
        }
        self.windows = []
        self.actions = []
        self.backend.desktop.side_effect = self.desktop
        self.enterContext(patch.object(BridgeClient, "win32_input", side_effect=self.click))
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
            return {
                "windows": self.windows,
                "dialog": {**self.dialog, "focused_window": self.windows[-1] if self.windows else None},
                "unavailable": [],
            }
        if domain == "hotkeys":
            return {"bindings": [{"key": "i", "type": 4, "id": 1}], "drag_object": None}
        if domain == "stage":
            return {"game_geometry": {"x": 323, "y": 119}}
        return super().read(domain)

    def click(self, action, *, x, y, **_):
        self.assertEqual((action, x, y), ("click", 78, 57))
        self.actions.append("select")
        self.bag["inventory"]["selected_type"] = 2

    def desktop(self, actions):
        action = actions[0]
        if action.get("keys") == ["i"]:
            self.actions.append("toggle")
            self.windows = [] if self.windows else [self.bag]
        elif action["action"] == "double-click":
            self.assertEqual(self.bag["inventory"]["selected_type"], 2)
            self.assertEqual((action["x"], action["y"]), (371, 208))
            self.actions.append("book")
            self.dialog = self.prompt
        else:
            self.actions.append("quantity")
            self.quantity_keys = [step["keys"][0] for step in actions]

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
        self.assertEqual(self.actions, ["toggle", "select", "book", "quantity", "toggle"])
        self.assertEqual(dispatch(self.backend, args)["status"], "duplicate")
        self.assertEqual(self.actions.count("book"), 1)

    def configure_hundred(self, *, mesos=100000, credit=1000000):
        self.books["quantity"] = 100
        self.inv["capacities"] = {"2": 22, "4": 2, "5": 1}
        self.prompt = {**PROMPT, "lines": [line.replace("26", "100") for line in PROMPT["lines"]]}
        self.pages[2] = page(
            1,
            [
                "即将兑换 100 份 以下奖励：",
                "× 1000 × 100份 = 100000",
                "× 1000 × 100份 = 100000",
                "点券 × 10000 × 100份 = 1000000",
                "白色药水 × 10 × 100份 = 1000",
                "活力神水 × 10 × 100份 = 1000",
                "万能疗伤药 × 1 × 100份 = 100",
                "召回石 × 2 × 100份 = 200",
                "高级快乐百宝券 × 1 × 100份 = 100",
                "是否使用 北斗卫星指导书 × 100 本 进行兑换？",
            ],
            buttons=(6, 7, 2),
        )

        def receive():
            self.inv["items"].remove(self.books)
            self.mesos += mesos
            for item, stacks in ((2000016, 10), (2000018, 10), (2050004, 1), (4006001, 2), (5451000, 1)):
                for _ in range(stacks):
                    self.add(item, 100)
            return page(0, [line + "0" for line in RECEIPT["lines"]], buttons=(1, 2))

        self.pages[3] = receive
        self.pages[5] = home(1200 + mesos, 3200 + credit)

    def test_hundred_books_fit_exactly_without_borrowing_the_book_slot(self):
        self.configure_hundred()
        for kind, capacity in (("2", 21), ("4", 1), ("5", 0)):
            with self.subTest(kind=kind), patch.dict(self.inv["capacities"], {kind: capacity}):
                self.assertEqual(manuals.redeem(self.backend, 100, None)["reason"], "inventory_full")
        self.backend.desktop.assert_not_called()
        args = parser().parse_args(["quick", "redeem", "--count", "100", "--request-id", REQUEST])
        result = dispatch(self.backend, args)
        self.assertEqual(result["status"], "claimed", result)
        self.assertEqual(self.quantity_keys, ["BackSpace"] * 3 + ["1", "0", "0"])
        self.assertEqual((result["count"], result["credit"], result["mesos"]), (100, 1000000, 100000))
        self.assertEqual(
            result["items"],
            {"2430033": -100, "2000016": 1000, "2000018": 1000, "2050004": 100, "4006001": 200, "5451000": 100},
        )

    def test_hundred_books_short_credit_stays_unconfirmed(self):
        self.configure_hundred(credit=999999)
        result = manuals.redeem(self.backend, 100, REQUEST)
        self.assertEqual((result["status"], result["reason"]), ("unknown", "manual_mismatch"))
        self.assertEqual(manuals.redeem(self.backend, 100, REQUEST)["status"], "duplicate")
        self.assertEqual(self.commands.count(("click", 190, 190)), 1)

    def test_hundred_books_short_mesos_stays_unconfirmed(self):
        self.configure_hundred(mesos=99999)
        result = manuals.redeem(self.backend, 100, REQUEST)
        self.assertEqual((result["status"], result["reason"]), ("unknown", "manual_mismatch"))

    def test_redeem_count_out_of_range(self):
        for count in ("0", "101"):
            with self.subTest(count=count), self.assertRaises(ClientError) as error:
                parser().parse_args(["quick", "redeem", "--count", count])
            self.assertEqual(error.exception.code, "usage")

    def test_reuse_open_inventory_without_closing_or_selecting_again(self):
        self.windows = [self.bag]
        self.bag["inventory"]["selected_type"] = 2
        result = manuals.redeem(self.backend, 10, REQUEST)
        self.assertEqual(result["status"], "claimed", result)
        self.assertEqual(self.actions, ["book", "quantity"])
        self.assertEqual(self.windows, [self.bag])

    def test_final_close_does_not_undo_verified_receipt(self):
        self.pages[-1] = home(11200, 103200)
        result = manuals.redeem(self.backend, 10, REQUEST)
        self.assertEqual((result["status"], result["close_error"]), ("claimed", "page_not_confirmed"))
        self.assertEqual(self.books["quantity"], 16)
        self.assertEqual(self.actions.count("book"), 1)

    def test_quantity_input_error_preserved_when_bag_cleanup_also_fails(self):
        def failed(actions):
            if actions[0].get("keys") == ["BackSpace"]:
                raise ClientError("input_busy", "本次输入未提交")
            if actions[0].get("keys") == ["i"] and self.windows:
                raise ClientError("backend_failed", "关包失败")
            self.desktop(actions)

        self.backend.desktop.side_effect = failed
        self.pages[2:] = [CLOSED]
        result = manuals.redeem(self.backend, 10, REQUEST)
        self.assertEqual(result["reason"], "input_busy")
        self.assertEqual(result["workflow"], {"step": "book_quantity", "attempts": 1, "reason": "input_busy"})
        self.assertEqual(result["bag_close_error"], "backend_failed")
        self.assertEqual(self.books["quantity"], 26)

    def test_each_inventory_must_fit_before_opening(self):
        for kind, capacity in (("2", 3), ("4", 0), ("5", 0)):
            with self.subTest(kind=kind), patch.dict(self.inv["capacities"], {kind: capacity}):
                self.assertEqual(manuals.redeem(self.backend, 10, None)["reason"], "inventory_full")
        self.assertFalse(self.commands)
        self.backend.desktop.assert_not_called()

    def test_existing_partial_stacks_allow_one_but_not_two(self):
        self.inv["capacities"]["2"] = 4
        self.add(2000016, 90)
        self.add(2000018, 90)
        self.add(2050004, 99)
        self.add(4006001, 98)
        self.add(5451000, 99)
        self.assertEqual(manuals.redeem(self.backend, 2, None)["reason"], "inventory_full")
        self.pages[2:] = [OFFER, CLOSED]  # 客户端没有按预期输入 1 份，不点「是」。
        result = manuals.redeem(self.backend, 1, None)
        self.assertEqual(result["reason"], "manual_offer_changed")
        self.assertEqual(result["workflow"]["step"], "book_offer")
        self.assertEqual(self.books["quantity"], 26)
        self.assertNotIn(("click", 190, 190), self.commands)

    def test_supply_rechecks_restock_on_manual_offer(self):
        self.agent_handoff(REQUEST, {"kind": "redeem", "count": 10}, {"kind": "supply", "manual_attempted": True})
        self.options.write_text("manage_manuals=1\nmanage_restock=1\n")

        def revoke():
            self.options.write_text("manage_manuals=1\n")
            return OFFER

        self.pages[2:] = [revoke, CLOSED]
        result = manuals.redeem(self.backend, 10, REQUEST)
        self.assertEqual((result["status"], result["reason"]), ("rejected", "management_disabled"))
        self.assertNotIn(("click", 190, 190), self.commands)
        self.assertEqual(self.books["quantity"], 26)
        self.assertEqual(self.dialog, CLOSED)

    def test_idle_redeem_does_not_require_restock(self):
        self.agent_handoff(REQUEST, {"kind": "redeem", "count": 10}, {"kind": "redeem", "auto": True})
        self.assertEqual(manuals.redeem(self.backend, 10, REQUEST)["status"], "claimed")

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
        def revoke(actions):
            self.desktop(actions)
            if self.actions[-1] == "quantity":
                self.options.write_text("")

        self.backend.desktop.side_effect = revoke
        self.pages[2:] = [CLOSED]
        result = manuals.redeem(self.backend, 10, None)
        self.assertEqual(result["reason"], "management_disabled")
        self.assertEqual(self.dialog, CLOSED)
        self.assertEqual(self.commands[-1], ("click", 70, 190))
        self.assertEqual(self.actions.count("toggle"), 2)

    def test_rejected_confirmation_ends_verified_offer_without_second_attempt(self):
        def refused():
            raise ClientError("script_center_rejected", "未提交")

        self.pages[3:] = [refused, CLOSED]
        result = manuals.redeem(self.backend, 10, None)
        self.assertEqual((result["status"], result["reason"]), ("rejected", "script_center_rejected"))
        self.assertEqual(self.commands.count(("click", 190, 190)), 1)
        self.assertEqual(self.dialog, CLOSED)
        self.assertEqual(self.books["quantity"], 26)

    def test_supply_rechecks_restock_before_expansion_payment(self):
        self.agent_handoff(REQUEST, {"kind": "expand", "capacity": 8}, {"kind": "supply", "expand_attempted": True})
        permissions = "manage_expand=1\nmanage_cash=1\n"
        self.options.write_text(permissions + "manage_restock=1\n")

        def buy(backend, kind, *, guard, **kwargs):
            page = {"locker": {"character_id": 42}}
            guard(page, "buy")
            self.options.write_text(permissions)
            guard(page, "confirm")
            self.fail("撤销补货授权后不得确认付款")

        with (
            patch.object(manuals.cashshop, "expand", side_effect=buy),
            patch.object(manuals.cashshop, "close_shop") as close,
        ):
            result = manuals.expand(self.backend, 8, REQUEST)
            self.assertEqual((result["status"], result["reason"]), ("rejected", "management_disabled"))
            close.assert_called_once()

    def test_remote_input_during_checkout_does_not_block_payment_or_exit(self):
        self.options.write_text("manage_expand=1\nmanage_cash=1\n")
        page = {"locker": {"character_id": 42}}

        def buy(backend, kind, *, guard, **kwargs):
            guard(page, "buy")
            (self.options.parent / "remote-input").write_text("1000\n")
            guard(page, "confirm")
            self.inv["capacities"]["2"] += 8
            return {"price": 4000}

        with (
            patch.object(manuals.cashshop, "expand", side_effect=buy),
            patch.object(
                manuals.cashshop, "close_shop", side_effect=lambda backend, before_exit: before_exit(page)
            ) as close,
            patch.object(manuals.time, "time", return_value=1001),
        ):
            result = manuals.expand(self.backend, 8, REQUEST)
            self.assertEqual((result["status"], result["capacity_after"]), ("claimed", 16))
            close.assert_called_once()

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
