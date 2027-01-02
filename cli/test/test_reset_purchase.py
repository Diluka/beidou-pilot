"""手动补购重置卷：回放商城、背包及桌面边界，实际执行付款与取出守卫。"""

import os
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import cashshop as shop, reset_purchase
from beidou_pilot.errors import ClientError
from test.test_cashshop import item, modal, notice, state

TAB, BUY, CONFIRM, DISMISS, EXIT = (692, 110), (613, 219), (677, 430), (735, 397), (956, 629)


class ResetPurchase(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="dev", BEIDOU_CONTROL_LEASE_CHARACTER_ID="42"))
        self.backend = Mock()
        self.backend.runtime.character_id = 42
        self.backend.runtime.run_id = "run"
        self.backend.read.side_effect = self.read
        self.backend.desktop.side_effect = self.withdraw
        self.bridge = Mock()
        self.bridge.snapshot.side_effect = self.snapshot
        self.bridge.cashshop_open.side_effect = lambda: self.advance("home")
        self.enterContext(patch.object(shop, "_bridge", return_value=self.bridge))
        self.enterContext(patch.object(shop, "_observe", side_effect=self.observe))
        self.enterContext(patch.object(shop, "_click", side_effect=self.click))
        self.enterContext(patch.object(shop.time, "sleep"))
        self.enterContext(patch.object(shop.time, "monotonic", side_effect=range(100000)))
        self.next_page = self.enterContext(patch.object(shop.win32_input, "cashshop_key", side_effect=self.turn_page))
        self.phase, self.page = "before", 0
        self.clicks = []
        self.offer = dict(item_id=5050001, sn=30000001, price=2400)
        self.bag = [dict(inventory_type=5, slot=1, item_id=5000020, quantity=None)]
        self.credit = 20000
        self.receipt = None
        self.mutate = lambda phase, report: None

    def snapshot(self):
        field = self.phase in ("before", "returned")
        return dict(
            instance_id="gui",
            run_id="run",
            pid=7,
            map_id=10000,
            ready=field,
            scene_generation={"before": 2, "returned": 5}.get(self.phase, 3),
            character={"id": 42} if field else None,
            command={"status": "idle"},
            held_keys=[],
        )

    def read(self, domain, *args):
        returned = self.phase == "returned"
        report = dict(
            instance_id="gui",
            client={"run_id": "run"},
            scene_generation=5 if returned else 2,
            native_values_valid=True,
            unavailable=[],
        )
        if domain == "character":
            report.update(
                character_id=42, action_idle=True, pet_care=dict(character_id=42, generation=6 if returned else 3)
            )
        else:
            self.assertEqual((domain, *args), ("inventory", "--type", "5"))
            report.update(checksums_valid=True, capacities={"5": 2}, items=self.bag.copy())
            if returned and self.receipt:
                report["items"].append(dict(inventory_type=5, slot=2, item_id=self.offer["item_id"], quantity=1))
            self.mutate(self.phase, report)
        return report

    def advance(self, phase):
        self.phase = phase

    def turn_page(self, backend, key):
        self.assertEqual(key, shop.VK_PAGE_DOWN)
        self.page = 1 - self.page

    def observe(self, backend):
        if self.phase in ("before", "returned"):
            return state(grid=False)
        paid = self.phase in ("paid", "dismissed")
        row = {"item_id": self.offer["item_id"], "sn": self.offer["sn"], "instance": "123456789012", "quantity": 1}
        report = state(
            category=0 if self.phase == "home" else 3,
            subcategory=0,
            page=self.page,
            items=[item(**self.offer) if self.page else item(sn=30000099, item_id=self.offer["item_id"])] + [None] * 9,
            nx_credit=self.credit - self.offer["price"] if paid else self.credit,
            modal=modal(**self.offer) if self.phase == "modal" else None,
            notice=notice() if self.phase in ("paid", "rejected") else None,
        )
        report.update(
            instance_id="gui",
            client={"run_id": "run"},
            scene_generation=3,
            game_geometry=dict(x=323, y=119, width=1280, height=720),
            locker=dict(
                character_id=42, generation=4, complete=True, items=[row] if paid else [], last_withdrawal=self.receipt
            ),
        )
        self.mutate(self.phase, report)
        return report

    def click(self, backend, x, y):
        self.clicks.append((x, y))
        if (x, y) == EXIT:
            self.advance("returned")
            return
        if (x, y) == BUY:
            self.assertEqual(self.page, 1)
        expected, phase = {
            "home": (TAB, "page"),
            "page": (BUY, "modal" if self.credit else "rejected"),
            "modal": (CONFIRM, "paid"),
            "paid": (DISMISS, "dismissed"),
            "rejected": (DISMISS, "page"),
        }[self.phase]
        self.assertEqual((x, y), expected)
        self.advance(phase)

    def withdraw(self, actions):
        self.assertEqual(self.phase, "dismissed")
        self.assertEqual(actions, [{"action": "double-click", "x": 599, "y": 544}])
        self.credit -= self.offer["price"]
        self.receipt = dict(item_id=self.offer["item_id"], sn=self.offer["sn"], instance="123456789012", slot=2)
        self.advance("withdrawn")

    def checkout(self):
        return reset_purchase.checkout(self.backend, item_id=self.offer["item_id"])

    def fails(self, cause, *, attempted=False):
        with self.assertRaises(ClientError) as caught:
            self.checkout()
        self.assertEqual(
            caught.exception.code, "reset_purchase_unconfirmed" if attempted else "reset_purchase_rejected"
        )
        self.assertEqual(caught.exception.details["cause"], cause)
        self.assertEqual(self.clicks.count(CONFIRM), int(attempted))

    def test_single_scroll_and_exact_debit_for_each_job(self):
        for rank, (sn, price) in enumerate(
            ((30000001, 2400), (30000003, 4900), (30000006, 9300), (30000015, 12000)), 1
        ):
            with self.subTest(rank=rank):
                self.phase, self.page, self.receipt = "before", 0, None
                self.clicks.clear()
                self.offer.update(item_id=5050000 + rank, sn=sn, price=price)
                self.credit = 20000
                self.assertEqual(
                    self.checkout(),
                    dict(
                        status="delivered",
                        character_id=42,
                        credit=20000,
                        credit_after=20000 - price,
                        slot=2,
                        instance="123456789012",
                        **self.offer,
                    ),
                )
                self.assertEqual(self.clicks, [TAB, BUY, CONFIRM, DISMISS, EXIT])
                self.assertEqual(self.backend.desktop.call_count, rank)
                self.assertEqual(self.next_page.call_count, rank)

    def test_owned_or_wrong_target_never_opens_shop(self):
        self.bag.append(dict(inventory_type=5, slot=2, item_id=5050001, quantity=3))
        self.assertEqual(self.checkout(), dict(status="already_owned", character_id=42, item_id=5050001))
        self.offer["item_id"] = 5050000
        self.fails("invalid_target")
        self.offer["item_id"] = 5050002
        self.fails("inventory_full")
        self.bridge.cashshop_open.assert_not_called()

    def test_shop_rejection_instead_of_local_credit_threshold(self):
        self.credit = 0
        self.fails("cashshop_purchase_rejected")
        self.assertEqual(self.clicks, [TAB, BUY, DISMISS, EXIT])

    def test_reserved_purchase_still_requires_funds(self):
        self.phase, self.page, self.credit = "page", 1, 1
        with self.assertRaises(ClientError) as caught:
            shop._purchase(
                self.backend, sn=30000001, item_id=5050001, capacity_type=None, keep_open=True, guard=Mock(), reserve=1
            )
        self.assertEqual(caught.exception.code, "cashshop_insufficient_cash")
        self.assertEqual(self.clicks, [])

    def test_locker_not_empty(self):
        self.mutate = lambda phase, p: phase == "home" and p["locker"].update(items=[self.offer])
        self.fails("locker_not_empty")
        self.assertEqual(self.clicks, [EXIT])

    def test_character_changes_before_payment(self):
        self.mutate = lambda phase, p: phase == "modal" and p["locker"].update(character_id=43)
        self.fails("shop_changed")

    def test_duplicate_sn_is_not_a_unique_offer(self):
        def duplicate(phase, report):
            if phase == "page" and self.page == 1:
                report["grid"]["items"][3] = item(slot=3, **self.offer)

        self.mutate = duplicate
        self.fails("cashshop_item_unverified")
        self.assertEqual(self.clicks, [TAB, EXIT])

    def test_confirm_click_failure_is_already_pending(self):
        def fail_on_confirm(backend, x, y):
            self.click(backend, x, y)
            if (x, y) == CONFIRM:
                raise ClientError("dispatch_timeout", "点击回执超时。")

        shop._click.side_effect = fail_on_confirm
        self.fails("dispatch_timeout", attempted=True)
        self.assertEqual(self.clicks, [TAB, BUY, CONFIRM])

    def test_changed_offer_cannot_be_confirmed(self):
        self.mutate = lambda phase, p: phase == "modal" and p["grid"]["items"][0].update(price_candidate=1234)
        self.fails("quote_changed")

    def test_wrong_debit_does_not_withdraw_or_retry(self):
        self.mutate = lambda phase, p: phase == "paid" and p["grid"].update(nx_credit=1)
        self.fails("cashshop_purchase_not_confirmed", attempted=True)
        self.backend.desktop.assert_not_called()

    def test_multiple_scrolls_do_not_withdraw(self):
        self.mutate = lambda phase, p: phase == "paid" and p["locker"]["items"][0].update(quantity=5)
        self.fails("locker_mismatch", attempted=True)
        self.backend.desktop.assert_not_called()

    def test_mismatched_withdrawal_stops_in_shop(self):
        self.mutate = lambda phase, p: phase == "withdrawn" and p["locker"]["last_withdrawal"].update(instance="444")
        self.fails("withdrawal_unknown", attempted=True)
        self.backend.desktop.assert_called_once()
        self.assertNotIn(EXIT, self.clicks)

    def test_missing_delivery_on_map_stays_unconfirmed(self):
        self.mutate = lambda phase, p: phase == "returned" and p["items"].pop()
        self.fails("delivery_mismatch", attempted=True)
        self.assertEqual(self.clicks[-1], EXIT)

    def test_wrong_map_stays_unconfirmed(self):
        self.bridge.snapshot.side_effect = lambda: dict(
            self.snapshot(), map_id=123 if self.phase == "returned" else 10000
        )
        self.fails("pet_scene_changed", attempted=True)
        self.assertEqual(self.clicks[-1], EXIT)
