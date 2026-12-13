"""受控商城单件交付的离线回放。只替换原生观察、点击和桌面边界。"""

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


class PetPurchase(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="dev", BEIDOU_CONTROL_LEASE_CHARACTER_ID="42"))
        self.backend = Mock()
        self.backend.runtime.character_id = 42
        self.backend.runtime.run_id = "run"
        self.bridge = Mock()
        self.bridge.snapshot.side_effect = self.snapshot
        self.bridge.cashshop_open.side_effect = lambda: self.advance("page")
        self.backend.read.side_effect = self.read
        self.backend.desktop.side_effect = lambda actions: self.advance("withdrawn")
        self.enterContext(patch.object(shop, "_bridge", return_value=self.bridge))
        self.enterContext(patch.object(shop, "_observe", side_effect=self.observe))
        self.enterContext(patch.object(shop, "_click", side_effect=self.click))
        self.enterContext(patch.object(shop, "_select_subcategory", side_effect=AssertionError("禁止扫描")))
        self.enterContext(patch.object(shop.time, "sleep"))
        self.enterContext(patch.object(shop.time, "monotonic", side_effect=range(100000)))
        self.phase = "before"
        self.clicks = []
        self.request = dict(item_id=PET, pet_id=PET, sn=60000033, credit=5100, price=5100)
        self.new = {"item_id": PET, "sn": 60000033, "instance": "123", "quantity": 1}
        self.actor = {"character_id": 42, "action_idle": True}
        self.bag = {"checksums_valid": True, "items": [], "equipped": [], "capacities": {"1": 9, "5": 1}}
        self.care = {
            "character_id": 42,
            "inventory_complete": True,
            "pets": [],
            "active_count": 0,
            "login_equipment": {},
        }
        self.change = lambda phase, page: None
        self.duplicate = False
        self.new_slot = 1
        self.returned_instance = "123"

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
        if returned:
            code = self.new["item_id"]
            bag["items"].append(dict(item_id=code, inventory_type=5 if code == PET else 1, slot=self.new_slot))
            if code == PET:
                care["pets"].append(dict(item_id=PET, slot=self.new_slot, instance=self.returned_instance))
        return {**data, **{"character": dict(self.actor, pet_care=care), "inventory": bag}[domain]}

    def observe(self, backend):
        if self.phase in ("before", "returned"):
            return state(grid=False)
        offer = dict(sn=self.new["sn"], item_id=self.new["item_id"], price=5100)
        page = state(
            category=6,
            subcategory=0 if self.new["item_id"] == PET else 1,
            items=[item(**offer)] + [None] * 9,
            nx_credit=0 if self.phase in ("paid", "dismissed", "withdrawn") else 5100,
            modal=modal(**offer) if self.phase == "modal" else None,
            notice=duplicate_notice() if self.phase == "duplicate" else notice() if self.phase == "paid" else None,
        )
        page.update(
            instance_id="gui",
            client={"run_id": "run"},
            scene_generation=3,
            game_geometry=dict(x=323, y=119, width=1280, height=720),
            locker=dict(
                character_id=42,
                generation=4,
                complete=True,
                items=[self.new.copy()] if self.phase in ("paid", "dismissed") else [],
            ),
        )
        self.change(self.phase, page)
        return page

    def click(self, backend, x, y):
        self.clicks.append((x, y))
        if (x, y) == EXIT:
            self.advance("returned")
            return
        expected, destination = {
            "page": (BUY, "duplicate" if self.duplicate else "modal"),
            "modal": (CONFIRM, "paid"),
            "duplicate": (DECLINE, "cancelled"),
            "paid": (DISMISS, "dismissed"),
        }[self.phase]
        if (x, y) == CANCEL and self.phase == "modal":
            self.advance("cancelled")
            return
        self.assertEqual((x, y), expected)
        self.advance(destination)

    def checkout(self):
        return pet_purchase.checkout(self.backend, **self.request)

    def fails(self, code="pet_purchase_unconfirmed"):
        with self.assertRaises(ClientError) as error:
            self.checkout()
        self.assertEqual(error.exception.code, code, error.exception.details)

    def equipment(self):
        self.request.update(item_id=1812000, sn=60100011)
        self.new.update(item_id=1812000, sn=60100011)
        self.bag["items"] = [dict(inventory_type=5, slot=1, item_id=PET)]
        self.care["pets"] = [dict(slot=1, item_id=PET, instance="333")]

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_pet_one_purchase_exact_debit_unique_withdrawal_and_instance(self):
        self.assertEqual(
            self.checkout(),
            dict(
                status="delivered",
                character_id=42,
                item_id=PET,
                sn=60000033,
                price=5100,
                credit_after=0,
                instance="123",
                slot=1,
            ),
        )
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS, EXIT])
        self.bridge.cashshop_open.assert_called_once_with()
        self.backend.desktop.assert_called_once_with(
            [{"action": "double-click", "x": 599, "y": 544}, {"action": "wait", "seconds": 0.5}]
        )

    def test_gear_reuses_one_original_pet_and_requires_new_slot(self):
        self.equipment()
        self.bag["items"].append(dict(inventory_type=1, slot=1, item_id=1802014))
        self.new_slot = 2
        self.assertEqual(self.checkout()["slot"], 2)
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS, EXIT])

    def test_pet_accessory_warning_still_requires_standard_confirmation(self):
        self.equipment()
        self.request["item_id"] = self.new["item_id"] = 1802020
        self.duplicate = True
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
            self.assertEqual(self.checkout()["status"], "delivered")
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS, EXIT])

    def test_accessory_unknown_notice_does_not_confirm(self):
        self.equipment()
        self.request["item_id"] = self.new["item_id"] = 1802053
        self.duplicate = True
        with patch.object(shop, "_pet_only_warning", return_value=False):
            self.fails("pet_purchase_rejected")
        self.assertEqual(self.clicks, [BUY, DECLINE, EXIT])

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
        self.assertEqual(self.checkout()["status"], "delivered")
        self.assertFalse(stale)
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS, EXIT])
        self.backend.desktop.assert_called_once()

    def test_delayed_native_shop_reads_do_not_reopen_or_rebuy(self):
        delayed = {"before", "page", "modal"}

        def observe(backend):
            if self.phase in delayed:
                delayed.remove(self.phase)
                raise ClientError("native_observation_not_ready", "未采样")
            return self.observe(backend)

        shop._observe.side_effect = observe
        self.assertEqual(self.checkout()["status"], "delivered")
        self.bridge.cashshop_open.assert_called_once_with()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS, EXIT])

    def test_grid_precedes_first_shop_scene(self):
        early = True

        def first_frame(phase, page):
            nonlocal early
            if phase == "page" and early:
                page["scene_generation"] = 2
                early = False

        self.change = first_frame
        self.assertEqual(self.checkout()["status"], "delivered")
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS, EXIT])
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

    def test_stale_from_input_is_not_a_read_retry(self):
        def fail_confirm(*args):
            self.click(*args)
            if self.phase == "paid":
                raise ClientError("stale_bridge_state", "过期")

        shop._click.side_effect = fail_confirm
        self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM])
        self.backend.desktop.assert_not_called()

    def test_reject_before_open(self):
        for data, change in (
            (self.request, {"sn": 60100000}),
            (self.request, {"item_id": 5000028, "pet_id": 5000028}),
            (self.request, {"price": 0}),
            (self.request, {"item_id": 1812008, "sn": 60100001}),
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

    def test_existing_gear_rejected(self):
        self.equipment()
        self.bag["items"].append(dict(inventory_type=1, slot=3, item_id=1812000))
        self.fails("pet_purchase_rejected")
        self.bridge.cashshop_open.assert_not_called()

    def test_full_locker_rejected(self):
        self.change = lambda phase, p: p["locker"].update(items=[self.new])
        self.fails("pet_purchase_rejected")
        self.assertEqual(self.clicks, [EXIT])

    def test_no_credit_drift_before_purchase(self):
        self.request["credit"] += 1
        self.fails("pet_purchase_rejected")
        self.assertEqual(self.clicks, [EXIT])

    def test_incomplete_locker_never_means_empty(self):
        self.change = lambda phase, p: p["locker"].update(complete=False)
        self.fails("pet_purchase_rejected")
        self.assertEqual(self.clicks, [EXIT])

    def test_duplicate_declined(self):
        self.duplicate = True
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
                raise ClientError("timeout", "timeout")

        shop._click.side_effect = lose_response
        self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM])
        self.backend.desktop.assert_not_called()

    def test_wrong_debit_does_not_withdraw(self):
        self.change = lambda phase, p: phase == "paid" and p["grid"].update(nx_credit=1)
        self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM])
        self.backend.desktop.assert_not_called()

    def test_replaced_serial_stops_withdrawal(self):
        self.change = lambda phase, p: phase == "dismissed" and p["locker"]["items"][0].update(instance="999")
        self.fails()
        self.backend.desktop.assert_not_called()

    def test_layout_shift_stops_withdrawal(self):
        self.change = lambda phase, p: phase == "dismissed" and p["layout"]["tabs"].update(left=511)
        self.fails()
        self.backend.desktop.assert_not_called()

    def test_wrong_generation_after_withdrawal_not_replayed(self):
        self.change = lambda phase, p: phase == "withdrawn" and p["locker"].update(generation=8)
        self.fails()
        self.backend.desktop.assert_called_once()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS])

    def test_item_still_in_locker_not_replayed(self):
        self.change = lambda phase, p: phase == "withdrawn" and p["locker"].update(items=[self.new])
        self.fails()
        self.backend.desktop.assert_called_once()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS])

    def test_different_instance_after_return_not_delivered(self):
        self.returned_instance = "234"
        self.fails()
        self.assertEqual(self.clicks, [BUY, CONFIRM, DISMISS, EXIT])
        self.backend.desktop.assert_called_once()
