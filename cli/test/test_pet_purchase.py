"""整套首购的离线回放。只替换原生观察、点击和桌面边界。"""

from copy import deepcopy
import os
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import cashshop as shop, pet_purchase
from beidou_pilot.errors import ClientError
from test.test_cashshop import duplicate_notice, item, modal, notice, state

PET = 5000020
BUY, CONFIRM, EXIT = (613, 219), (677, 430), (956, 629)
CANCEL, DECLINE, DISMISS = (727, 430), (735, 397), (735, 397)


class PetShopCase(unittest.TestCase):
    offers = [
        (PET, 60000033, 5100),
        (1812000, 60100000, 2400),
        (1812001, 60100004, 2100),
        (1812002, 60100036, 1300),
        (1812003, 60100038, 1300),
        (1812004, 60100041, 1100),
        (1812005, 60100042, 1300),
        (1812006, 60100040, 1300),
        (1812007, 60100064, 1100),
        (1802026, 60100035, 1500),
    ]
    # 现金和装备使用独立编号；保留原装备槽 2、现金槽 1，不能按清单序号推算取出槽。
    slots = [2, 1, 3, 4, 5, 6, 7, 8, 9, 10]
    total = 18500

    def setUp(self):
        self.enterContext(patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="dev", BEIDOU_CONTROL_LEASE_CHARACTER_ID="42"))
        self.backend = Mock()
        self.backend.runtime.character_id = 42
        self.backend.runtime.run_id = "run"
        self.bridge = Mock()
        self.bridge.snapshot.side_effect = self.snapshot
        self.bridge.cashshop_open.side_effect = lambda: self.advance("page")
        self.backend.read.side_effect = self.read
        self.enterContext(patch.object(shop, "_bridge", return_value=self.bridge))
        self.enterContext(patch.object(shop, "_observe", side_effect=self.observe))
        self.enterContext(patch.object(shop, "_click", side_effect=self.click))
        self.enterContext(patch.object(shop, "_select_subcategory", side_effect=AssertionError("禁止扫描")))
        self.enterContext(patch.object(shop.time, "sleep"))
        self.enterContext(patch.object(shop.time, "monotonic", side_effect=range(100000)))
        self.phase = "before"
        self.clicks = []
        self.stored_pet = {"item_id": PET, "sn": 60000033, "instance": "123", "quantity": 1}
        self.actor = {"character_id": 42, "action_idle": True}
        self.bag = dict(
            checksums_valid=True,
            capacities={"1": 10, "5": 2},
            items=[dict(inventory_type=1, slot=2, item_id=1000000), dict(inventory_type=5, slot=1, item_id=5240000)],
            equipped=[dict(inventory_type=1, slot=-1, item_id=1000001)],
        )
        self.care = {
            "character_id": 42,
            "inventory_complete": True,
            "pets": [],
            "active_count": 0,
            "equipment": {},
        }
        self.change = lambda phase, page: None
        self.warning_for = None
        self.returned_instance = "123"
        self.manifest = "".join(f"{i}:{sn}:0;" for i, sn, _ in self.offers)
        self.quoted = "".join(f"{i}:{sn}:{p};" for i, sn, p in self.offers)
        self.pages = [[self.offers[0], (PET, 60000099, 300)], self.offers[1:]]
        self.sub = self.page = 0
        self.credit = self.total
        self.withdrawals = []
        self.instances = ["123", *map(str, range(123, 132))]
        self.backend.desktop.side_effect = self.withdraw
        self.enterContext(patch.object(shop.win32_input, "cashshop_key", side_effect=self.next_page))

    def checkout(self):
        return pet_purchase.checkout_set(self.backend, manifest=self.manifest)

    def advance(self, phase):
        self.phase = phase

    def snapshot(self):
        field = self.phase in ("before", "returned")
        return dict(
            ready=field,
            instance_id="gui",
            run_id="run",
            pid=7,
            map_id=10000,
            scene_generation={"before": 2, "returned": 5}.get(self.phase, 3),
            character={"id": 42} if field else None,
            command={"status": "idle"},
            held_keys=[],
        )

    def read(self, domain, *_):
        returned = self.phase == "returned"
        data = dict(
            instance_id="gui",
            client={"run_id": "run"},
            scene_generation=5 if returned else 2,
            native_values_valid=True,
            unavailable=[],
        )
        care = deepcopy(self.care)
        care["generation"] = 6 if returned else 3
        bag = deepcopy(self.bag)
        if returned and self.withdrawals:
            bag["items"].extend(
                dict(inventory_type=5 if row["item_id"] == PET else 1, slot=row["slot"], item_id=row["item_id"])
                for row in self.withdrawals
            )
            if self.withdrawals[0]["item_id"] == PET:
                care["pets"].append(
                    dict(item_id=PET, slot=self.withdrawals[0]["slot"], instance=self.returned_instance)
                )
        return {**data, **{"character": dict(self.actor, pet_care=care), "inventory": bag}[domain]}

    def observe(self, backend):
        if self.phase in ("before", "returned"):
            return state(grid=False)
        code, sn, price = self.pages[self.sub][self.page]
        offer = dict(item_id=code, sn=sn, price=price)
        paid = self.phase in ("paid", "dismissed")
        items = []
        if paid:
            items.append(dict(item_id=code, sn=sn, instance=self.instances[len(self.withdrawals)], quantity=1))
        report = state(
            category=6,
            subcategory=self.sub,
            page=self.page,
            items=[item(**offer)] + [None] * 9,
            nx_credit=self.credit - price if paid else self.credit,
            modal=modal(**offer) if self.phase == "modal" else None,
            notice=duplicate_notice() if self.phase == "duplicate" else notice() if self.phase == "paid" else None,
        )
        report.update(
            instance_id="gui",
            client={"run_id": "run"},
            scene_generation=3,
            game_geometry=dict(x=323, y=119, width=1280, height=720),
            locker=dict(character_id=42, generation=4, complete=True, items=items, last_withdrawal=None),
        )
        if self.withdrawals:
            report["locker"]["last_withdrawal"] = self.withdrawals[-1].copy()
        self.change(self.phase, report)
        return report

    def next_page(self, backend, key):
        self.assertEqual(key, shop.VK_PAGE_DOWN)
        self.page = (self.page + 1) % len(self.pages[self.sub])

    def click(self, backend, x, y):
        if (x, y) in ((530, 141), (577, 141)):
            self.sub, self.page = int(x == 577), 0
            return
        if (x, y) == BUY:
            self.assertEqual(self.pages[self.sub][self.page], self.offers[len(self.withdrawals)])
        self.clicks.append((x, y))
        if (x, y) == EXIT:
            self.advance("returned")
            return
        expected, destination = {
            "page": (BUY, "duplicate" if self.pages[self.sub][self.page][0] == self.warning_for else "modal"),
            "modal": (CONFIRM, "paid"),
            "duplicate": (DECLINE, "cancelled"),
            "paid": (DISMISS, "dismissed"),
        }[self.phase]
        if (x, y) == CANCEL and self.phase == "modal":
            self.advance("cancelled")
            return
        self.assertEqual((x, y), expected)
        self.advance(destination)

    def withdraw(self, actions):
        self.assertEqual(self.phase, "dismissed")
        self.assertEqual(actions, [{"action": "double-click", "x": 599, "y": 544}])
        i = len(self.withdrawals)
        code, sn, price = self.pages[self.sub][self.page]
        self.credit -= price
        self.withdrawals.append(dict(item_id=code, sn=sn, instance=self.instances[i], slot=self.slots[i]))
        self.advance("page")

    def fails(self, code="pet_purchase_unconfirmed"):
        with self.assertRaises(ClientError) as error:
            self.checkout()
        self.assertEqual(error.exception.code, code, error.exception.details)


class PetSet(PetShopCase):
    def test_pet_accessory_warning_still_requires_standard_confirmation(self):
        self.warning_for = self.offers[-1][0]
        original = shop._click_notice_control

        def notice_click(backend, page, code):
            if self.phase == "duplicate" and code == 6:
                self.advance("modal")
                return
            original(backend, page, code)

        with (
            patch.object(shop, "_pet_only_warning", side_effect=[False, True, True]),
            patch.object(shop, "_click_notice_control", side_effect=notice_click),
        ):
            self.assertEqual(self.checkout()["status"], "delivered_set")
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])

    def test_accessory_unknown_notice_does_not_confirm(self):
        self.warning_for = self.offers[-1][0]
        with patch.object(shop, "_pet_only_warning", return_value=False):
            self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 9 + [BUY, DECLINE, EXIT])

    def test_stale_modal_snapshot_recovers_without_replaying_input(self):
        stale = {"before", "page", "modal", "dismissed"}

        def snapshot():
            if self.phase in stale:
                stale.remove(self.phase)
                raise ClientError("stale_bridge_state", "过期")
            return self.snapshot()

        self.bridge.snapshot.side_effect = snapshot
        self.change = lambda phase, p: p.update(
            seq=shop._observe.call_count, read_seconds=shop._observe.call_count / 100
        )
        self.assertEqual(self.checkout()["status"], "delivered_set")
        self.assertFalse(stale)
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])
        self.assertEqual(len(self.withdrawals), 10)

    def test_delayed_native_shop_reads_do_not_reopen_or_rebuy(self):
        delayed = {"before", "page", "modal"}

        def observe(backend):
            if self.phase in delayed:
                delayed.remove(self.phase)
                raise ClientError("native_observation_not_ready", "未采样")
            return self.observe(backend)

        shop._observe.side_effect = observe
        self.assertEqual(self.checkout()["status"], "delivered_set")
        self.bridge.cashshop_open.assert_called_once_with()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])

    def test_grid_precedes_first_shop_scene(self):
        early = True

        def first_frame(phase, page):
            nonlocal early
            if phase == "page" and early:
                page["scene_generation"] = 2
                early = False

        self.change = first_frame
        self.assertEqual(self.checkout()["status"], "delivered_set")
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])
        self.bridge.cashshop_open.assert_called_once_with()

    def test_changed_modal_during_stale_wait_never_confirmed(self):
        def snapshot():
            if self.phase == "modal":
                self.bridge.snapshot.side_effect = self.snapshot
                self.change = lambda phase, p: p["modal"]["items"][0].update(price_candidate=1)
                raise ClientError("stale_bridge_state", "过期")
            return self.snapshot()

        self.bridge.snapshot.side_effect = snapshot
        self.fails()
        self.assertEqual(self.clicks, [BUY])
        self.backend.desktop.assert_not_called()

    def test_reject_before_open(self):
        for data, change in (
            (self.care, {"inventory_complete": False}),
            (self.care, {"active_count": 1}),
            (self.bag, {"equipped": [dict(inventory_type=1, slot=-121, item_id=1812002)]}),
            (self.bag, {"items": [dict(inventory_type=5, slot=1, item_id=5001000)]}),
        ):
            with self.subTest(change=change), patch.dict(data, change):
                self.fails("pet_purchase_rejected")
        with patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="unknown"):
            self.fails()
        with patch.dict(os.environ, BEIDOU_CONTROL_LEASE_CHARACTER_ID="43"):
            self.fails()
        self.bridge.cashshop_open.assert_not_called()

    def test_incomplete_locker_never_means_empty(self):
        self.change = lambda phase, p: p["locker"].update(complete=False)
        self.fails("pet_purchase_rejected")
        self.assertEqual(self.clicks, [EXIT])

    def test_duplicate_declined(self):
        self.warning_for = PET
        self.fails("pet_purchase_rejected")
        self.assertEqual(self.clicks, [BUY, DECLINE, EXIT])

    def test_changed_modal_rejected(self):
        self.change = lambda phase, p: phase == "modal" and p["modal"]["items"][0].update(price_candidate=10)
        self.fails("pet_purchase_rejected")
        self.assertEqual(self.clicks, [BUY, CANCEL, EXIT])

    def test_balance_changed_during_dialog_never_confirms(self):
        self.change = lambda phase, p: phase == "modal" and p["grid"].update(nx_credit=5200)
        self.fails()
        self.assertEqual(self.clicks, [BUY])

    def test_actor_changed_during_dialog_never_confirms(self):
        self.change = lambda phase, p: phase == "modal" and p["locker"].update(character_id=88)
        self.fails()
        self.assertEqual(self.clicks, [BUY])

    def test_grid_quote_changed_during_dialog_never_confirms(self):
        self.change = lambda phase, p: phase == "modal" and p["grid"]["items"][0].update(price_candidate=1)
        self.fails()
        self.assertEqual(self.clicks, [BUY])

    def test_lost_confirm_response_not_replayed(self):
        def lose_response(*args):
            self.click(*args)
            if self.phase == "paid":
                raise ClientError(code, "确认输入已发出，回执丢失")

        shop._click.side_effect = lose_response
        for code in ("timeout", "stale_bridge_state"):
            with self.subTest(code=code):
                self.phase, self.clicks = "before", []
                self.fails()
                self.assertEqual(self.clicks, [BUY, CONFIRM])
                self.backend.desktop.assert_not_called()

    def test_replaced_serial_stops_withdrawal(self):
        self.change = lambda phase, p: phase == "dismissed" and p["locker"]["items"][0].update(instance="999")
        self.fails()
        self.backend.desktop.assert_not_called()

    def test_late_notice_button_is_clicked_only_once_ready(self):
        samples = 0

        def change(phase, page):
            nonlocal samples
            if phase == "paid" and len(self.withdrawals) == 2:
                samples += 1
                buttons = page["notice"]["window"]["buttons"]
                if samples <= 2:
                    buttons.clear()
                elif samples == 3:
                    buttons[0]["enabled"] = False
                elif samples == 4:
                    page["notice"]["window"]["game_rect"] = None

        self.change = change
        with patch.object(shop.time, "monotonic", side_effect=(i / 100 for i in range(100000))):
            self.assertEqual(self.checkout()["status"], "delivered_set")
        self.assertGreaterEqual(samples, 5)
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])
        self.assertEqual(self.backend.desktop.call_count, 10)

    def test_disabled_notice_never_clicked_or_withdrawn(self):
        def change(phase, page):
            if phase == "paid":
                page["notice"]["window"]["buttons"][0]["enabled"] = False

        self.change = change
        with self.assertRaises(ClientError) as error:
            self.checkout()
        self.assertEqual(error.exception.details["cause"], "cashshop_notice_not_dismissed")
        self.assertEqual(self.clicks, [BUY, CONFIRM])
        self.backend.desktop.assert_not_called()

    def test_replaced_notice_never_clicked(self):
        first = True

        def change(phase, page):
            nonlocal first
            if phase == "paid":
                if not first:
                    page["notice"]["address"] = "replacement"
                first = False

        self.change = change
        self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM])
        self.backend.desktop.assert_not_called()

    def test_stuck_notice_never_reclicked_or_withdrawn(self):
        def stick(phase, page):
            if phase == "dismissed":
                page.update(notice_count=1, notice=notice())

        self.change = stick
        with self.assertRaises(ClientError) as error:
            self.checkout()
        self.assertEqual(error.exception.details["cause"], "cashshop_notice_not_dismissed")
        self.assertEqual(error.exception.details["workflow"]["attempts"], 1)
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS])
        self.backend.desktop.assert_not_called()

    def test_missing_samples_after_payment_do_not_hide_a_notice(self):
        samples = 0

        def change(phase, page):
            nonlocal samples
            if phase == "paid" and not self.withdrawals:
                samples += 1
                if samples in (2, 3):
                    raise ClientError("native_observation_busy", "繁忙")

        self.change = change
        self.assertEqual(self.checkout()["status"], "delivered_set")
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])
        self.assertEqual(self.backend.desktop.call_count, 10)

    def test_changed_locker_on_first_closed_frame_blocks_withdrawal(self):
        def change(phase, page):
            if phase == "dismissed":
                page["locker"]["character_id"] = 88
                self.change = lambda phase, page: None

        self.change = change
        self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS])
        self.backend.desktop.assert_not_called()

    def test_notice_arriving_after_optional_wait_is_checked_before_withdrawal(self):
        clock = 0.0

        def change(phase, page):
            nonlocal clock
            if phase == "paid" and not self.withdrawals and clock < 4:
                page.update(notice=None, notice_count=0)
                clock += 2

        self.change = change
        with patch.object(shop.time, "monotonic", side_effect=lambda: clock):
            self.assertEqual(self.checkout()["status"], "delivered_set")
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])
        self.assertEqual(self.backend.desktop.call_count, 10)

    def test_unknown_payment_notice_never_clicked(self):
        self.change = lambda phase, page: phase == "paid" and page.update(notice=duplicate_notice())
        self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM])
        self.backend.desktop.assert_not_called()

    def test_layout_shift_stops_withdrawal(self):
        self.change = lambda phase, p: phase == "dismissed" and p["layout"]["tabs"].update(left=511)
        self.fails()
        self.backend.desktop.assert_not_called()

    def test_wrong_generation_after_withdrawal_not_replayed(self):
        self.change = lambda phase, page: self.withdrawals and page["locker"].update(generation=8)
        self.fails()
        self.backend.desktop.assert_called_once()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS])

    def test_late_empty_locker_and_receipt_only_observed(self):
        delayed = []

        def withdraw(actions):
            if not self.withdrawals:
                delayed.append(self.observe(self.backend))
                delayed.append(dict(delayed[0], locker=dict(delayed[0]["locker"], items=[])))
            self.withdraw(actions)

        self.backend.desktop.side_effect = withdraw
        shop._observe.side_effect = lambda backend: delayed.pop(0) if delayed else self.observe(backend)
        with patch.object(shop.time, "monotonic", side_effect=(i / 100 for i in range(100000))):
            result = self.checkout()
        self.assertEqual(result["status"], "delivered_set")
        self.assertEqual(result["credit_after"], 0)
        self.assertEqual(self.backend.desktop.call_count, 10)
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])

    def test_missing_receipt_reports_the_single_unconfirmed_input(self):
        self.change = lambda phase, page: self.withdrawals and page["locker"].update(last_withdrawal=None)
        with self.assertRaises(ClientError) as error:
            self.checkout()
        self.assertEqual(error.exception.code, "pet_purchase_unconfirmed")
        self.assertEqual(
            error.exception.details["workflow"], {"step": "pet_withdraw", "attempts": 1, "reason": "withdrawal_unknown"}
        )
        self.backend.desktop.assert_called_once()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS])

    def test_native_observation_lag_after_withdrawal_does_not_repeat_it(self):
        lag = 2

        def observe(backend):
            nonlocal lag
            if self.withdrawals and lag:
                lag -= 1
                raise ClientError("native_observation_not_ready", "未采样")
            return self.observe(backend)

        shop._observe.side_effect = observe
        self.assertEqual(self.checkout()["status"], "delivered_set")
        self.assertEqual(lag, 0)
        self.assertEqual(self.backend.desktop.call_count, 10)

    def test_unbound_shop_scene_never_selects_or_buys(self):
        self.change = lambda phase, page: page.update(scene_generation=2)
        with self.assertRaises(ClientError) as error:
            self.checkout()
        self.assertEqual(error.exception.code, "pet_purchase_unconfirmed")
        self.assertEqual(
            error.exception.details["workflow"], {"step": "pet_shop_scene", "attempts": 0, "reason": "shop_not_ready"}
        )
        self.bridge.cashshop_open.assert_called_once()
        shop._click.assert_not_called()
        self.backend.desktop.assert_not_called()

    def test_item_still_in_locker_not_replayed(self):
        self.change = lambda phase, page: self.withdrawals and page["locker"].update(items=[self.stored_pet])
        self.fails()
        self.backend.desktop.assert_called_once()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS])

    def test_exact_budget_one_visit_full_quote_and_ten_deliveries(self):
        result = self.checkout()
        self.assertEqual(result["status"], "delivered_set")
        self.assertEqual(result["character_id"], 42)
        self.assertEqual(result["manifest"], self.quoted)
        self.assertEqual((result["credit"], result["credit_after"]), (self.total, 0))
        self.assertEqual(len(result["items"]), 10)
        credit = self.total
        for i, (code, sn, price) in enumerate(self.offers):
            credit -= price
            self.assertEqual(
                result["items"][i],
                dict(
                    item_id=code,
                    sn=sn,
                    price=price,
                    instance=self.instances[i],
                    slot=self.slots[i],
                    credit_after=credit,
                ),
            )
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])
        self.bridge.cashshop_open.assert_called_once_with()
        self.assertEqual(self.backend.desktop.call_count, 10)

    def test_insufficient_credit_then_requote_after_claim(self):
        self.credit -= 1
        result = self.checkout()
        self.assertEqual(
            result, dict(status="insufficient_credit", character_id=42, manifest=self.quoted, credit=self.total - 1)
        )
        self.assertEqual(self.clicks, [EXIT])
        self.backend.desktop.assert_not_called()
        self.phase = "before"
        self.credit += 1000
        self.manifest = result["manifest"]
        self.assertEqual(self.checkout()["credit_after"], 999)
        self.assertEqual(self.clicks, [EXIT] + [BUY, CONFIRM, DISMISS] * 10 + [EXIT])

    def test_rejects_invalid_manifest_and_unusable_capacity_before_open(self):
        original = self.manifest
        for self.manifest in (
            original[:-1],
            original.split(";", 1)[1],
            original.replace("1812002", "1812003"),
            original.replace("60100000", "60100004"),
            original.replace("1802026", "1812008"),
            original.replace(":0;", ":1;", 1),
            original.replace("5000020", "5000028"),
            original.replace("60000033", "60100033"),
        ):
            self.fails("pet_purchase_rejected")
        self.manifest = original
        for target, change in (
            (self.bag["capacities"], {"1": 9}),
            (self.bag["capacities"], {"5": 1}),
            (self.care, {"equipment": {"23": 1812000}}),
            (self.care, {"equipment": None}),
            (self.care, {"pets": [{"item_id": PET}]}),
        ):
            with patch.dict(target, change):
                self.fails("pet_purchase_rejected")
        self.bridge.cashshop_open.assert_not_called()

    def test_stored_pet_never_purchases(self):
        self.change = lambda phase, page: page["locker"].update(items=[self.stored_pet])
        self.assertEqual(self.checkout(), dict(status="stored_in_locker", character_id=42))
        self.assertEqual(self.clicks, [EXIT])

    def test_non_pet_locker_never_purchases(self):
        self.change = lambda phase, page: page["locker"].update(items=[dict(self.stored_pet, item_id=1812000)])
        self.fails("pet_purchase_rejected")
        self.assertEqual(self.clicks, [EXIT])

    def test_backpack_capacity_beyond_visible_slots_does_not_count(self):
        self.bag["capacities"]["1"] = 32
        self.bag["items"] += [dict(inventory_type=1, slot=i, item_id=1000000) for i in range(3, 18)]
        self.fails("pet_purchase_rejected")
        self.bridge.cashshop_open.assert_not_called()

    def test_after_claim_rejects_shifted_prices_even_with_same_total(self):
        self.manifest = self.quoted.replace(":2400;", ":2401;").replace(":1500;", ":1499;")
        self.fails("pet_purchase_rejected")
        self.assertEqual(self.clicks, [EXIT])

    def test_missing_last_offer_blocks_first_purchase(self):
        self.pages[1].pop()
        self.fails("pet_purchase_rejected")
        self.assertEqual(self.clicks, [EXIT])

    def test_second_modal_price_change_keeps_first_order_unconfirmed(self):
        def change(phase, page):
            if self.withdrawals and phase == "modal":
                page["modal"]["items"][0].update(price_candidate=1)

        self.change = change
        self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS, BUY, CANCEL, EXIT])
        self.backend.desktop.assert_called_once()

    def test_second_wrong_debit_never_withdraws_or_replays(self):
        def change(phase, page):
            if self.withdrawals and phase == "paid":
                page["grid"]["nx_credit"] -= 1

        self.change = change
        self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS, BUY, CONFIRM])
        self.backend.desktop.assert_called_once()

    def test_wrong_withdrawal_or_reused_slot_stops_before_next_item(self):
        for change in (
            None,
            dict(instance="333"),
            dict(slot=1),
            dict(slot=2),
            dict(sn=60100000),
            dict(item_id=1812000),
        ):
            with self.subTest(change=change):
                self.phase, self.sub, self.page = "before", 0, 0
                self.credit, self.clicks, self.withdrawals = self.total, [], []

                def mutate(phase, page):
                    if len(self.withdrawals) == 3:
                        if change is None:
                            page["locker"].pop("last_withdrawal")
                        else:
                            page["locker"]["last_withdrawal"].update(change)

                self.change = mutate
                self.fails()
                self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 3)
                self.assertEqual(len(self.withdrawals), 3)

    def test_pet_instance_outside_handoff_range_never_buys_equipment(self):
        self.instances[0] = "4294967296"
        self.fails()
        self.assertEqual(len(self.withdrawals), 1)

    def test_repeated_equipment_instance_never_continues(self):
        self.instances[2] = self.instances[1]
        self.fails()
        self.assertEqual(len(self.withdrawals), 3)

    def test_previous_withdrawal_invalidated_during_next_payment(self):
        def change(phase, page):
            if self.withdrawals and phase == "paid":
                page["locker"]["last_withdrawal"] = None

        self.change = change
        self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS, BUY, CONFIRM])
        self.backend.desktop.assert_called_once()

    def test_other_cash_pet_instance_on_return_is_not_delivered(self):
        self.returned_instance = "444"
        self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])

    def test_transient_inventory_read_on_return_does_not_repeat_checkout(self):
        missing = True

        def read(domain, *args):
            nonlocal missing
            if self.phase == "returned" and domain == "inventory" and missing:
                missing = False
                raise ClientError("backend_failed", "读取失败") from ClientError("native_observation_busy", "繁忙")
            return self.read(domain, *args)

        self.backend.read.side_effect = read
        self.assertEqual(self.checkout()["status"], "delivered_set")
        self.assertFalse(missing)
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])
        self.assertEqual(self.backend.desktop.call_count, 10)

    def test_missing_return_observations_never_imply_delivery(self):
        def read(domain, *args):
            if self.phase == "returned":
                raise ClientError("backend_failed", "读取失败") from ClientError("native_observation_busy", "繁忙")
            return self.read(domain, *args)

        self.backend.read.side_effect = read
        with self.assertRaises(ClientError) as error:
            self.checkout()
        self.assertEqual(error.exception.code, "pet_purchase_unconfirmed")
        self.assertEqual(error.exception.details["cause"], "delivery_unknown")
        self.assertEqual(error.exception.details["workflow"]["attempts"], 0)
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])
        self.assertEqual(self.backend.desktop.call_count, 10)

    def test_equipment_slot_swap_on_return_is_not_delivered(self):
        def read(domain, *args):
            data = self.read(domain, *args)
            if self.phase == "returned" and domain == "inventory":
                first, last = data["items"][3], data["items"][-1]
                first["slot"], last["slot"] = last["slot"], first["slot"]
            return data

        self.backend.read.side_effect = read
        self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])

    def test_original_equipment_changed_on_return_is_not_delivered(self):
        def change(phase, page):
            if len(self.withdrawals) == 10:
                self.bag["equipped"][0]["item_id"] = 1000002

        self.change = change
        self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS] * 10 + [EXIT])
