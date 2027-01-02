"""现金商城购买事务的离线合同测试；用本地夹具和模拟窗口，不连接客户端。"""

import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import cashshop
from beidou_pilot.errors import ClientError
from beidou_pilot.ui_workflow import Workflow
from test.img_fixture import write_img


def layout():
    return {
        "grid": {"left": 515, "top": 155},
        "tabs": {"left": 512, "top": 77},
        "bottom": {"left": 494, "top": 590},
    }


def buttons():
    return [
        {"control_id": 2000, "layout_x": 80, "layout_y": 55, "width": 37, "height": 19, "enabled": True},
        {"control_id": 2009, "layout_x": 286, "layout_y": 136, "width": 37, "height": 19, "enabled": True},
        {"control_id": 1003, "layout_x": 378, "layout_y": 15, "width": 168, "height": 49, "enabled": True},
    ]


def item(slot=0, price=6400, sn=50200093, item_id=9111000):
    return {
        "slot": slot,
        "sn_candidate": sn,
        "item_id_candidate": item_id,
        "price_candidate": price,
        "secure_value_checksum_valid": True,
        "control_id_candidate": 2000 + slot * 3,
    }


def state(
    *,
    grid=True,
    category=5,
    subcategory=2,
    page=2,
    items=None,
    modal=None,
    notice=None,
    nx_credit=40000,
    category_tab=None,
):
    grid_entries = items if items is not None else [item()]
    report = {
        "source": "client-native-cashshop",
        "readonly": True,
        "grid_count": 1 if grid else 0,
        "modal_count": 1 if modal is not None else 0,
        "notice_count": 1 if notice is not None else 0,
        "bottom_count": 1 if grid else 0,
        "layout": layout(),
        "grid": None,
        "modal": modal,
        "notice": notice,
        "bottom": {
            "address": "fixture-bottom",
            "window": {"game_rect": {"left": 494, "top": 590, "right": 1039, "bottom": 646}, "buttons": buttons()},
        },
    }
    if grid:
        report["grid"] = {
            "address": "fixture-grid",
            "parent": "fixture-parent",
            "window": {"game_rect": {"left": 515, "top": 155, "right": 927, "bottom": 585}, "buttons": buttons()},
            "nx_credit": nx_credit,
            "maple_point": 0,
            "nx_prepaid": 0,
            "balance_checksums_valid": True,
            "category_candidate": category_tab if category_tab is not None else category,
            "subcategory_candidate": subcategory,
            "page_zero_candidate": page,
            "items": grid_entries,
        }
    return report


def modal(sn=50200093, item_id=9111000, price=6400):
    return {
        "address": "fixture-modal",
        "active_cwnd": True,
        "window": {
            "game_rect": {"left": 497, "top": 262, "right": 783, "bottom": 458},
            "buttons": [
                {"control_id": 1, "layout_x": 157, "layout_y": 159, "width": 47, "height": 19},
                {"control_id": 2, "layout_x": 207, "layout_y": 159, "width": 47, "height": 19},
            ],
        },
        "count": 1,
        "items": [
            {
                "sn_candidate": sn,
                "item_id_candidate": item_id,
                "price_candidate": price,
                "secure_value_checksum_valid": True,
            }
        ],
    }


def notice():
    return {
        "address": "fixture-notice",
        "window": {
            "game_rect": {"left": 507, "top": 302, "right": 1013, "bottom": 418},
            "buttons": [{"control_id": 1, "layout_x": 205, "layout_y": 86, "width": 47, "height": 19, "enabled": True}],
        },
    }


def duplicate_notice():
    return {
        "address": "fixture-duplicate",
        "window": {
            "game_rect": {"left": 507, "top": 302, "right": 1013, "bottom": 418},
            "buttons": [
                {"control_id": 6, "layout_x": 155, "layout_y": 86, "width": 47, "height": 19},
                {"control_id": 7, "layout_x": 205, "layout_y": 86, "width": 47, "height": 19},
            ],
        },
    }


class DeriveCategoryTest(unittest.TestCase):
    def test_sn_prefix_is_category_and_subcategory(self):
        self.assertEqual(cashshop._derive_category(50200093), (5, 2))
        self.assertEqual(cashshop._derive_category(10002043), (1, 0))

    def test_out_of_range_is_rejected(self):
        for sn in (0, -1, 80000000):
            with self.assertRaises(ClientError):
                cashshop._derive_category(sn)


class MatchingItemTest(unittest.TestCase):
    def test_unique_match_requires_both_identity_fields(self):
        report = state(items=[item(sn=50200093, item_id=9111000)])
        self.assertIsNotNone(cashshop._matching_item(report, 50200093, 9111000))
        self.assertIsNone(cashshop._matching_item(report, 50200093, 9112000))
        self.assertIsNotNone(cashshop._matching_item(report, 50200093, None))

    def test_duplicate_slot_is_not_unique(self):
        report = state(items=[item(), item()])
        self.assertIsNone(cashshop._matching_item(report, 50200093, 9111000))


class ExitButtonTest(unittest.TestCase):
    def test_exit_button_uses_drawn_bottom_origin(self):
        self.assertEqual(cashshop._exit_button(Mock(), state()), (494 + 378 + 84, 590 + 15 + 24))

    def test_missing_exit_button_is_rejected(self):
        report = state()
        report["bottom"]["window"]["buttons"] = []
        with self.assertRaises(ClientError):
            cashshop._exit_button(Mock(), report)


class NavigationTest(unittest.TestCase):
    def setUp(self):
        self.backend = Mock()
        self.bridge = self.enterContext(patch.object(cashshop, "_bridge")).return_value
        self.observe = self.enterContext(patch.object(cashshop, "_observe"))
        self.click = self.enterContext(patch.object(cashshop, "_click"))
        self.key = self.enterContext(patch.object(cashshop.win32_input, "cashshop_key"))
        self.enterContext(patch.object(cashshop.time, "sleep"))
        self.enterContext(patch.object(cashshop.time, "monotonic", side_effect=range(1000)))

    def test_open_only_waits_for_grid_and_skips_existing_shop(self):
        self.observe.side_effect = [state(grid=False), ClientError("native_observation_busy", "忙"), state(), state()]
        self.assertFalse(cashshop.open_shop(self.backend)["already_open"])
        self.assertTrue(cashshop.open_shop(self.backend)["already_open"])
        self.bridge.cashshop_open.assert_called_once_with()
        self.click.assert_not_called()
        self.key.assert_not_called()

    def test_tab_does_not_advance_or_buy_and_requires_right_category(self):
        self.observe.side_effect = [state(category=6), state(category=6), state(), state()]
        node = cashshop._tab_operation(self.backend, category=5, subcategory=2, offset=135)
        flow = Workflow({}, lambda: None)
        self.assertEqual(flow.ensure(node, wait=3).attempts, 1)
        self.assertEqual(flow.ensure(node, wait=3).attempts, 0)
        self.click.assert_called_once_with(self.backend, 647, 141)
        self.key.assert_not_called()

    def test_scan_tries_another_offset_only_after_miss(self):
        self.observe.side_effect = [state(category=1), state(category=1), state(category=1), state()]
        cashshop._select_category(self.backend, 5, timeout=0)
        self.assertEqual([call.args[1:] for call in self.click.call_args_list], [(814, 110), (540, 110)])
        self.key.assert_not_called()

    def test_page_down_waits_for_new_page_without_repeating_key(self):
        first = state(items=[], page=0)
        self.observe.side_effect = [first, first, state(page=1)]
        page, product = cashshop._find_item(self.backend, 50200093, 9111000)
        self.assertEqual(page["grid"]["page_zero_candidate"], 1)
        self.assertEqual(product, item())
        self.key.assert_called_once_with(self.backend, 0x22)
        self.click.assert_not_called()

    def test_closed_or_blocked_shop_never_dispatches_exit(self):
        self.observe.side_effect = [state(grid=False), state(modal=modal())]
        guard = Mock()
        self.assertTrue(cashshop.close_shop(self.backend, before_exit=guard)["already_closed"])
        with self.assertRaises(ClientError) as caught:
            cashshop.close_shop(self.backend, before_exit=guard)
        self.assertEqual(caught.exception.code, "cashshop_close_blocked")
        guard.assert_not_called()
        self.click.assert_not_called()

    def test_missing_field_after_exit_is_observation_only(self):
        self.observe.side_effect = [state(), state(grid=False)]
        self.bridge.snapshot.return_value = {"ready": False}
        with self.assertRaises(ClientError) as caught:
            cashshop.close_shop(self.backend, timeout=3)
        self.assertEqual(caught.exception.code, "cashshop_exit_not_confirmed")
        self.assertEqual(caught.exception.details["workflow"]["attempts"], 0)
        self.click.assert_called_once_with(self.backend, 956, 629)


class DryRunTest(unittest.TestCase):
    def test_closed_shop_reports_plan_without_input(self):
        with (
            patch.object(cashshop, "_observe", return_value=state(grid=False)),
            patch.object(cashshop, "_click") as click,
        ):
            result = cashshop.expand(Mock(), "equip", dry_run=True, keep_open=False)
        click.assert_not_called()
        self.assertFalse(result["input_dispatched"])
        self.assertEqual(result["state"], "cashshop_closed")
        self.assertIn("cashshop_closed", result["blockers"])

    def test_visible_target_reports_no_blockers(self):
        with (
            patch.object(cashshop, "_observe", return_value=state()),
            patch.object(cashshop, "_capacity", return_value=24),
        ):
            result = cashshop.expand(Mock(), "equip", dry_run=True, keep_open=False)
        self.assertFalse(result["input_dispatched"])
        self.assertEqual(result["target"]["sn"], 50200093)
        self.assertEqual(result["blockers"], [])

    def test_low_credit_only_blocks_guarded_expansion_in_preview(self):
        with (
            patch.object(cashshop, "_observe", return_value=state(nx_credit=100)),
            patch.object(cashshop, "_capacity", return_value=24),
        ):
            manual = cashshop.expand(Mock(), "equip", dry_run=True, keep_open=False)
            guarded = cashshop.expand(Mock(), "equip", dry_run=True, keep_open=False, guard=Mock())
            direct = cashshop.buy(Mock(), sn=50200093, item=None, dry_run=True, keep_open=False)
        self.assertEqual(manual["blockers"], [])
        self.assertEqual(direct["blockers"], [])
        self.assertIn("insufficient_cash", guarded["blockers"])

    def test_expansion_preflight_checks_capacity_quote_and_reserve_without_input(self):
        with (
            patch.object(cashshop, "_observe", return_value=state(items=[item(price=6500)], nx_credit=7000)),
            patch.object(cashshop, "_capacity", return_value=92),
            patch.object(cashshop, "_click") as click,
        ):
            result = cashshop.expand(Mock(), "equip", dry_run=True, keep_open=False, reserve=1000)
        click.assert_not_called()
        self.assertEqual(result["state"], "blocked")
        self.assertCountEqual(result["blockers"], ["insufficient_cash", "price_mismatch", "capacity_limit"])


class ExpansionTest(unittest.TestCase):
    def setUp(self):
        self.backend = Mock()
        self.backend.read.return_value = {"native_values_valid": True, "capacities": {"2": 88}}
        self.product = item(sn=50200094, item_id=9112000, price=6800)
        self.page = state(items=[self.product], nx_credit=10000)
        self.confirm = state(
            items=[self.product], nx_credit=10000, modal=modal(sn=50200094, item_id=9112000, price=6800)
        )
        self.open = self.enterContext(patch.object(cashshop, "_open_if_needed", return_value=(state(items=[]), True)))
        self.enterContext(patch.object(cashshop, "_select_category"))
        self.enterContext(patch.object(cashshop, "_select_subcategory"))
        self.find = self.enterContext(patch.object(cashshop, "_find_item"))
        self.observe = self.enterContext(patch.object(cashshop, "_observe", return_value=self.page))
        self.click = self.enterContext(patch.object(cashshop, "_click"))
        self.enterContext(patch.object(cashshop, "_dismiss_notice", return_value=True))
        self.enterContext(patch.object(cashshop.time, "sleep"))

    def test_refuses_overflow_before_entering_shop(self):
        for capacity in (92, 96):
            with self.subTest(capacity=capacity):
                self.backend.read.return_value["capacities"]["2"] = capacity
                with self.assertRaises(ClientError) as caught:
                    cashshop.expand(self.backend, "use", dry_run=False, keep_open=False)
                self.assertEqual(caught.exception.code, "cashshop_capacity_limit")
        self.open.assert_not_called()
        self.click.assert_not_called()

    def test_changed_price_or_insufficient_reserve_never_clicks_buy(self):
        for price, reserve, error in (
            (6801, 0, "cashshop_price_mismatch"),
            (6799, 0, "cashshop_price_mismatch"),
            (6800, 3201, "cashshop_insufficient_cash"),
            (6800, -1, "usage"),
        ):
            with self.subTest(price=price, reserve=reserve):
                self.product["price_candidate"] = price
                with self.assertRaises(ClientError) as caught:
                    cashshop.expand(self.backend, "use", dry_run=False, keep_open=True, reserve=reserve)
                self.assertEqual(caught.exception.code, error)
        self.click.assert_not_called()

    def test_changed_balance_at_confirmation_cancels_without_payment(self):
        self.confirm["grid"]["nx_credit"] -= 1
        self.observe.side_effect = [self.page, self.confirm, self.page]
        with self.assertRaises(ClientError) as caught:
            cashshop.expand(self.backend, "use", dry_run=False, keep_open=True, reserve=3200)
        self.assertEqual(caught.exception.code, "cashshop_balance_changed")
        self.assertEqual([call.args[1:] for call in self.click.call_args_list], [(613, 219), (727, 430)])

    def test_guard_can_withdraw_permission_immediately_before_payment(self):
        def guard(page, phase):
            if phase == "confirm":
                raise ClientError("management_disabled", "托管已关闭。")

        self.observe.side_effect = [self.page, self.confirm, self.confirm, self.page]
        with self.assertRaises(ClientError) as caught:
            cashshop.expand(self.backend, "use", dry_run=False, keep_open=True, guard=guard)
        self.assertEqual(caught.exception.code, "management_disabled")
        self.assertEqual(caught.exception.details["workflow"]["attempts"], 0)
        self.assertEqual([call.args[1:] for call in self.click.call_args_list], [(613, 219), (727, 430)])

    def test_guarded_expansion_locates_product_and_confirms_exact_reserve_and_limit(self):
        self.observe.side_effect = [self.page, self.confirm, state(nx_credit=3200)]
        self.backend.read.side_effect = [
            self.backend.read.return_value,
            {"native_values_valid": True, "capacities": {"2": 96}},
        ]
        calls = []
        result = cashshop.expand(
            self.backend,
            "use",
            dry_run=False,
            keep_open=True,
            reserve=3200,
            guard=lambda page, phase: calls.append((phase, self.click.call_count)),
        )
        self.open.assert_called_once()
        self.find.assert_called_once_with(self.backend, 50200094, 9112000)
        self.assertEqual(calls, [("buy", 0), ("dialog", 1), ("confirm", 1), ("paid", 2)])
        self.assertEqual(result["cash"], {"before": 10000, "after": 3200})
        self.assertEqual(result["capacity"], {"inventory_type": 2, "before": 88, "after": 96})

    def test_debit_without_capacity_gain_is_not_replayed_or_reported_paid(self):
        self.observe.side_effect = [self.page, self.confirm, state(nx_credit=3200)]
        guard = Mock()
        with self.assertRaises(ClientError) as caught:
            cashshop.expand(self.backend, "use", dry_run=False, keep_open=True, guard=guard)
        self.assertEqual(caught.exception.code, "cashshop_capacity_not_confirmed")
        self.assertEqual(self.click.call_count, 2)
        self.assertEqual([call.args[1] for call in guard.call_args_list], ["buy", "dialog", "confirm"])


class PurchaseTransactionTest(unittest.TestCase):
    BUY = (613, 219)
    CONFIRM = (677, 430)
    EXIT = (956, 629)
    DISMISS = (735, 397)

    def setUp(self):
        self.backend = Mock()
        self.capacity = 24
        self.backend.read.side_effect = lambda *_: {"native_values_valid": True, "capacities": {"1": self.capacity}}
        self.bridge = self.enterContext(patch.object(cashshop, "_bridge")).return_value
        self.bridge.snapshot.return_value = {"ready": True, "character": {"id": 42}}
        self.enterContext(patch.object(cashshop.time, "sleep"))
        self.enterContext(patch.object(cashshop.time, "monotonic", side_effect=range(1000)))
        self.page = state()
        self.dialog = state(modal=modal())
        self.paid = state(nx_credit=33600, notice=notice())
        self.delayed = []
        self.clicks = []
        self.lose = set()
        self.enterContext(patch.object(cashshop, "_observe", side_effect=self.observe))
        self.enterContext(patch.object(cashshop, "_click", side_effect=self.click))
        self.key = self.enterContext(patch.object(cashshop.win32_input, "cashshop_key"))

    def observe(self, backend):
        if self.clicks and self.clicks[-1] == self.CONFIRM and self.delayed:
            sample = self.delayed.pop(0)
            if isinstance(sample, ClientError):
                raise sample
            return sample
        return self.page

    def click(self, backend, x, y):
        point = x, y
        self.clicks.append(point)
        if point == self.BUY:
            self.page = self.dialog
        elif point == self.CONFIRM:
            self.page = self.paid
            self.capacity = 32
        elif point == self.EXIT:
            self.page = state(grid=False)
        elif point == (727, 430):
            self.page = state()
        elif point == (685, 397):
            self.page = state(modal=modal())
        elif point == self.DISMISS:
            self.page = state(nx_credit=self.page["grid"]["nx_credit"])
        else:
            self.fail(f"意外点击 {point}")
        if point in self.lose:
            raise ClientError("win32_input_not_confirmed", "回执丢失。")

    def expand(self, *, keep_open=True):
        return cashshop.expand(self.backend, "equip", dry_run=False, keep_open=keep_open)

    def test_happy_path_records_confirm_and_verifies_deltas(self):
        self.bridge.snapshot.side_effect = [
            ClientError("stale_bridge_state", "过期"),
            {"ready": False},
            {"ready": True},
        ]
        result = self.expand(keep_open=False)
        self.assertEqual(result["status"], "purchased")
        self.assertEqual(result["cash"], {"before": 40000, "after": 33600})
        self.assertEqual(result["capacity"], {"inventory_type": 1, "before": 24, "after": 32})
        self.assertTrue(result["closed"])
        self.assertFalse(result["opened_by_cli"])
        self.assertEqual(self.clicks, [self.BUY, self.CONFIRM, self.DISMISS, self.EXIT])
        self.key.assert_not_called()
        self.bridge.cashshop_open.assert_not_called()

    def test_lost_input_receipts_and_late_credit_do_not_replay(self):
        self.lose.update([self.BUY, self.CONFIRM, self.DISMISS, self.EXIT])
        self.delayed = [self.dialog, ClientError("native_observation_busy", "忙"), state()]
        self.assertTrue(self.expand(keep_open=False)["closed"])
        self.assertEqual(self.clicks, [self.BUY, self.CONFIRM, self.DISMISS, self.EXIT])

    def test_missing_final_shop_read_after_return_only_reobserves(self):
        missing = True

        def observe(backend):
            nonlocal missing
            if self.clicks[-1:] == [self.EXIT] and self.bridge.snapshot.called and missing:
                missing = False
                raise ClientError("native_observation_busy", "原生观察繁忙")
            return self.observe(backend)

        cashshop._observe.side_effect = observe
        self.assertTrue(self.expand(keep_open=False)["closed"])
        self.assertFalse(missing)
        self.assertEqual(self.clicks, [self.BUY, self.CONFIRM, self.DISMISS, self.EXIT])

    def test_balance_mismatch_is_not_confirmed(self):
        self.paid = state(nx_credit=39990)
        with self.assertRaises(ClientError) as caught:
            self.expand()
        self.assertEqual(caught.exception.code, "cashshop_purchase_not_confirmed")
        self.assertEqual(self.clicks, [self.BUY, self.CONFIRM])

    def test_non_credit_currency_change_is_rejected(self):
        self.paid["grid"]["maple_point"] = 100
        with self.assertRaises(ClientError) as caught:
            self.expand()
        self.assertEqual(caught.exception.code, "cashshop_payment_mismatch")
        self.assertEqual(self.clicks, [self.BUY, self.CONFIRM])

    def test_unchanged_credit_waits_then_reports_unknown_without_trying_next_candidate(self):
        self.paid = self.dialog
        self.lose.add(self.CONFIRM)
        with patch.object(cashshop, "_catalog_candidates", return_value=[{"sn": 50200093}, {"sn": 50200094}]):
            with self.assertRaises(ClientError) as caught:
                cashshop.buy(self.backend, sn=None, item=9111000, dry_run=False, keep_open=False)
        self.assertEqual(caught.exception.code, "cashshop_purchase_not_confirmed")
        self.assertEqual(
            caught.exception.details["workflow"],
            {"step": "cashshop_payment", "attempts": 1, "reason": "cashshop_purchase_not_confirmed"},
        )
        self.assertEqual(self.clicks, [self.BUY, self.CONFIRM])
        self.key.assert_not_called()

    def test_missing_dialog_retries_only_opening_not_payment(self):
        original = self.dialog

        def miss(backend, x, y):
            if not self.clicks:
                self.clicks.append((x, y))
                return
            self.dialog = original
            self.click(backend, x, y)

        with patch.object(cashshop, "_click", side_effect=miss):
            result = self.expand()
        self.assertEqual(result["status"], "purchased")
        self.assertEqual(self.clicks.count(self.BUY), 2)
        self.assertEqual(self.clicks.count(self.CONFIRM), 1)

    def test_missing_dialog_stops_at_buy(self):
        self.dialog = state()
        with self.assertRaises(ClientError) as caught:
            self.expand()
        self.assertEqual(caught.exception.code, "cashshop_modal_not_confirmed")
        self.assertEqual(caught.exception.details["workflow"]["step"], "cashshop_buy")
        self.assertEqual(self.clicks, [self.BUY, self.BUY])

    def test_missing_dialog_and_changed_balance_never_click_again(self):
        self.dialog = state(nx_credit=39000)
        with self.assertRaises(ClientError):
            self.expand()
        self.assertEqual(self.clicks, [self.BUY])

    def test_only_guarded_expansion_blocks_low_credit_before_buy_click(self):
        self.page = state(nx_credit=100)
        with self.assertRaises(ClientError) as caught:
            cashshop.expand(self.backend, "equip", dry_run=False, keep_open=True, guard=Mock())
        self.assertEqual(caught.exception.code, "cashshop_insufficient_cash")
        self.assertEqual(self.clicks, [])
        self.dialog = state(nx_credit=100, notice=notice())
        with self.assertRaises(ClientError) as rejected:
            self.expand()
        self.assertEqual(rejected.exception.code, "cashshop_purchase_rejected")
        self.assertEqual(self.clicks, [self.BUY, self.DISMISS])

    def test_direct_low_credit_never_switches_currency_or_replays_payment(self):
        offer = dict(sn=50200001, item_id=5030001, price=500)
        self.page = state(items=[item(**offer)], nx_credit=0)
        self.dialog = state(items=[item(**offer)], nx_credit=0, modal=modal(**offer))
        self.paid = state(nx_credit=0)
        for page in (self.page, self.dialog, self.paid):
            page["grid"].update(maple_point=3000, nx_prepaid=5000)
        with self.assertRaises(ClientError) as caught:
            cashshop.buy(self.backend, sn=offer["sn"], item=None, dry_run=False, keep_open=True)
        self.assertEqual(caught.exception.code, "cashshop_purchase_not_confirmed")
        self.assertEqual(self.clicks, [self.BUY, self.CONFIRM])

    def test_modal_mismatch_cancels_and_never_confirms(self):
        self.dialog = state(modal=modal(sn=50200092))
        with self.assertRaises(ClientError) as caught:
            self.expand()
        self.assertEqual(caught.exception.code, "cashshop_modal_mismatch")
        self.assertEqual(self.clicks, [self.BUY, (727, 430)])

    def test_notice_failure_reports_after_purchase(self):
        self.paid["notice"]["window"]["buttons"] = []
        with self.assertRaises(ClientError) as caught:
            self.expand(keep_open=False)
        self.assertEqual(caught.exception.code, "cashshop_layout_unavailable")
        self.assertEqual(caught.exception.details["workflow"]["step"], "cashshop_notice")
        self.assertEqual(caught.exception.details["purchase"]["cash"], {"before": 40000, "after": 33600})
        self.assertEqual(self.clicks, [self.BUY, self.CONFIRM])

    def test_notice_stays_open_after_purchase(self):
        def stick(backend, x, y):
            if (x, y) == self.DISMISS:
                self.clicks.append((x, y))
            else:
                self.click(backend, x, y)

        with patch.object(cashshop, "_click", side_effect=stick), self.assertRaises(ClientError) as caught:
            self.expand(keep_open=False)
        self.assertEqual(caught.exception.code, "cashshop_notice_not_dismissed")
        self.assertEqual(caught.exception.details["purchase"]["status"], "purchased")
        self.assertEqual(self.clicks, [self.BUY, self.CONFIRM, self.DISMISS])

    def test_duplicate_confirmation_opens_standard_modal(self):
        self.dialog = state(notice=duplicate_notice())
        self.assertEqual(self.expand()["status"], "purchased")
        self.assertEqual(self.clicks, [self.BUY, (685, 397), self.CONFIRM, self.DISMISS])

    def test_single_button_notice_reports_rejection(self):
        self.dialog = state(notice=notice())
        with self.assertRaises(ClientError) as caught:
            self.expand()
        self.assertEqual(caught.exception.code, "cashshop_purchase_rejected")
        self.assertEqual(self.clicks, [self.BUY, self.DISMISS])

    def test_disabled_buy_button_is_not_clicked(self):
        self.page["grid"]["window"]["buttons"][0]["enabled"] = False
        with self.assertRaises(ClientError) as caught:
            self.expand()
        self.assertEqual(caught.exception.code, "cashshop_purchase_disabled")
        self.assertEqual(self.clicks, [])


class BuyTargetTest(unittest.TestCase):
    def test_item_dry_run_uses_first_catalog_candidate(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        self.enterContext(patch.dict(os.environ))
        os.environ.pop("MAPLE_RESOURCES_CONFIG", None)
        write_img(
            root / "Data/Etc/Commodity.img", {"1": {"ItemId": 9111000, "SN": 50200093, "Price": 6400, "OnSale": 1}}
        )
        (root / "Data/Etc/other.img").write_bytes(b"not a commodity")
        with patch.object(cashshop, "_dry_run", return_value={"dry_run": True}) as dry:
            result = cashshop.buy(Mock(root=root), sn=None, item=9111000, dry_run=True, keep_open=False)
        self.assertTrue(result["dry_run"])
        self.assertEqual(dry.call_args.kwargs["sn"], 50200093)

    def test_unknown_item_is_rejected_without_input(self):
        with patch.object(cashshop, "_catalog_candidates", return_value=[]), patch.object(cashshop, "_click") as click:
            with self.assertRaises(ClientError) as caught:
                cashshop.buy(Mock(), sn=None, item=1234567, dry_run=False, keep_open=False)
        self.assertEqual(caught.exception.code, "cashshop_item_not_found")
        click.assert_not_called()

    def test_sn_and_item_are_mutually_exclusive(self):
        with self.assertRaises(ClientError):
            cashshop.buy(Mock(), sn=50200093, item=9111000, dry_run=True, keep_open=False)


class NoticeControlsTest(unittest.TestCase):
    def test_notice_control_ids(self):
        self.assertEqual(cashshop._notice_controls(notice()["window"]), {1})
        self.assertEqual(cashshop._notice_controls(duplicate_notice()["window"]), {6, 7})
        self.assertEqual(cashshop._notice_controls({}), set())


class BuyCandidateFallbackTest(unittest.TestCase):
    def test_disabled_candidate_falls_through_to_next_sn(self):
        candidates = [
            {"sn": 30100000, "item_id": 5071000, "price": 300, "on_sale": True},
            {"sn": 30100001, "item_id": 5071000, "price": 3000, "on_sale": True},
        ]
        disabled = ClientError("cashshop_purchase_disabled", "disabled", {})
        with (
            patch.object(cashshop, "_catalog_candidates", return_value=candidates),
            patch.object(
                cashshop, "_purchase", side_effect=[disabled, {"status": "purchased", "sn": 30100001}]
            ) as purchase,
        ):
            result = cashshop.buy(Mock(), sn=None, item=5071000, dry_run=False, keep_open=False)
        self.assertEqual(result["sn"], 30100001)
        self.assertEqual(purchase.call_count, 2)

    def test_all_disabled_candidates_report_disabled(self):
        candidates = [{"sn": 30100000, "item_id": 5071000, "price": 300, "on_sale": True}]
        disabled = ClientError("cashshop_purchase_disabled", "disabled", {"control_id": 2009})
        with (
            patch.object(cashshop, "_catalog_candidates", return_value=candidates),
            patch.object(cashshop, "_purchase", side_effect=disabled),
        ):
            with self.assertRaises(ClientError) as caught:
                cashshop.buy(Mock(), sn=None, item=5071000, dry_run=False, keep_open=False)
        self.assertEqual(caught.exception.code, "cashshop_purchase_disabled")


if __name__ == "__main__":
    unittest.main()
