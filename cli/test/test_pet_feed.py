"""开发服背包喂食：只双击一次，库存和原出战实例的饱满度必须分别确认。"""

import os
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import pet_feed, ui
from beidou_pilot.errors import ClientError


class FeedTest(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="dev"))
        self.enterContext(patch.object(pet_feed.time, "sleep"))
        self.enterContext(patch.object(pet_feed.time, "monotonic", side_effect=range(1000)))
        self.idle = self.enterContext(patch.object(pet_feed, "require_input_idle"))
        self.owner = self.enterContext(patch.object(pet_feed, "require_workflow_character"))
        self.bridge = self.enterContext(patch.object(pet_feed, "BridgeClient")).return_value
        self.bridge.snapshot.return_value = {
            "ready": True,
            "character": {"id": 6},
            "instance_id": "i",
            "run_id": "r",
            "scene_generation": 2,
            "map_id": 123,
            "pid": 12,
        }
        self.args = dict(item_id=2120000, slot=10, pet_id=5000003, instance=3, fullness=31, before=198)
        self.food = dict(inventory_type=2, slot=10, item_id=2120000, quantity=198)
        self.cash = dict(inventory_type=5, slot=1, item_id=5000003, quantity=None)
        self.items = [self.food, self.cash]
        self.pet = dict(slot=1, item_id=5000003, instance="3", active=True, fullness=31)
        self.care = dict(character_id=6, generation=3, active_count=1, inventory_complete=True, pets=[self.pet])
        self.view = dict(selected_type=2, expanded=False, first_slot=1)
        self.bag = dict(
            instance_ref="inventory",
            vtables=["0xb39108"],
            address="a",
            width=175,
            height=289,
            inventory=self.view,
            root_rect={"left": 10, "top": 20},
        )
        self.windows = []
        self.focus = self.bag
        self.backend = Mock()
        self.backend.read.side_effect = self.read
        self.backend.desktop.side_effect = self.input
        self.enterContext(patch.object(ui, "focus_game"))
        self.enterContext(patch.object(ui, "open_window", return_value=self.bag))
        self.tab = self.enterContext(patch.object(ui, "click_window"))
        self.clicks = []
        self.effect = self.fed

    def read(self, domain, *args):
        data = dict(
            instance_id="i", scene_generation=2, client={"run_id": "r"}, unavailable=[], native_values_valid=True
        )
        if domain == "inventory":
            self.assertEqual(args, ("--type", "2", "--type", "5"))
            return dict(data, items=self.items)
        if domain == "character":
            return dict(data, character_id=6, pet_care=self.care)
        if domain == "hotkeys":
            return dict(data, bindings=[{"key": "i", "id": 1, "type": 4}])
        self.assertEqual(domain, "ui")
        return dict(data, windows=self.windows, dialog={"focused_window": self.focus})

    def fed(self):
        self.food["quantity"] -= 1
        self.pet["fullness"] = 61

    def input(self, actions):
        if actions[0]["action"] == "double-click":
            self.assertEqual(len(actions), 1)
            self.clicks.append(actions[0])
            self.effect()
        else:
            self.assertEqual(
                actions, [{"action": "hold", "keys": ["i"], "seconds": 0.08}, {"action": "wait", "seconds": 0.25}]
            )
            self.windows = [] if self.windows else [self.bag]

    def failed(self, attempted=False):
        with self.assertRaises(ClientError) as raised:
            pet_feed.feed(self.backend, **self.args)
        self.assertEqual(raised.exception.code, "pet_feed_unconfirmed" if attempted else "pet_feed_rejected")
        self.assertEqual(len(self.clicks), int(attempted))

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_calibrated_food_and_pet(self):
        self.assertEqual(
            pet_feed.feed(self.backend, **self.args),
            dict(
                status="fed",
                character_id=6,
                pet_id=5000003,
                instance=3,
                before=198,
                after=197,
                fullness_before=31,
                fullness_after=61,
            ),
        )
        self.owner.assert_called_once_with(6)
        self.idle.assert_called_with(self.bridge, "i", "r")
        self.tab.assert_called_once_with(self.backend, self.bag, 54, 34)
        self.assertEqual(self.clicks, [{"action": "double-click", "x": 70, "y": 154}])
        self.assertFalse(self.windows)

    def test_only_unique_lowest_before_click_and_last_piece_in_stack(self):
        self.food["quantity"] = 1
        self.items.extend([dict(self.food, slot=11, quantity=197), dict(self.cash, slot=2)])
        self.care["active_count"] = 2
        self.care["pets"].append(dict(self.pet, instance="4", slot=2, fullness=45))
        self.view["first_slot"] = 9

        def change():
            self.items.remove(self.food)
            self.pet["fullness"] = 61

        self.effect = change
        self.assertEqual(pet_feed.feed(self.backend, **self.args)["after"], 197)
        self.assertEqual(self.clicks, [{"action": "double-click", "x": 70, "y": 86}])

    def test_no_input_on_unknown_partition_or_busy_client_or_wrong_owner(self):
        with patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="unknown"):
            self.failed()
        self.idle.side_effect = ClientError("input_busy", "busy")
        self.failed()
        self.idle.side_effect = None
        self.owner.side_effect = ClientError("character_changed", "changed")
        self.failed()
        self.backend.desktop.assert_not_called()

    def test_unknown_or_stale_food_and_pet_do_not_open_inventory(self):
        for obj, changes in (
            (self.args, dict(item_id=2000000)),
            (self.food, dict(slot=11)),
            (self.food, dict(quantity=None)),
            (self.food, dict(quantity=199)),
            (self.pet, dict(fullness=32)),
            (self.pet, dict(active=False)),
            (self.pet, dict(instance="4")),
            (self.pet, dict(instance=3)),
            (self.cash, dict(slot=2)),
            (self.care, dict(inventory_complete=False)),
            (self.care, dict(active_count=None)),
            (self.care, dict(character_id=7)),
        ):
            with self.subTest(changes=changes), patch.dict(obj, changes):
                self.failed()
        self.args["fullness"] = self.pet["fullness"] = 70
        self.failed()
        self.backend.desktop.assert_not_called()

    def test_tied_or_lower_other_pet(self):
        self.items.append(dict(self.cash, slot=2))
        self.care["active_count"] = 2
        for value in (31, 30, None):
            self.care["pets"] = [self.pet, dict(self.pet, slot=2, instance="4", fullness=value)]
            self.failed()
        self.backend.desktop.assert_not_called()

    def test_window_already_open_is_untouched(self):
        self.windows = [self.bag]
        self.failed()
        self.backend.desktop.assert_not_called()
        self.assertEqual(self.windows, [self.bag])

    def test_duplicate_serial_cannot_identify_which_pet_is_active(self):
        self.items.append(dict(self.cash, slot=2))
        self.care["pets"].insert(0, dict(self.pet, slot=2, active=False))
        self.failed()
        self.backend.desktop.assert_not_called()

    def test_focus_change_during_cleanup_does_not_toggle_foreign_bag(self):
        def replace(_):
            if self.clicks:
                self.windows = [dict(self.bag, instance_ref="other")]

        ui.focus_game.side_effect = replace
        self.failed(attempted=True)
        self.assertEqual(self.backend.desktop.call_count, 2)

    def test_focus_view_and_facts_checked_again_after_opening(self):
        for change in (dict(selected_type=5), dict(expanded=True), dict(first_slot=13)):
            with patch.dict(self.view, change):
                self.failed()
                self.assertFalse(self.windows)
        self.focus = dict(self.bag, address="other")
        self.failed()
        self.focus = self.bag
        self.tab.side_effect = lambda *_: self.pet.update(fullness=32)
        self.failed()
        self.assertFalse(self.windows)

    def test_window_replaced_after_tab_is_not_closed(self):
        self.tab.side_effect = lambda *_: self.windows.append(dict(self.bag, instance_ref="other"))
        self.failed()
        self.assertEqual(self.backend.desktop.call_count, 1)

    def test_stale_ui_observation_is_rejected_even_if_window_matches(self):
        def stale(domain, *args):
            data = self.read(domain, *args)
            if domain == "ui":
                data["scene_generation"] = 1
            return data

        self.backend.read.side_effect = stale
        self.failed()
        self.assertFalse(self.windows)

    def test_delayed_fullness_only_repeats_observation(self):
        self.effect = lambda: self.food.update(quantity=197)
        pet_feed.time.sleep.side_effect = lambda _: self.pet.update(fullness=61)
        self.assertEqual(pet_feed.feed(self.backend, **self.args)["fullness_after"], 61)
        self.assertEqual(len(self.clicks), 1)

    def test_post_click_ambiguity_never_replays(self):
        for change in (
            lambda: self.food.update(quantity=197),
            lambda: self.pet.update(fullness=61),
            lambda: (self.fed(), self.food.update(quantity=196)),
            lambda: (self.fed(), self.pet.update(instance="4")),
            lambda: (self.fed(), self.care.update(generation=4)),
            Mock(side_effect=ClientError("backend_failed", "unknown")),
        ):
            with self.subTest(change=change), patch.dict(self.food), patch.dict(self.pet), patch.dict(self.care):
                self.effect = change
                self.clicks.clear()
                self.failed(attempted=True)
                self.assertFalse(self.windows)

    def test_scene_change_after_click_does_not_close_another_scenes_bag(self):
        self.effect = lambda: setattr(
            self.bridge.snapshot, "return_value", dict(self.bridge.snapshot.return_value, scene_generation=3)
        )
        self.failed(attempted=True)
        self.assertEqual(self.backend.desktop.call_count, 2)
