"""原版背包换装：只投递一次双击，以已装备槽位为准。"""

from copy import deepcopy
import unittest
from unittest.mock import patch

from beidou_pilot import items
from beidou_pilot.errors import ClientError


class EquipmentTests(unittest.TestCase):
    def setUp(self):
        self.gear = {
            "item_id": 1002001,
            "slot": 2,
            "equipment": {"object_ref": "ref", "ordinary": True, "body_slots": [-1]},
        }
        self.inventory = {"native_values_valid": True, "unavailable": [], "items": [self.gear], "equipped": []}
        self.bag = {
            "address": "bag",
            "instance_ref": "ref",
            "vtables": ["0xb39108"],
            "width": 175,
            "height": 289,
            "root_rect": {"left": 100, "top": 200},
            "inventory": {"first_slot": 1, "selected_type": 1, "expanded": False},
        }
        self.dialog = {
            "focused_window": {"address": "bag"},
            "script_dialog_open": False,
            "focused_talk_dialog_open": False,
            "registered_talk_dialog_open": False,
            "keyboard_handler": {"type_name": "CWndMan::IUIMsgHandler"},
        }
        self.click = self.enterContext(patch("beidou_pilot.win32_input.click_root"))
        self.inputs = []
        self.enterContext(patch("beidou_pilot.ui_workflow.time.sleep"))
        self.after_click = None

    def read(self, name, *args):
        if name == "inventory":
            self.assertEqual(args, ("--type", "1", "--equipped"))
            if self.after_click and any(action["action"] == "double-click" for action in self.inputs):
                self.after_click()
            return deepcopy(self.inventory)
        if name == "ui":
            return deepcopy({"unavailable": [], "windows": [self.bag] if self.bag else [], "dialog": self.dialog})
        if name == "hotkeys":
            return {"drag_object": None, "unavailable": [], "bindings": [{"key": "i", "type": 4, "id": 1}]}
        self.fail((name, args))

    def desktop(self, actions):
        self.inputs.extend(actions)
        if actions[0]["action"] == "hold":
            self.assertEqual(actions[0]["keys"], ["i"])
            self.bag = self.closed_bag

    def wear(self):
        self.inventory.update(items=[], equipped=[{"item_id": 1002001, "slot": -1}])

    def test_already_worn_succeeds_independently_of_window(self):
        self.wear()
        for bag in (self.bag, None):
            self.bag = bag
            self.assertEqual(
                items.equip(self, 1002001), {"item_id": 1002001, "slot": -1, "equipped": True, "changed": False}
            )

    def test_missing_item_is_not_an_unsupported_item(self):
        with self.assertRaises(ClientError) as raised:
            items.equip(self, 1002002)
        self.assertEqual(raised.exception.code, "item_missing")

    def test_present_but_unwearable_item_preserves_reason(self):
        for updates, code in (
            ({"ordinary": False}, "unsupported_capability"),
            ({"body_slots": []}, "equipment_slot_requirement"),
            ({"object_ref": None}, "equipment_metadata_unavailable"),
        ):
            with self.subTest(code=code):
                self.inventory["items"] = [{**self.gear, "equipment": {**self.gear["equipment"], **updates}}]
                with self.assertRaises(ClientError) as raised:
                    items.equip(self, 1002001)
                self.assertEqual(raised.exception.code, code)

    def test_dispatch_and_equipped_slot_are_independent(self):
        from beidou_pilot.inventory_ui import InventoryWindow

        bag = InventoryWindow(self, self.bag["instance_ref"])
        operation = items._equip_item(bag, 1002001, 2, "ref")
        operation.perform(operation.observe())
        self.assertTrue(any(action["action"] == "double-click" for action in self.inputs))
        self.assertFalse(operation.reached(operation.observe()))
        self.inventory["equipped"] = [{"item_id": 1002002, "slot": -1}]
        self.assertFalse(operation.reached(operation.observe()))
        self.wear()
        self.assertTrue(operation.reached(operation.observe()))

    def test_delayed_equipment_uses_one_desktop_double_click(self):
        def delayed():
            self.after_click = self.wear

        self.after_click = delayed
        self.assertEqual(
            items.equip(self, 1002001),
            {"item_id": 1002001, "slot": -1, "equipped": True, "changed": True, "bag_slot": 2},
        )
        self.assertEqual(self.inputs, [{"action": "double-click", "x": 160, "y": 266}])

    def test_closed_bag_opens_only_when_needed(self):
        self.closed_bag, self.bag = self.bag, None
        self.after_click = self.wear
        self.assertTrue(items.equip(self, 1002001)["changed"])
        self.assertEqual([action["action"] for action in self.inputs], ["hold", "double-click"])
        self.assertEqual(items.equip(self, 1002001)["slot"], -1)
        self.assertEqual(len(self.inputs), 2)

    def test_equipped_while_selecting_tab_skips_double_click(self):
        self.bag["inventory"]["selected_type"] = 2

        def tab(_, x, y):
            self.bag["inventory"]["selected_type"] = 1
            self.wear()

        self.click.side_effect = tab
        self.assertFalse(items.equip(self, 1002001)["changed"])
        self.click.assert_called_once()

    def test_changed_source_stops_before_double_click(self):
        self.bag["inventory"]["selected_type"] = 2

        def tab(_, x, y):
            self.assertEqual((x, y), (119, 234))
            self.bag["inventory"]["selected_type"] = 1
            self.gear["equipment"]["object_ref"] = "replacement"

        self.click.side_effect = tab
        with self.assertRaises(ClientError) as raised:
            items.equip(self, 1002001)
        self.assertEqual(raised.exception.code, "inventory_changed")
        self.click.assert_called_once()

    def test_unconfirmed_double_click_does_not_retry(self):
        self.root = None
        with (
            patch.object(items, "Catalog") as catalog,
            patch("beidou_pilot.ui_workflow.time.monotonic", side_effect=range(100)),
        ):
            catalog.return_value.equipment_requirements.return_value = {"level": 20}
            with self.assertRaises(ClientError) as raised:
                items.equip(self, 1002001)
        self.assertEqual(raised.exception.code, "equip_not_confirmed")
        self.assertEqual(raised.exception.details["requirements"], {"level": 20})
        self.assertEqual(raised.exception.details["workflow"]["attempts"], 1)
        self.assertEqual([action["action"] for action in self.inputs], ["double-click"])
