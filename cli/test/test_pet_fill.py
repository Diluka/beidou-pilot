"""从原宠现物出发，回放单件取回和差额购买。"""

from copy import deepcopy
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from beidou_pilot import cashshop as shop, pet_offers, pet_purchase
from test.test_cashshop import notice
from test.test_pet_purchase import BUY, CONFIRM, DISMISS, PET, PetShopCase


def stored(item_id, serial, sn=0):
    return dict(item_id=item_id, instance=str(serial), sn=sn, quantity=1)


class PetFill(PetShopCase):
    def setUp(self):
        super().setUp()
        root = Path(self.enterContext(TemporaryDirectory()))
        self.enterContext(patch.dict(os.environ, BEIDOU_BOT_ROOT=str(root)))
        self.backend.root = root
        self.permissions = root / "management.state"
        self.permissions.write_text("manage_pet=1\nmanage_pet_buy=1\nmanage_cash=1\n")
        self.pet = dict(item_id=PET, instance="888", slot=2, active=True)
        self.bag["items"].append(dict(inventory_type=5, slot=2, item_id=PET))
        self.care.update(pets=[self.pet], active_count=1, equipment={"23": 1812000})
        self.stock = []
        self.targets = []
        self.rejected = []
        self.buy = True
        self.slots = [1, 3, 4, 5, 6, 7, 8, 9, 10]
        self.instances = list(map(str, range(1001, 1010)))
        self.offers = self.offers[2:]

    def checkout(self):
        return pet_purchase.fill_set(self.backend, manifest=self.manifest, pet_id=PET, instance=888, buy=self.buy)

    def observe(self, backend):
        page = super().observe(backend)
        if self.phase not in ("before", "returned"):
            page["locker"]["items"][:0] = deepcopy(self.stock)
        if self.phase == "rejected":
            page.update(notice=notice(), notice_count=1)
        return page

    def click(self, backend, x, y):
        if (x, y) == BUY:
            item, _, price = self.pages[self.sub][self.page]
            if price > self.credit:
                self.rejected.append(item)
                self.advance("rejected")
                return
        if self.phase == "rejected":
            self.assertEqual((x, y), DISMISS)
            self.advance("page")
            return
        super().click(backend, x, y)

    def withdraw(self, actions):
        # 点击预期由回放指定，不根据被测代码选出的目标推算。
        index, x, y = self.targets.pop(0) if self.targets else (0, 599, 544)
        self.assertEqual(actions, [{"action": "double-click", "x": x, "y": y}])
        n = len(self.withdrawals)
        if self.phase == "dismissed":
            self.assertEqual(index, len(self.stock))
            code, sn, price = self.pages[self.sub][self.page]
            self.credit -= price
            row = stored(code, self.instances[n], sn)
        else:
            self.assertEqual(self.phase, "page")
            row = self.stock.pop(index)
        row.pop("quantity")
        self.withdrawals.append(dict(row, slot=self.slots[n]))
        self.advance("page")

    def test_worn_skipped_and_one_visit_for_eight_missing(self):
        self.credit = 11000
        self.assertEqual(
            self.checkout(),
            dict(status="filled", character_id=42, pet_id=PET, instance=888, withdrawn=0, purchased=8, spent=11000),
        )
        self.bridge.cashshop_open.assert_called_once()
        self.assertEqual(self.clicks.count(CONFIRM), 8)
        self.assertEqual(self.credit, 0)
        self.assertEqual([r["item_id"] for r in self.withdrawals], [*range(1812001, 1812008), 1802026])

    def test_all_in_bag_or_worn_already_filled(self):
        self.bag["items"].extend(
            dict(inventory_type=1, slot=slot, item_id=item) for slot, (item, _, _) in zip(self.slots, self.offers)
        )
        self.assertEqual(
            self.checkout(),
            dict(status="filled", character_id=42, pet_id=PET, instance=888, withdrawn=0, purchased=0, spent=0),
        )
        self.assertEqual(self.credit, self.total)
        self.assertEqual(self.withdrawals, [])

    def test_only_original_active_pet_and_known_inventory(self):
        for data, change in (
            (self.pet, {"instance": "889"}),
            (self.pet, {"active": False}),
            (self.care, {"pets": [self.pet, self.pet]}),
            (self.care, {"active_count": 2}),
            (self.care, {"equipment": {"23": None}}),
            (self.care, {"inventory_complete": False}),
            (self.bag, {"checksums_valid": False}),
            (self.bag, {"items": self.bag["items"][:-1]}),
        ):
            with self.subTest(change=change), patch.dict(data, change):
                self.fails("pet_purchase_rejected")
        for self.manifest in (self.manifest.replace(str(PET), "5000041"), self.quoted):
            self.fails("pet_purchase_rejected")
        self.bridge.cashshop_open.assert_not_called()

    def test_pet_permission_only_withdraws_and_never_buys(self):
        self.buy = False
        self.permissions.write_text("manage_pet=1\n")
        self.stock = [stored(1812002, 991), stored(1812001, 992, 60100004)]
        self.assertEqual(
            self.checkout(),
            dict(
                status="partial",
                character_id=42,
                pet_id=PET,
                instance=888,
                withdrawn=2,
                purchased=0,
                spent=0,
                cause="purchase_disabled",
            ),
        )
        self.assertNotIn(CONFIRM, self.clicks)
        self.assertEqual([r["instance"] for r in self.withdrawals], ["991", "992"])

    def test_held_without_prerequisites_not_rebought_and_only_missing_purchased(self):
        self.bag["items"].append(dict(inventory_type=1, slot=10, item_id=1812005))
        self.stock = [stored(1812002, 991)]
        self.offers = [None, self.offers[0], *self.offers[2:4], *self.offers[5:]]
        result = self.checkout()
        self.assertEqual(
            (result["status"], result["withdrawn"], result["purchased"], result["spent"]), ("filled", 1, 6, 8400)
        )
        self.assertEqual(self.withdrawals[0]["item_id"], 1812002)
        self.assertNotIn(1812005, [r["item_id"] for r in self.withdrawals])

    def test_shop_rejects_one_piece_then_delivers_another_without_full_quote(self):
        self.credit = 1300
        self.pages[1] = [self.offers[0], self.offers[2]]
        self.offers = [self.offers[2]]
        result = self.checkout()
        self.assertEqual((result["status"], result["purchased"], result["spent"]), ("partial", 1, 1300))
        self.assertEqual(self.rejected, [1812001])
        self.assertEqual(self.credit, 0)
        self.assertEqual(self.withdrawals[0]["item_id"], 1812003)

    def test_extra_worn_and_duplicate_bag_items_do_not_block_missing_piece(self):
        self.care["equipment"]["14"] = 1802014
        self.bag["items"].extend(
            [
                dict(inventory_type=1, slot=9, item_id=1812000),
                dict(inventory_type=1, slot=10, item_id=1802006),
            ]
        )
        self.stock = [stored(1812001, 991), stored(1812000, 992)]
        self.buy = False
        result = self.checkout()
        self.assertEqual((result["withdrawn"], result["spent"]), (1, 0))
        self.assertEqual([r["item_id"] for r in self.withdrawals], [1812001])
        self.assertEqual(self.stock, [stored(1812000, 992)])

    def test_shop_rejections_at_zero_credit_preserve_delivered_stock(self):
        self.stock = [stored(1812001, 991)]
        self.credit = 0
        result = self.checkout()
        self.assertEqual((result["status"], result["withdrawn"], result["spent"]), ("partial", 1, 0))
        self.assertEqual(self.rejected, [*range(1812002, 1812008), 1802026])
        self.assertEqual(result["cause"], "cashshop_purchase_rejected")
        self.assertEqual(self.phase, "returned")

    def test_no_space_after_withdrawal_returns_existing_piece(self):
        self.bag["capacities"]["1"] = 2
        self.stock = [stored(1812002, 991), stored(1812001, 992)]
        result = self.checkout()
        self.assertEqual((result["withdrawn"], result["purchased"], result["cause"]), (1, 0, "inventory_full"))
        self.assertEqual(self.stock, [stored(1812001, 992)])

    def test_incomplete_or_ambiguous_locker_does_not_trigger_purchase(self):
        self.change = lambda phase, p: p["locker"].update(complete=False)
        self.fails("pet_purchase_rejected")
        self.assertNotIn(CONFIRM, self.clicks)
        self.assertEqual(self.withdrawals, [])

    def test_duplicate_stock_serial_not_taken(self):
        self.stock = [stored(1812001, 991), stored(1812002, 991)]
        self.fails("pet_purchase_rejected")
        self.assertNotIn(CONFIRM, self.clicks)
        self.assertEqual(self.withdrawals, [])

    def test_authorization_withdrawn_in_modal_cancels_and_keeps_deliveries(self):
        self.stock = [stored(1812001, 991)]
        self.change = lambda phase, p: phase == "modal" and self.permissions.write_text("manage_pet=1\n")
        result = self.checkout()
        self.assertEqual((result["status"], result["withdrawn"], result["spent"]), ("partial", 1, 0))
        self.assertNotIn(CONFIRM, self.clicks)
        self.assertEqual(self.phase, "returned")

    def test_pet_disabled_after_payment_leaves_known_item_in_locker(self):
        self.change = lambda phase, p: phase == "paid" and self.permissions.write_text("manage_pet=0\n")
        result = self.checkout()
        self.assertEqual(
            (result["status"], result["withdrawn"], result["purchased"], result["spent"]), ("partial", 0, 1, 2100)
        )
        self.assertEqual(self.clicks.count(CONFIRM), 1)
        self.assertEqual(self.withdrawals, [])

    def test_wrong_debit_never_withdraws_or_replays(self):
        self.change = lambda phase, p: phase == "paid" and p["grid"].update(nx_credit=0)
        self.fails()
        self.assertEqual(self.clicks.count(CONFIRM), 1)
        self.assertEqual(self.withdrawals, [])

    def test_payment_then_late_stock_only_one_confirmation(self):
        self.bag["capacities"]["1"] = 2
        late = True

        def change(phase, page):
            nonlocal late
            if phase == "paid" or (phase == "dismissed" and late):
                page["locker"]["items"].clear()
                if phase == "dismissed":
                    late = False

        self.change = change
        result = self.checkout()
        self.assertEqual((result["purchased"], result["spent"]), (1, 2100))
        self.assertEqual(self.clicks.count(CONFIRM), 1)
        self.assertEqual([r["instance"] for r in self.withdrawals], ["1001"])

    def test_paid_without_stock_never_confirms_or_withdraws_again(self):
        self.change = lambda phase, page: page["locker"]["items"].clear()
        self.fails()
        self.assertEqual(self.clicks.count(CONFIRM), 1)
        self.assertEqual(self.withdrawals, [])

    def test_later_rejected_purchase_preserves_verified_deliveries(self):
        self.warning_for = 1802026
        with patch.object(shop, "_pet_only_warning", return_value=False):
            result = self.checkout()
        self.assertEqual((result["status"], result["purchased"], result["spent"]), ("partial", 7, 9500))
        self.assertEqual(len(self.withdrawals), 7)
        self.assertEqual(self.clicks.count(CONFIRM), 7)
        self.assertEqual(self.phase, "returned")

    def test_wrong_receipt_after_stock_removal_never_retries_or_buys(self):
        self.stock = [stored(1812001, 991)]
        self.change = lambda phase, p: self.withdrawals and p["locker"]["last_withdrawal"].update(instance="992")
        self.fails()
        self.backend.desktop.assert_called_once()
        self.assertNotIn(CONFIRM, self.clicks)

    def test_different_slot_and_unrelated_changes_on_return_still_delivered(self):
        self.buy = False
        self.stock = [stored(1812001, 991)]

        def read(domain, *args):
            result = self.read(domain, *args)
            if self.phase == "returned" and domain == "inventory":
                result["items"][-1]["slot"] = 7
                result["items"][0]["item_id"] = 1000031
            return result

        self.backend.read.side_effect = read
        self.assertEqual(self.checkout()["withdrawn"], 1)
        self.assertEqual(self.phase, "returned")
        self.assertEqual(len(self.withdrawals), 1)

    def test_returned_piece_already_worn_counts_as_delivered(self):
        self.buy = False
        self.stock = [stored(1812001, 991)]

        def read(domain, *args):
            result = self.read(domain, *args)
            if self.phase == "returned":
                if domain == "inventory":
                    result["items"].pop()
                else:
                    result["pet_care"]["equipment"]["27"] = 1812001
            return result

        self.backend.read.side_effect = read
        self.assertEqual(self.checkout()["withdrawn"], 1)

    def test_missing_delivery_on_return_is_unconfirmed(self):
        self.buy = False
        self.stock = [stored(1812001, 991)]

        def read(domain, *args):
            result = self.read(domain, *args)
            if self.phase == "returned" and domain == "inventory":
                result["items"].pop()
            return result

        self.backend.read.side_effect = read
        self.fails()
        self.assertEqual(len(self.withdrawals), 1)

    def test_take_mixed_stock_first_then_buy_only_missing_with_unrelated_rows_unchanged(self):
        untouched = [stored(5000041, 802), stored(1812000, 803), stored(1812001, 804)]
        self.stock = [untouched[0], stored(1812001, 991), untouched[1], stored(1812002, 992), untouched[2]]
        self.targets = [(1, 634, 544), (2, 669, 544)] + [(3, 704, 544)] * 6
        result = self.checkout()
        self.assertEqual(
            (result["status"], result["withdrawn"], result["purchased"], result["spent"]), ("filled", 2, 6, 7600)
        )
        self.assertEqual([r["instance"] for r in self.withdrawals[:2]], ["991", "992"])
        self.assertEqual(self.stock, untouched)
        self.assertEqual(self.clicks.count(CONFIRM), 6)

    def test_second_row_target_only(self):
        self.buy = False
        self.stock = [stored(5050001, i) for i in range(1, 7)] + [stored(1812001, 991)]
        self.targets = [(6, 599, 579)]
        self.assertEqual(self.checkout()["withdrawn"], 1)
        self.assertEqual(self.withdrawals[0]["instance"], "991")
        self.assertEqual(len(self.stock), 6)

    def test_locker_reordered_before_and_after_taking_tracks_actual_instance(self):
        self.stock = [stored(1812001, 991), stored(5050001, 11), stored(5050001, 12)]
        order = pet_purchase._Checkout(pet_offers._Browser(self.backend), 3, fill=True)
        order.verify_initial()
        self.stock.reverse()
        self.targets = [(2, 669, 544)]

        def take(actions):
            self.withdraw(actions)
            self.stock.reverse()

        self.backend.desktop.side_effect = take
        self.assertEqual(order.withdraw_one(0)["instance"], "991")
        self.assertEqual(self.stock, [stored(5050001, 11), stored(5050001, 12)])

    def test_out_of_view_stock_never_rebought_or_taken_blindly(self):
        self.stock = [stored(5050001, i) for i in range(1, 13)] + [stored(1812001, 991)]
        result = self.checkout()
        self.assertEqual((result["status"], result["cause"]), ("partial", "locker_not_visible"))
        self.assertNotIn(CONFIRM, self.clicks)
        self.assertEqual(self.withdrawals, [])

    def test_arrival_already_observed_accounts_for_the_same_instance(self):
        self.stock = [stored(1812001, 991)]
        order = pet_purchase._Checkout(pet_offers._Browser(self.backend), 3, fill=True)
        order.verify_initial()
        self.stock.clear()
        self.withdrawals.append(dict(item_id=1812001, instance="991", sn=0, slot=1))
        self.assertEqual(order.withdraw_one(0), self.withdrawals[0])
        self.assertEqual(order.browser.locker["items"], [])

    def test_withdrawal_accepted_before_receipt_waits_for_delivery(self):
        self.buy = False
        self.stock = [stored(1812001, 991)]
        delayed = []

        def accept(actions):
            delayed.append(self.observe(self.backend))
            self.withdraw(actions)
            delayed.append(self.observe(self.backend))
            delayed[-1]["locker"]["last_withdrawal"] = None

        self.backend.desktop.side_effect = accept
        shop._observe.side_effect = lambda backend: delayed.pop(0) if delayed else self.observe(backend)
        self.assertEqual(self.checkout()["withdrawn"], 1)
        self.backend.desktop.assert_called_once()
        self.assertEqual(self.withdrawals[0]["instance"], "991")

    def test_accepted_withdrawal_without_effect_stays_unconfirmed(self):
        self.stock = [stored(1812001, 991)]
        self.backend.desktop.side_effect = None
        self.fails()
        self.backend.desktop.assert_called_once()
        self.assertNotIn(CONFIRM, self.clicks)
