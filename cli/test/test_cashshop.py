"""现金商城购买事务的离线合同测试；用本地夹具和模拟窗口，不连接客户端。"""

import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import cashshop
from beidou_pilot.errors import ClientError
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
            "buttons": [{"control_id": 1, "layout_x": 205, "layout_y": 86, "width": 47, "height": 19}],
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

    def test_insufficient_cash_is_reported(self):
        with (
            patch.object(cashshop, "_observe", return_value=state(nx_credit=100)),
            patch.object(cashshop, "_capacity", return_value=24),
        ):
            result = cashshop.expand(Mock(), "equip", dry_run=True, keep_open=False)
        self.assertIn("insufficient_cash", result["blockers"])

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
        self.observe.side_effect = [self.page, self.confirm]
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
    def test_happy_path_records_confirm_and_verifies_deltas(self):
        clicks: list[tuple[int, int]] = []
        with (
            patch.object(cashshop, "_open_if_needed", return_value=(state(), True)),
            patch.object(cashshop, "_require_clean", return_value=state()["grid"]),
            patch.object(cashshop, "_select_category", return_value=state()),
            patch.object(cashshop, "_select_subcategory", return_value=state()),
            patch.object(cashshop, "_find_item", return_value=(state(), item())),
            patch.object(cashshop, "_wait_modal", return_value=(state(modal=modal()), modal())),
            patch.object(cashshop, "_wait", return_value=state()),
            patch.object(cashshop, "_dismiss_notice", return_value=True),
            patch.object(cashshop, "_observe", return_value=state(nx_credit=33600)),
            patch.object(cashshop, "_capacity", side_effect=[24, 32]),
            patch.object(cashshop, "_balances", side_effect=[(40000, 0, 0)] * 3 + [(33600, 0, 0)] * 2),
            patch.object(cashshop, "close_shop") as close,
            patch.object(cashshop, "_click", side_effect=lambda backend, x, y: clicks.append((x, y))),
        ):
            result = cashshop.expand(Mock(), "equip", dry_run=False, keep_open=False)
        self.assertEqual(result["status"], "purchased")
        self.assertEqual(result["cash"], {"before": 40000, "after": 33600})
        self.assertEqual(result["capacity"], {"inventory_type": 1, "before": 24, "after": 32})
        self.assertTrue(result["closed"])
        close.assert_called_once()
        # 购买按钮 (515+80+18, 155+55+9) 与确认按钮 (497+157+23, 262+159+9)
        self.assertEqual(clicks[0], (613, 219))
        self.assertEqual(clicks[1], (677, 430))

    def test_balance_mismatch_is_not_confirmed(self):
        with (
            patch.object(cashshop, "_open_if_needed", return_value=(state(), True)),
            patch.object(cashshop, "_require_clean", return_value=state()["grid"]),
            patch.object(cashshop, "_select_category", return_value=state()),
            patch.object(cashshop, "_select_subcategory", return_value=state()),
            patch.object(cashshop, "_find_item", return_value=(state(), item())),
            patch.object(cashshop, "_wait_modal", return_value=(state(modal=modal()), modal())),
            patch.object(cashshop, "_wait", return_value=state()),
            patch.object(cashshop, "_observe", return_value=state(nx_credit=39990)),
            patch.object(cashshop, "_capacity", return_value=24),
            patch.object(cashshop, "_balances", side_effect=[(40000, 0, 0)] * 3 + [(39990, 0, 0)] * 2),
            patch.object(cashshop, "_click"),
        ):
            with self.assertRaises(ClientError) as caught:
                cashshop.expand(Mock(), "equip", dry_run=False, keep_open=True)
        self.assertEqual(caught.exception.code, "cashshop_purchase_not_confirmed")

    def test_non_credit_currency_change_is_rejected(self):
        with (
            patch.object(cashshop, "_open_if_needed", return_value=(state(), True)),
            patch.object(cashshop, "_require_clean", return_value=state()["grid"]),
            patch.object(cashshop, "_select_category", return_value=state()),
            patch.object(cashshop, "_select_subcategory", return_value=state()),
            patch.object(cashshop, "_find_item", return_value=(state(), item())),
            patch.object(cashshop, "_wait_modal", return_value=(state(modal=modal()), modal())),
            patch.object(cashshop, "_observe", return_value=state()),
            patch.object(cashshop, "_capacity", return_value=24),
            patch.object(cashshop, "_balances", side_effect=[(40000, 0, 0)] * 3 + [(33600, 100, 0)] * 2),
            patch.object(cashshop, "_click"),
        ):
            with self.assertRaises(ClientError) as caught:
                cashshop.expand(Mock(), "equip", dry_run=False, keep_open=True)
        self.assertEqual(caught.exception.code, "cashshop_payment_mismatch")

    def test_unchanged_credit_waits_then_reports_unknown(self):
        with (
            patch.object(cashshop, "_open_if_needed", return_value=(state(), True)),
            patch.object(cashshop, "_require_clean", return_value=state()["grid"]),
            patch.object(cashshop, "_select_category", return_value=state()),
            patch.object(cashshop, "_select_subcategory", return_value=state()),
            patch.object(cashshop, "_find_item", return_value=(state(), item())),
            patch.object(cashshop, "_wait_modal", return_value=(state(modal=modal()), modal())),
            patch.object(cashshop, "_observe", return_value=state()),
            patch.object(cashshop, "_capacity", return_value=24),
            patch.object(cashshop, "_balances", return_value=(40000, 0, 0)),
            patch.object(cashshop, "_settle_purchase", return_value=(state(), 40000)),
            patch.object(cashshop, "_dismiss_notice", return_value=True),
            patch.object(cashshop, "_click"),
        ):
            with self.assertRaises(ClientError) as caught:
                cashshop.expand(Mock(), "equip", dry_run=False, keep_open=True)
        self.assertEqual(caught.exception.code, "cashshop_purchase_not_confirmed")

    def test_insufficient_cash_is_blocked_before_buy_click(self):
        clicks: list[tuple[int, int]] = []
        with (
            patch.object(cashshop, "_open_if_needed", return_value=(state(), True)),
            patch.object(cashshop, "_require_clean", return_value=state()["grid"]),
            patch.object(cashshop, "_select_category", return_value=state()),
            patch.object(cashshop, "_select_subcategory", return_value=state()),
            patch.object(cashshop, "_find_item", return_value=(state(), item())),
            patch.object(cashshop, "_observe", return_value=state()),
            patch.object(cashshop, "_capacity", return_value=24),
            patch.object(cashshop, "_balances", return_value=(100, 0, 0)),
            patch.object(cashshop, "_click", side_effect=lambda backend, x, y: clicks.append((x, y))),
        ):
            with self.assertRaises(ClientError) as caught:
                cashshop.expand(Mock(), "equip", dry_run=False, keep_open=True)
        self.assertEqual(caught.exception.code, "cashshop_insufficient_cash")
        self.assertEqual(clicks, [])

    def test_modal_mismatch_cancels_and_never_confirms(self):
        clicks: list[tuple[int, int]] = []
        wrong = modal(sn=50200092)
        with (
            patch.object(cashshop, "_open_if_needed", return_value=(state(), True)),
            patch.object(cashshop, "_require_clean", return_value=state()["grid"]),
            patch.object(cashshop, "_select_category", return_value=state()),
            patch.object(cashshop, "_select_subcategory", return_value=state()),
            patch.object(cashshop, "_find_item", return_value=(state(), item())),
            patch.object(cashshop, "_capacity", return_value=24),
            patch.object(cashshop, "_balances", return_value=(40000, 0, 0)),
            patch.object(cashshop, "_observe", side_effect=[state(), state(modal=wrong)]),
            patch.object(cashshop, "_click", side_effect=lambda backend, x, y: clicks.append((x, y))),
        ):
            with self.assertRaises(ClientError) as caught:
                cashshop.expand(Mock(), "equip", dry_run=False, keep_open=True)
        self.assertEqual(caught.exception.code, "cashshop_modal_mismatch")
        self.assertEqual(clicks, [(613, 219), (727, 430)])

    def test_notice_failure_reports_after_purchase(self):
        with (
            patch.object(cashshop, "_open_if_needed", return_value=(state(), True)),
            patch.object(cashshop, "_require_clean", return_value=state()["grid"]),
            patch.object(cashshop, "_select_category", return_value=state()),
            patch.object(cashshop, "_select_subcategory", return_value=state()),
            patch.object(cashshop, "_find_item", return_value=(state(), item())),
            patch.object(cashshop, "_wait_modal", return_value=(state(modal=modal()), modal())),
            patch.object(cashshop, "_wait", return_value=state()),
            patch.object(cashshop, "_observe", return_value=state(nx_credit=33600)),
            patch.object(cashshop, "_capacity", side_effect=[24, 32]),
            patch.object(cashshop, "_balances", side_effect=[(40000, 0, 0)] * 3 + [(33600, 0, 0)] * 2),
            patch.object(cashshop, "_dismiss_notice", return_value=False),
            patch.object(cashshop, "_click"),
        ):
            with self.assertRaises(ClientError) as caught:
                cashshop.expand(Mock(), "equip", dry_run=False, keep_open=True)
        self.assertEqual(caught.exception.code, "cashshop_notice_not_dismissed")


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


if __name__ == "__main__":
    unittest.main()


class NoticeControlsTest(unittest.TestCase):
    def test_notice_control_ids(self):
        self.assertEqual(cashshop._notice_controls(notice()["window"]), {1})
        self.assertEqual(cashshop._notice_controls(duplicate_notice()["window"]), {6, 7})
        self.assertEqual(cashshop._notice_controls({}), set())


class WaitModalTest(unittest.TestCase):
    def test_duplicate_confirmation_opens_standard_modal(self):
        observations = iter([state(notice=duplicate_notice()), state(modal=modal())])
        with (
            patch.object(cashshop, "_observe_retry", side_effect=lambda backend: next(observations)),
            patch.object(cashshop, "_click_notice_control") as click_notice,
        ):
            _, returned = cashshop._wait_modal(Mock(), 50200093, 9111000, 6400, timeout=3.0)
        self.assertEqual(returned["count"], 1)
        click_notice.assert_called_once()
        self.assertEqual(click_notice.call_args.args[2], 6)

    def test_single_button_notice_reports_rejection(self):
        with (
            patch.object(cashshop, "_observe_retry", return_value=state(notice=notice())),
            patch.object(cashshop, "_click_notice_control") as click_notice,
        ):
            with self.assertRaises(ClientError) as caught:
                cashshop._wait_modal(Mock(), 50200093, 9111000, 6400, timeout=3.0)
        self.assertEqual(caught.exception.code, "cashshop_purchase_rejected")
        self.assertEqual(click_notice.call_args.args[2], 1)


class PurchaseDisabledTest(unittest.TestCase):
    def test_disabled_buy_button_is_not_clicked(self):
        report = state()
        for button in report["grid"]["window"]["buttons"]:
            if button["control_id"] == 2000:
                button["enabled"] = False
        with (
            patch.object(cashshop, "_open_if_needed", return_value=(report, True)),
            patch.object(cashshop, "_require_clean", return_value=report["grid"]),
            patch.object(cashshop, "_select_category", return_value=report),
            patch.object(cashshop, "_select_subcategory", return_value=report),
            patch.object(cashshop, "_find_item", return_value=(report, item())),
            patch.object(cashshop, "_observe", return_value=report),
            patch.object(cashshop, "_balances", return_value=(40000, 0, 0)),
            patch.object(cashshop, "_capacity", return_value=24),
            patch.object(cashshop, "_click") as click,
        ):
            with self.assertRaises(ClientError) as caught:
                cashshop.expand(Mock(), "equip", dry_run=False, keep_open=True)
        self.assertEqual(caught.exception.code, "cashshop_purchase_disabled")
        click.assert_not_called()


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
