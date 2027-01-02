"""宠物装备只投放一次真实双击，按原宠实时装备逐槽核对。"""

import os
import time
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import cashshop, pet_wear, ui
from beidou_pilot.errors import ClientError


class PetWearTest(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="dev"))
        self.enterContext(patch.object(time, "sleep"))
        self.enterContext(patch.object(time, "monotonic", side_effect=(n / 10 for n in range(2000))))
        self.owner = self.enterContext(patch.object(pet_wear.pet_offers, "require_workflow_character"))
        self.bridge = bridge = self.enterContext(patch.object(cashshop, "_bridge")).return_value
        self.state = dict(
            instance_id="i",
            run_id="r",
            pid=10,
            ready=True,
            character={"id": 9, "hp": 75, "on_ground": True},
            position={"x": 12, "y": -21},
            map_id=123,
            scene_generation=8,
            command={"status": "idle"},
            held_keys=[],
            scripts=[],
        )
        bridge.snapshot.side_effect = lambda: self.state.copy()
        self.args = dict(item_id=1812000, slot=1, pet_id=5000020, instance=4)
        self.gear = dict(
            inventory_type=1, slot=1, item_id=1812000, quantity=1, equipment={"object_ref": "eq1|original"}
        )
        self.cash = dict(inventory_type=5, slot=1, item_id=5000020, quantity=None)
        self.items = [self.gear, self.cash]
        self.equipped = []
        self.pet = dict(slot=1, item_id=5000020, instance="4", active=True)
        self.care = dict(
            inventory_complete=True, active_count=1, character_id=9, generation=9, pets=[self.pet], equipment={}
        )
        self.view = dict(selected_type=5, first_slot=1, expanded=False)
        self.bag = dict(
            instance_ref="bag",
            vtables=["0xb39108"],
            address="a",
            width=175,
            height=289,
            inventory=self.view,
            root_rect={"left": 10, "top": 20},
        )
        self.windows = [{"vtables": ["0xb3f13c"], "address": "scene"}]
        self.focus = self.bag
        self.keyboard = None
        self.backend = Mock()
        self.backend.runtime.character_id = 9
        self.backend.runtime.run_id = "r"
        self.backend.read.side_effect = self.read
        self.backend.desktop.side_effect = self.desktop
        self.enterContext(patch.object(ui, "game_focused", return_value=True))
        self.tab = Mock()

        def click(backend, window, x, y):
            if (x, y) == (19, 34) and self.view["selected_type"] == 5:
                self.view["selected_type"] = 1
            self.tab(backend, window, x, y)

        self.enterContext(patch.object(ui, "click_window", side_effect=click))
        self.open_shop = self.enterContext(patch.object(cashshop, "open_shop"))
        self.close_shop = self.enterContext(patch.object(cashshop, "close_shop"))
        self.clicks = []
        self.effect = self.equip
        self.refreshed = {"23": 1812000}
        self.refresh = {}

    def tearDown(self):
        self.open_shop.assert_not_called()
        self.close_shop.assert_not_called()

    def equip(self):
        self.items.remove(self.gear)
        self.care.update(equipment=self.refreshed, **self.refresh)

    def read(self, domain, *args):
        data = dict(
            instance_id="i",
            client={"run_id": "r"},
            scene_generation=self.state["scene_generation"],
            unavailable=[],
            native_values_valid=True,
        )
        if domain == "inventory":
            self.assertEqual(args, ("--type", "1", "--type", "5", "--equipped"))
            return dict(data, items=self.items, equipped=self.equipped)
        if domain == "character":
            return dict(data, character_id=9, pet_care=self.care)
        if domain == "hotkeys":
            return dict(data, bindings=[dict(key="i", type=4, id=1)])
        self.assertEqual(domain, "ui")
        return dict(
            data, windows=self.windows, dialog={"focused_window": self.focus, "keyboard_handler": self.keyboard}
        )

    def desktop(self, actions):
        if actions[0]["action"] == "double-click":
            self.assertEqual(len(actions), 1)
            self.clicks.append(actions[0])
            self.effect()
            return
        self.assertEqual(actions, [{"action": "hold", "keys": ["i"], "seconds": 0.08}])
        if self.bag in self.windows:
            self.windows.remove(self.bag)
        else:
            self.windows.append(self.bag)

    def failed(self, attempted=False):
        with self.assertRaises(ClientError) as raised:
            pet_wear.wear(self.backend, **self.args)
        self.assertEqual(raised.exception.code, "pet_wear_unconfirmed" if attempted else "pet_wear_rejected")

    def test_missing_or_unsupported_gear_fails_before_opening(self):
        self.items = [self.cash]
        for item, cause in ((1812000, "equipment_missing"), (1812008, "invalid_target")):
            if item == 1812008:
                self.items.append(dict(self.gear, item_id=item))
            with self.subTest(item=item), self.assertRaises(ClientError) as raised:
                pet_wear.wear(self.backend, **dict(self.args, item_id=item))
            self.assertEqual(raised.exception.code, "pet_wear_rejected")
            self.assertEqual(raised.exception.details["cause"], cause)

    def test_accepted_click_only_succeeds_after_observing_the_equipment(self):
        self.effect = lambda: None
        observations = []

        def read_after_input(domain, *args):
            if self.clicks and domain == "character" and not observations:
                observations.append(domain)
                self.equip()
            return self.read(domain, *args)

        self.backend.read.side_effect = read_after_input
        result = pet_wear.wear(self.backend, **self.args)
        self.assertEqual(result, dict(status="equipped", character_id=9, **self.args))
        self.assertEqual(observations, ["character"])
        self.assertEqual(len(self.clicks), 1)

    def test_delayed_equipment_does_not_replay(self):
        self.effect = lambda: self.items.remove(self.gear)
        time.sleep.side_effect = lambda _: self.clicks and self.care.update(equipment=self.refreshed)
        self.assertEqual(pet_wear.wear(self.backend, **self.args)["status"], "equipped")
        self.assertEqual(self.care["equipment"], self.refreshed)
        self.assertNotIn(self.gear, self.items)
        self.assertEqual(len(self.clicks), 1)

    def test_active_equipment_page_skips_title_and_tab(self):
        self.view["selected_type"] = 1
        self.assertEqual(pet_wear.wear(self.backend, **self.args)["status"], "equipped")
        self.tab.assert_not_called()
        self.assertEqual(len(self.clicks), 1)

    def test_lost_ack_settles_first_piece_before_next_click(self):
        self.prepare_set()

        def lost_ack():
            if len(self.clicks) == 1:
                raise ClientError("win32_input_not_confirmed", "unknown")
            self.assertEqual(self.items[1]["item_id"], 1802026)
            self.equip_next()

        self.effect = lost_ack
        time.sleep.side_effect = lambda _: len(self.clicks) == 1 and self.equip_next()
        self.assertEqual(pet_wear.wear_set(self.backend, **self.batch)["completed"], 2)
        self.assertEqual(len(self.clicks), 2)

    def test_six_worn_one_stalled_and_two_independent_pieces(self):
        self.prepare_set(3)
        effects = iter((None, ("46", 1812007), ("14", 1802026)))

        def observe_piece():
            if effect := next(effects):
                key, item = effect
                self.care["equipment"][key] = item

        self.effect = observe_piece
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("interrupted", 2))
        self.assertEqual(set(self.care["equipment"].values()), {*range(1812000, 1812006), 1812007, 1802026})

    def test_unworn_piece_is_unconfirmed_even_if_bag_did_not_change(self):
        self.prepare_set()
        self.effect = lambda: None
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("interrupted", 0))

    def test_unworn_piece_is_unconfirmed_even_if_bag_item_disappeared(self):
        self.prepare_set()
        self.effect = lambda: self.items.pop(1)
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("interrupted", 0))

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_snowman_first_slot_in_original_scene(self):
        result = pet_wear.wear(self.backend, **self.args)
        self.assertEqual(result, dict(status="equipped", character_id=9, **self.args))
        self.owner.assert_called_once_with(9)
        self.assertEqual(self.view["selected_type"], 1)
        self.assertEqual(self.clicks, [{"action": "double-click", "x": 34, "y": 86}])
        self.assertNotIn(self.bag, self.windows)

    def test_accessory_in_last_slot_preserves_old_slots(self):
        self.args["item_id"] = self.gear["item_id"] = 1802000
        self.args["slot"] = self.gear["slot"] = 24
        self.care["equipment"] = {"23": 1812000}
        self.refreshed = {"23": 1812000, "14": 1802000}
        self.assertEqual(pet_wear.wear(self.backend, **self.args)["status"], "equipped")
        self.assertEqual(self.clicks, [{"action": "double-click", "x": 142, "y": 256}])

    def test_forbidden_or_uncertain_never_open_bag(self):
        with patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="unknown"):
            self.failed()
        for data, change in (
            (self.args, dict(item_id=1812008)),
            (self.args, dict(item_id=1040002)),
            (self.args, dict(slot=25)),
            (self.state, dict(scripts=[{"status": "running"}])),
            (self.state, dict(held_keys=[1])),
            (self.gear, dict(slot=2)),
            (self.gear, dict(equipment=None)),
            (self.cash, dict(slot=2)),
            (self.care, dict(active_count=2)),
            (self.pet, dict(instance="5")),
            (self.pet, dict(active=False)),
            (self.care, dict(inventory_complete=False)),
            (self.care, dict(equipment=None)),
        ):
            with self.subTest(change=change), patch.dict(data, change):
                self.failed()
        self.items.append(dict(self.gear, item_id=1000000))
        self.failed()
        self.items.pop()
        self.equipped.append(dict(self.gear, slot=-23))
        self.failed()
        self.backend.desktop.assert_not_called()

    def test_original_pet_already_wears_target(self):
        self.care["equipment"] = self.refreshed
        self.equipped.append(dict(self.gear, slot=-23))
        self.windows.append({"vtables": ["other"]})
        self.focus = None
        for items in ([self.cash], [self.cash, self.gear], [self.cash, dict(self.gear, item_id=1000000)]):
            self.items = items
            result = pet_wear.wear(self.backend, **self.args)
            self.assertEqual(result, dict(status="equipped", character_id=9, **self.args))
            self.assertEqual(self.care["equipment"]["23"], self.args["item_id"])

    def test_another_pet_wearing_target_is_not_success(self):
        self.care["equipment"] = self.refreshed
        self.pet["instance"] = "5"
        with self.assertRaises(ClientError) as raised:
            pet_wear.wear(self.backend, **self.args)
        self.assertEqual(raised.exception.details["cause"], "pet_changed")

    def test_target_reached_during_tab_selection(self):
        self.tab.side_effect = lambda *_: self.equip()
        result = pet_wear.wear(self.backend, **self.args)
        self.assertEqual(result["status"], "equipped")
        self.assertEqual(self.care["equipment"]["23"], self.args["item_id"])

    def test_existing_bag_or_other_window_is_not_touched(self):
        for window in (self.bag, {"vtables": ["other"]}):
            self.windows.append(window)
            self.failed()
            self.assertIs(self.windows.pop(), window)
        self.backend.desktop.assert_not_called()

    def test_party_health_bars_allow_only_the_verified_display_layer(self):
        bar = dict(
            vtables=["0xb3c82c", "0xb3c7e0", "0xb3c7dc"],
            width=169,
            height=73,
            buttons=[],
            root_rect=dict(left=730, top=400, right=899, bottom=473),
        )
        self.windows.append(bar)
        party = dict(status="joined", member_ids=[3, 5, 7, 9])
        self.failed()
        self.state["character"]["party"] = party
        for target, change in (
            (party, dict(status="unknown")),
            (party, dict(member_ids=[1, 2, 3, 4])),
            (bar, dict(height=56)),
            (bar, dict(buttons=[{"control_id": 2}])),
            (bar, dict(vtables=["0xb3c82c", "other", "other"])),
            (bar, dict(root_rect=None)),
        ):
            with self.subTest(change=change), patch.dict(target, change):
                self.failed()
        self.focus = bar
        self.failed()
        self.focus = self.bag
        for other in (bar, {"vtables": ["0xb389e8"]}, {"vtables": ["0xb38a70"]}):
            self.windows.append(other)
            self.failed()
            self.windows.pop()
        self.backend.desktop.assert_not_called()
        self.prepare_set(9)
        self.assertEqual(pet_wear.wear_set(self.backend, **self.batch)["completed"], 9)
        self.assertEqual(len(self.clicks), 9)
        self.assertIn(bar, self.windows)

    def test_party_bar_above_bag_does_not_allow_double_click(self):
        self.state["character"]["party"] = dict(status="joined", member_ids=[9, 12])
        bar = dict(
            vtables=["0xb3c82c", "0xb3c7e0", "0xb3c7dc"],
            width=150,
            height=39,
            buttons=[],
            root_rect=dict(left=10, top=80, right=160, bottom=119),
        )
        self.tab.side_effect = lambda *_: self.windows.append(bar)
        self.failed()
        self.assertIn(bar, self.windows)

    def test_recheck_after_open_before_double_click(self):
        for data, change in (
            (self.view, dict(selected_type=2)),
            (self.view, dict(expanded=True)),
            (self.view, dict(first_slot=5)),
        ):
            with patch.dict(data, change):
                self.failed()
                self.assertNotIn(self.bag, self.windows)
        self.focus = dict(self.bag, address="other")
        self.failed()
        self.focus = self.bag
        self.tab.side_effect = lambda *_: self.gear.update(item_id=1000000)
        self.failed()
        self.open_shop.assert_not_called()

    def test_swapped_window_does_not_receive_close_or_double_click(self):
        self.tab.side_effect = lambda *_: self.windows.__setitem__(-1, dict(self.bag, instance_ref="other"))
        self.failed()
        self.assertEqual(self.backend.desktop.call_count, 1)

    def test_incompatible_gear_accepts_click_but_never_equips_or_replays(self):
        self.args["item_id"] = self.gear["item_id"] = 1802000
        self.effect = lambda: None
        with self.assertRaises(ClientError) as raised:
            pet_wear.wear(self.backend, **self.args)
        self.assertEqual(raised.exception.code, "pet_wear_unconfirmed")
        self.assertEqual(raised.exception.details["cause"], "equipment_pending")
        self.assertEqual(len(self.clicks), 1)
        self.open_shop.assert_not_called()
        self.assertNotIn(self.bag, self.windows)

    def test_desktop_error_does_not_retry(self):
        self.effect = Mock(side_effect=ClientError("backend_failed", "unknown"))
        self.failed(attempted=True)
        self.open_shop.assert_not_called()

    def test_close_error_does_not_replace_original_failure(self):
        def fail():
            self.bag["instance_ref"] = "other"
            raise ClientError("backend_failed", "unknown")

        self.effect = fail
        with self.assertRaises(ClientError) as raised:
            pet_wear.wear(self.backend, **self.args)
        self.assertEqual(raised.exception.details["cause"], "backend_failed")
        self.assertEqual(raised.exception.details["cleanup_error"], "window_changed")
        self.assertEqual(raised.exception.details["workflow"]["step"], "pet_wear")
        self.assertEqual(self.backend.desktop.call_count, 2)

    def test_other_equipment_can_change_while_wearing_the_target(self):
        self.care["equipment"] = {"27": 1812001}
        self.refreshed["28"] = 1812001
        self.assertEqual(pet_wear.wear(self.backend, **self.args)["status"], "equipped")

    def test_disappearance_without_wear_is_not_success(self):
        self.refreshed = {}
        self.failed(attempted=True)

    def test_same_pet_can_confirm_after_generation_change(self):
        self.refresh["generation"] = 10
        self.assertEqual(pet_wear.wear(self.backend, **self.args)["status"], "equipped")

    def test_original_pet_instance_required_after_click(self):
        self.refresh["pets"] = [dict(self.pet, instance="5")]
        self.failed(attempted=True)

    def test_original_process_and_character_required(self):
        for change in (
            dict(pid=11),
            dict(instance_id="j"),
            dict(run_id="s"),
            dict(character={"id": 10}),
        ):
            with self.subTest(change=change), patch.dict(self.state), patch.dict(self.care):
                self.effect = lambda: (self.equip(), self.state.update(change))
                self.failed(attempted=True)
                self.assertIn(self.bag, self.windows)
                self.windows.remove(self.bag)
                self.items.append(self.gear)
                self.clicks.clear()

    def test_login_only_is_not_a_current_snapshot(self):
        self.care["login_equipment"] = self.care.pop("equipment")
        self.failed()
        self.backend.desktop.assert_not_called()

    def test_client_returns_keyboard_focus_to_game_after_wearing(self):
        def returned():
            self.equip()
            self.focus = self.windows[0]
            self.keyboard = {"type_name": "CWndMan::IUIMsgHandler"}

        self.effect = returned
        self.assertEqual(pet_wear.wear(self.backend, **self.args)["status"], "equipped")
        self.assertNotIn(self.bag, self.windows)
        self.assertEqual(len(self.clicks), 1)

    def test_focus_lost_after_click_does_not_send_close(self):
        def lose_focus():
            self.equip()
            self.focus = None

        self.effect = lose_focus
        self.assertEqual(pet_wear.wear(self.backend, **self.args)["status"], "equipped")
        self.assertIn(self.bag, self.windows)

    def test_wearing_is_success_even_if_target_slot_is_still_occupied(self):
        self.effect = lambda: self.care.update(equipment=self.refreshed)
        self.assertEqual(pet_wear.wear(self.backend, **self.args)["status"], "equipped")

    def test_real_wear_outweighs_failed_receipt_closed_window_and_unreadable_bag(self):
        def read(domain, *args):
            if self.clicks and domain == "inventory":
                raise ClientError("inventory_unavailable", "missing")
            return self.read(domain, *args)

        def applied():
            self.windows.remove(self.bag)
            self.state["held_keys"] = [1]
            self.care.update(equipment=self.refreshed, inventory_complete=False)
            raise ClientError("backend_failed", "missing receipt")

        self.backend.read.side_effect = read
        self.effect = applied
        self.assertEqual(pet_wear.wear(self.backend, **self.args)["status"], "equipped")

    def prepare_set(self, count=2):
        # 实测佩戴槽位并非连续编号，配饰所在的原槽也不一定排在最后。
        self.slots = (8, 9, 10, 11, 12, 13, 14, 15, 5)
        self.body = ("23", "22", "24", "25", "26", "27", "28", "46", "14")
        codes = [*range(1812000, 1812008), 1802026]
        self.care["equipment"] = dict(zip(self.body[:-count], codes[:-count]))
        self.items = [self.cash] + [
            dict(self.gear, slot=slot, item_id=item, equipment={"object_ref": f"eq1|slot{slot}"})
            for item, slot in zip(codes[-count:], self.slots[-count:])
        ]
        self.effect = self.equip_next
        self.batch = dict(
            manifest="".join(f"{item['item_id']}:{item['slot']};" for item in self.items[1:]),
            pet_id=5000020,
            instance=4,
            origin=(12, -21, 75),
        )

    def equip_next(self):
        worn = self.care["equipment"]
        worn[self.body[len(worn)]] = self.items.pop(1)["item_id"]

    def test_all_already_worn_requires_original_pet_and_order(self):
        self.prepare_set()
        self.equip_next()
        self.equip_next()
        self.items.append(dict(self.gear, slot=15, item_id=1000000))
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("equipped", 2))
        self.assertEqual(result["manifest"], self.batch["manifest"])
        self.assertEqual((self.care["equipment"]["46"], self.care["equipment"]["14"]), (1812007, 1802026))
        for change in (
            dict(instance=5),
            dict(manifest="1802026:5;1812007:15;"),
            dict(manifest="1812007:15;1812007:5;"),
        ):
            with self.subTest(change=change), self.assertRaises(ClientError) as raised:
                pet_wear.wear_set(self.backend, **dict(self.batch, **change))
            self.assertEqual(raised.exception.code, "pet_wear_rejected")

    def test_complete_missing_piece_between_already_worn_items(self):
        self.prepare_set(3)
        self.equip_next()
        self.care["equipment"]["14"] = self.items.pop(2)["item_id"]
        self.items.append(dict(self.gear, slot=14, item_id=1000000))
        self.effect = lambda: self.care["equipment"].update({"46": self.items.pop(1)["item_id"]})
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("equipped", 3))
        self.assertEqual([self.care["equipment"][key] for key in ("28", "46", "14")], [1812006, 1812007, 1802026])
        self.assertEqual(self.items[1]["item_id"], 1000000)

    def test_worn_target_needs_neither_prerequisites_nor_inventory_to_confirm(self):
        self.prepare_set(1)
        self.care.update(equipment={"46": 1812007}, inventory_complete=False)
        self.batch["manifest"] = "1812007:15;"
        self.state["position"] = None
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("equipped", 1))

    def test_unrelated_gear_outside_visible_slots_does_not_block_the_requested_piece(self):
        self.prepare_set()
        self.items[-1]["slot"] = 25
        self.batch["manifest"] = "1812007:15;"
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("equipped", 1))
        self.assertEqual(self.care["equipment"]["46"], 1812007)
        self.assertEqual(self.items[-1]["slot"], 25)

    def test_manifest_skips_out_of_view_prerequisite_and_its_dependents(self):
        positions = {"1812000": 25, "1812001": 1, "1812004": 2, "1812005": 3, "1812002": 4}
        self.assertEqual(pet_wear.wear_manifest(positions), "1812001:1;1812002:4;")
        positions.update({"1812000": -23, "1812004": 26})
        self.assertEqual(pet_wear.wear_manifest(positions), "1812001:1;1812002:4;")
        positions["1812004"] = 24
        self.assertEqual(pet_wear.wear_manifest(positions), "1812001:1;1812002:4;1812004:24;1812005:3;")

    def test_worn_suffix_counts_on_interruption_but_cannot_settle_a_pending_click(self):
        self.prepare_set()
        self.care["equipment"]["14"] = self.items.pop()["item_id"]
        with patch.dict(self.state["character"], hp=74):
            result = pet_wear.wear_set(self.backend, **self.batch)
            self.assertEqual((result["status"], result["completed"]), ("interrupted", 1))
        self.effect = lambda: self.items.pop(1)
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("interrupted", 1))

    def test_wear_owned_prefix_without_claiming_a_complete_set(self):
        for length in range(1, 9):
            for worn in range(length):
                with self.subTest(length=length, worn=worn):
                    self.prepare_set(9 - worn)
                    del self.items[1 + length - worn :]
                    self.batch["manifest"] = "".join(f"{row['item_id']}:{row['slot']};" for row in self.items[1:])
                    self.clicks.clear()
                    result = pet_wear.wear_set(self.backend, **self.batch)
                    self.assertEqual((result["status"], result["completed"]), ("equipped", length - worn))
                    self.assertIs(result["set_complete"], False)
                    self.assertEqual(len(self.clicks), length - worn)
                    self.assertEqual(self.items, [self.cash])
                    self.assertEqual(list(self.care["equipment"].values()), list(range(1812000, 1812000 + length)))

    def test_missing_prerequisites_leave_blocked_items_in_their_original_slots(self):
        self.prepare_set(9)
        self.items = [self.cash, self.items[1], self.items[3], self.items[9], self.items[5], self.items[6]]
        self.batch["manifest"] = "1812000:8;1812002:10;1802026:5;"
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["completed"], result["set_complete"]), (3, False))
        self.assertEqual([row["slot"] for row in self.items[1:]], [12, 13])
        self.assertEqual(len(self.clicks), 3)

    def test_partial_wear_requires_a_single_cash_pet_and_valid_generation(self):
        args = dict(manifest="1812000:1;", pet_id=5000020, instance=4, origin=(12, -21, 75))
        self.items.append(dict(self.cash, slot=2))
        with self.assertRaises(ClientError):
            pet_wear.wear_set(self.backend, **args)
        self.items.pop()
        self.care["generation"] = 0
        with self.assertRaises(ClientError):
            pet_wear.wear_set(self.backend, **args)
        self.backend.desktop.assert_not_called()

    def test_blocked_gear_moving_does_not_block_partial_wear(self):
        self.prepare_set(9)
        self.items = [self.cash, self.items[1], self.items[3], self.items[5]]
        self.batch["manifest"] = "1812000:8;1812002:10;"

        def move_boots():
            self.equip_next()
            self.items[-1]["slot"] = 2

        self.effect = move_boots
        self.assertEqual(pet_wear.wear_set(self.backend, **self.batch)["completed"], 2)

    def test_partial_set_rejects_missing_prerequisites_and_invalid_order_before_input(self):
        for codes in ((1812004,), (1812000, 1812001, 1812005), (1812001, 1812000), (1812000, 1802026, 1802014)):
            self.prepare_set(9)
            del self.items[1 + len(codes) :]
            for row, code in zip(self.items[1:], codes):
                row["item_id"] = code
            self.batch["manifest"] = "".join(f"{row['item_id']}:{row['slot']};" for row in self.items[1:])
            with self.subTest(codes=codes), self.assertRaises(ClientError):
                pet_wear.wear_set(self.backend, **self.batch)
        self.backend.desktop.assert_not_called()

    def test_full_set_uses_one_bag_and_one_tab_in_manifest_order(self):
        self.prepare_set(9)
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual(
            result,
            dict(
                status="equipped",
                character_id=9,
                pet_id=5000020,
                instance=4,
                manifest=self.batch["manifest"],
                completed=9,
            ),
        )
        self.assertEqual(self.backend.desktop.call_count, 11)
        self.tab.assert_called_once_with(self.backend, self.bag, 19, 34)
        self.assertEqual(
            [(c["x"], c["y"]) for c in self.clicks],
            [(34 + (slot - 1) % 4 * 36, 86 + (slot - 1) // 4 * 34) for slot in self.slots],
        )
        self.assertNotIn(self.bag, self.windows)

    def test_reactivate_existing_bag_after_focus_returns_to_game(self):
        self.prepare_set()

        def after_click():
            self.equip_next()
            self.focus = self.windows[0]
            self.keyboard = {"type_name": "CWndMan::IUIMsgHandler"}

        def activate(_, win, x, y):
            if (x, y) == (20, 12):
                self.focus = win

        self.effect, self.tab.side_effect = after_click, activate
        self.assertEqual(pet_wear.wear_set(self.backend, **self.batch)["completed"], 2)
        self.assertEqual([call.args[2:] for call in self.tab.call_args_list], [(19, 34), (20, 12)])
        self.assertEqual(self.backend.desktop.call_count, 4)

    def test_initial_inventory_snap_uses_final_rect_without_another_toggle(self):
        self.prepare_set()
        self.bag["root_rect"] = {"left": 8, "top": 16}
        time.monotonic.side_effect = (n / 100 for n in range(2000))
        time.sleep.side_effect = lambda _: self.bag.update(root_rect={"left": 10, "top": 20})
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual(result["completed"], 2)
        self.assertEqual(self.backend.desktop.call_count, 4)
        self.assertEqual(self.clicks[0]["x"], 34 + 2 * 36)
        self.assertEqual(self.clicks[0]["y"], 86 + 3 * 34)
        self.assertNotIn(self.bag, self.windows)

    def test_inventory_snaps_after_tab_change_before_first_click(self):
        self.prepare_set()
        self.tab.side_effect = lambda *_: self.bag["root_rect"].update(top=15)
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual(result["completed"], 2)
        self.assertEqual(self.backend.desktop.call_count, 4)
        self.assertEqual(self.clicks[0]["y"], 15 + 66 + 3 * 34)
        self.assertNotIn(self.bag, self.windows)

    def test_reject_noncanonical_or_ambiguous_manifest(self):
        self.prepare_set()
        for manifest in (
            "",
            "1812007:15",
            "1812007:15;1802026:15;",
            "1812007:15;1802026:05;",
            "1812007:15;1802026:25;",
            "1812007:15;1802026:0;",
            "1812007:15;1802026:５;",
            "1812007:15;1802026:5;\n",
            "1812007:15;1802026:5;" * 5,
        ):
            with self.subTest(manifest=manifest), self.assertRaises(ClientError) as raised:
                pet_wear.wear_set(self.backend, **dict(self.batch, manifest=manifest))
            self.assertEqual(raised.exception.code, "pet_wear_rejected")
        self.care["equipment"]["23"] = 1812001
        with self.assertRaises(ClientError):
            pet_wear.wear_set(self.backend, **self.batch)
        self.backend.desktop.assert_not_called()

    def test_no_second_click_if_bag_did_not_recover_focus(self):
        self.prepare_set()

        def after_click():
            self.equip_next()
            self.focus = self.windows[0]
            self.keyboard = {"type_name": "CWndMan::IUIMsgHandler"}

        self.effect = after_click
        with self.assertRaises(ClientError) as raised:
            pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual(raised.exception.code, "pet_wear_unconfirmed")
        self.assertEqual(len(self.clicks), 1)

    def test_last_confirmed_click_still_completes_after_hit(self):
        self.prepare_set(1)

        def after_click():
            self.equip_next()
            self.state["character"]["hp"] = 70

        self.effect = after_click
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("equipped", 1))
        self.assertEqual(len(self.clicks), 1)

    def test_handoff_hp_loss_stops_before_opening(self):
        self.prepare_set()
        self.state["character"]["hp"] = 74
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("interrupted", 0))
        self.backend.desktop.assert_not_called()

    def test_displacement_and_airborne_without_damage_do_not_interrupt(self):
        self.prepare_set()
        self.state["character"]["on_ground"] = False
        self.tab.side_effect = lambda *_: self.state["position"].update(x=18)
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("equipped", 2))

    def test_hit_before_first_double_click_only_closes_own_bag(self):
        self.prepare_set()
        self.tab.side_effect = lambda *_: self.state["character"].update(hp=70)
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("interrupted", 0))
        self.assertEqual(self.backend.desktop.call_count, 2)
        self.assertEqual(self.clicks, [])
        self.assertNotIn(self.bag, self.windows)

    def test_hit_after_click_latches_while_waiting_for_delayed_receipt(self):
        self.prepare_set()

        def confirm(_):
            if not self.clicks:
                return
            self.equip_next()
            self.state["character"].update(hp=100)

        self.effect = lambda: self.state["character"].update(hp=70)
        time.sleep.side_effect = confirm
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("interrupted", 1))
        self.assertEqual(len(self.clicks), 1)
        self.assertNotIn(self.bag, self.windows)
        self.assertEqual(self.items[1]["item_id"], 1802026)

    def test_hit_with_unconfirmed_click_never_reports_progress(self):
        self.prepare_set()
        self.effect = lambda: self.state["character"].update(hp=72)
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("interrupted", 0))

    def test_batch_locates_next_item_by_id_after_slot_and_reference_change(self):
        self.prepare_set()

        def move_next():
            self.equip_next()
            if len(self.clicks) == 1:
                self.items[1].update(slot=2, equipment={"object_ref": "new"})
                self.items.append(dict(self.gear, slot=5, item_id=1000000))
                self.items.append(dict(self.gear, slot=15, item_id=1000001))
            else:
                self.assertEqual((self.clicks[-1]["x"], self.clicks[-1]["y"]), (70, 86))

        self.effect = move_next
        self.assertEqual(pet_wear.wear_set(self.backend, **self.batch)["completed"], 2)

    def test_party_clock_does_not_block_opening_or_reusing_the_front_bag(self):
        self.state.update(map_id=103000800, scene_generation=4)
        self.state["character"]["party"] = dict(status="joined", member_ids=[7, 8, 9])
        self.windows.extend(
            [
                dict(
                    vtables=["0xaf466c", "0xaf4620", "0xaf461c"],
                    width=258,
                    height=58,
                    buttons=[],
                    root_rect=dict(left=835, top=149, right=1093, bottom=207),
                ),
                dict(vtables=["0xb3ba80"]),
                dict(
                    vtables=["0xb3c82c", "0xb3c7e0", "0xb3c7dc"],
                    width=150,
                    height=56,
                    buttons=[],
                    root_rect=dict(left=1053, top=519, right=1203, bottom=575),
                ),
            ]
        )
        self.prepare_set(4)
        self.assertEqual(pet_wear.wear_set(self.backend, **self.batch)["completed"], 4)
        self.prepare_set(4)
        self.windows.extend([{"vtables": ["background"]}, self.bag])
        self.focus = self.windows[0]
        self.tab.side_effect = lambda _, win, x, y: setattr(self, "focus", win)
        self.assertEqual(pet_wear.wear_set(self.backend, **self.batch)["completed"], 4)
        self.assertEqual(self.care["equipment"]["14"], 1802026)

    def test_batch_reveals_hidden_slot_in_scrolled_bag(self):
        self.prepare_set(9)
        self.windows.append(self.bag)
        self.view.update(selected_type=1, first_slot=9)

        def read(domain, *args):
            if domain == "desktop":
                self.assertEqual(args, ("scroll", "up", "--ticks", "1"))
                self.view.update(first_slot=5)
                return {}
            return self.read(domain, *args)

        self.backend.read.side_effect = read
        self.assertEqual(pet_wear.wear_set(self.backend, **self.batch)["completed"], 9)
        self.assertEqual((self.clicks[0]["x"], self.clicks[0]["y"]), (142, 86))

    def test_change_map_after_four_pieces_then_resume_in_existing_bag(self):
        self.prepare_set(9)

        def cross_map():
            self.equip_next()
            if len(self.clicks) == 4:
                self.state.update(scene_generation=9, map_id=103000800, position={"x": -100, "y": 20})
                self.bag.update(instance_ref="new-bag", root_rect={"left": 100, "top": 50})
                self.focus = self.windows[0]

        self.effect = cross_map
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("interrupted", 4))
        self.assertEqual(len(self.items[1:]), 5)
        self.assertIn(self.bag, self.windows)

        def activate(_, win, x, y):
            self.focus = win

        self.tab.side_effect = activate
        self.batch["manifest"] = "1812004:12;1812005:13;1812006:14;1812007:15;1802026:5;"
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("equipped", 5))
        self.assertEqual(list(self.care["equipment"].values()), [*range(1812000, 1812008), 1802026])
        self.assertEqual((self.clicks[4]["x"], self.clicks[4]["y"]), (232, 184))
        self.assertIn(self.bag, self.windows)

    def test_cross_map_during_last_click_still_confirms_original_pet(self):
        self.prepare_set(1)
        self.effect = lambda: (self.equip_next(), self.state.update(scene_generation=9, map_id=1234, ready=False))
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("equipped", 1))
        self.assertNotIn("cleanup_error", result)

    def test_cross_map_during_tab_selection_returns_before_using_stale_bag(self):
        self.prepare_set()
        self.tab.side_effect = lambda *_: (
            self.state.update(scene_generation=9, map_id=1234),
            self.bag.update(instance_ref="new-bag"),
        )
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("interrupted", 0))
        self.assertIn(self.bag, self.windows)
        self.assertEqual(len(self.items), 3)

    def test_cross_map_after_click_without_effect_only_counts_actual_wear(self):
        self.prepare_set()
        self.effect = lambda: self.state.update(scene_generation=9, map_id=1234)
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("interrupted", 0))
        self.assertEqual(len(self.items), 3)

    def test_cross_map_before_next_input_prefers_latest_actual_wear(self):
        self.prepare_set(1)
        self.tab.side_effect = lambda *_: (self.equip_next(), self.state.update(scene_generation=9, map_id=1234))
        result = pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual((result["status"], result["completed"]), ("equipped", 1))

    def test_cross_map_with_unreadable_pet_after_click_remains_unconfirmed(self):
        self.prepare_set()
        self.effect = lambda: (self.care.update(equipment=None), self.state.update(scene_generation=9))
        with self.assertRaises(ClientError) as raised:
            pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual(raised.exception.code, "pet_wear_unconfirmed")
        self.assertIn(self.bag, self.windows)

    def test_batch_does_not_take_over_an_unrelated_window(self):
        self.prepare_set()
        self.windows.extend([self.bag, {"vtables": ["other"]}])
        with self.assertRaises(ClientError) as raised:
            pet_wear.wear_set(self.backend, **self.batch)
        self.assertEqual(raised.exception.code, "pet_wear_rejected")
        self.assertIn(self.bag, self.windows)
        self.assertEqual(len(self.items), 3)

    def test_new_input_requires_original_pet_and_safe_window(self):
        for change in ("pet", "window", "position_of_bag"):
            with self.subTest(change=change), patch.dict(self.pet), patch.dict(self.state), patch.dict(self.bag):
                self.prepare_set()

                def change_after_click():
                    self.equip_next()
                    if change == "pet":
                        self.pet["instance"] = "5"
                    elif change == "window":
                        self.bag["instance_ref"] = "new-window"
                    elif change == "position_of_bag":
                        self.bag["root_rect"] = {"left": 300, "top": 40}

                self.effect = change_after_click
                with self.assertRaises(ClientError) as raised:
                    pet_wear.wear_set(self.backend, **self.batch)
                self.assertEqual(raised.exception.code, "pet_wear_unconfirmed")
                self.assertEqual(len(self.clicks), 1)
                if change in ("window", "position_of_bag"):
                    self.assertIn(self.bag, self.windows)
                    self.windows.pop()
                self.clicks.clear()
