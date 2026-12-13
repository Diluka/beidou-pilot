"""宠物装备只投放一次真实双击，在原场景按实时装备逐槽核对。"""

import os
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import cashshop, pet_wear, ui
from beidou_pilot.errors import ClientError


class PetWearTest(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="dev"))
        self.enterContext(patch.object(pet_wear.time, "sleep"))
        self.enterContext(patch.object(pet_wear.time, "monotonic", side_effect=range(200)))
        self.owner = self.enterContext(patch.object(pet_wear.pet_offers, "require_workflow_character"))
        self.bridge = bridge = self.enterContext(patch.object(cashshop, "_bridge")).return_value
        self.state = dict(
            instance_id="i",
            run_id="r",
            pid=10,
            ready=True,
            character={"id": 9},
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
        self.view = dict(selected_type=1, first_slot=1, expanded=False)
        self.bag = dict(
            instance_ref="bag",
            vtables=["0xb39108"],
            address="a",
            width=175,
            height=289,
            inventory=self.view,
            root_rect={"left": 10, "top": 20},
        )
        self.windows = [{"vtables": ["0xb3f13c"]}]
        self.focus = self.bag
        self.keyboard = None
        self.backend = Mock()
        self.backend.runtime.character_id = 9
        self.backend.runtime.run_id = "r"
        self.backend.read.side_effect = self.read
        self.backend.desktop.side_effect = self.desktop
        self.enterContext(patch.object(ui, "focus_game"))
        self.enterContext(patch.object(ui, "open_window", return_value=self.bag))
        self.tab = self.enterContext(patch.object(ui, "click_window"))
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
        self.assertEqual(
            actions, [{"action": "hold", "keys": ["i"], "seconds": 0.08}, {"action": "wait", "seconds": 0.25}]
        )
        if self.bag in self.windows:
            self.windows.remove(self.bag)
        else:
            self.windows.append(self.bag)

    def failed(self, attempted=False):
        with self.assertRaises(ClientError) as raised:
            pet_wear.wear(self.backend, **self.args)
        self.assertEqual(raised.exception.code, "pet_wear_unconfirmed" if attempted else "pet_wear_rejected")
        self.assertEqual(len(self.clicks), int(attempted))

    def test_delayed_equipment_does_not_replay(self):
        self.effect = lambda: self.items.remove(self.gear)
        pet_wear.time.sleep.side_effect = lambda _: self.care.update(equipment=self.refreshed)
        self.assertEqual(pet_wear.wear(self.backend, **self.args)["status"], "equipped")
        pet_wear.time.sleep.assert_called_once_with(0.1)
        self.assertEqual(len(self.clicks), 1)

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_snowman_first_slot_in_original_scene(self):
        result = pet_wear.wear(self.backend, **self.args)
        self.assertEqual(result, dict(status="equipped", character_id=9, **self.args))
        self.owner.assert_called_once_with(9)
        self.tab.assert_called_once_with(self.backend, self.bag, 19, 34)
        self.assertEqual(self.clicks, [{"action": "double-click", "x": 34, "y": 86}])
        self.assertEqual(self.backend.desktop.call_count, 3)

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
            (self.care, dict(equipment={"23": 1812000})),
        ):
            with self.subTest(change=change), patch.dict(data, change):
                self.failed()
        self.items.append(dict(self.gear, slot=3))
        self.failed()
        self.items.pop()
        self.equipped.append(dict(self.gear, slot=-23))
        self.failed()
        self.backend.desktop.assert_not_called()

    def test_existing_bag_or_other_window_is_not_touched(self):
        for window in (self.bag, {"vtables": ["other"]}):
            self.windows.append(window)
            self.failed()
            self.assertIs(self.windows.pop(), window)
        self.backend.desktop.assert_not_called()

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
        self.tab.side_effect = lambda *_: self.gear.update(equipment={"object_ref": "replacement"})
        self.failed()
        self.open_shop.assert_not_called()

    def test_swapped_window_does_not_receive_close_or_double_click(self):
        self.tab.side_effect = lambda *_: self.windows.__setitem__(-1, dict(self.bag, instance_ref="other"))
        self.failed()
        self.assertEqual(self.backend.desktop.call_count, 1)

    def test_no_repeat_when_bag_does_not_change(self):
        self.effect = lambda: None
        self.failed(attempted=True)
        self.open_shop.assert_not_called()
        self.assertNotIn(self.bag, self.windows)

    def test_desktop_error_does_not_retry(self):
        self.effect = Mock(side_effect=ClientError("backend_failed", "unknown"))
        self.failed(attempted=True)
        self.open_shop.assert_not_called()

    def test_old_equipment_must_not_be_removed_or_relocated(self):
        self.care["equipment"] = {"27": 1812001}
        self.refreshed["28"] = 1812001
        self.failed(attempted=True)

    def test_disappearance_without_wear_is_not_success(self):
        self.refreshed = {}
        self.failed(attempted=True)

    def test_changed_pet_generation_fails(self):
        self.refresh["generation"] = 10
        self.failed(attempted=True)

    def test_original_pet_instance_required_after_click(self):
        self.refresh["pets"] = [dict(self.pet, instance="5")]
        self.failed(attempted=True)

    def test_original_process_character_map_and_scene_required(self):
        for change in (
            dict(pid=11),
            dict(instance_id="j"),
            dict(run_id="s"),
            dict(character={"id": 10}),
            dict(map_id=124),
            dict(scene_generation=9),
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
        self.failed(attempted=True)
        self.assertEqual(self.backend.desktop.call_count, 2)
        self.assertIn(self.bag, self.windows)

    def test_equipment_without_bag_removal_is_not_success(self):
        self.effect = lambda: self.care.update(equipment=self.refreshed)
        self.failed(attempted=True)
