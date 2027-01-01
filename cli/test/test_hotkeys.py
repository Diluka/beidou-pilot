"""绑定工作流回放：只替代原生观察与键鼠边界。"""

from copy import deepcopy
from itertools import count
import unittest
from unittest.mock import patch

from beidou_pilot import hotkeys
from beidou_pilot.errors import ClientError


class BindingTests(unittest.TestCase):
    def setUp(self):
        self.keys = {
            "unavailable": [],
            "character_id": 1,
            "quickslots_open": True,
            "drag_object": None,
            "origin_x": 10,
            "origin_y": 20,
            "quickslots": [{"key": "Prior", "key_code": 73, "local_x": 30, "local_y": 40}],
            "bindings": [{"key_code": 73, "type": 4, "id": 7}],
        }
        self.status = {"vtables": ["0xb3ba80"], "root_rect": {"left": 300, "top": 400}}
        self.window = {
            "vtables": ["0xb39108"],
            "address": "window",
            "instance_ref": "source",
            "width": 175,
            "height": 289,
            "root_rect": {"left": 100, "top": 200},
            "inventory": {"selected_type": 2, "expanded": False, "first_slot": 1},
            "skills": {"ids": [1], "first_index": 0, "selected_tab": 0, "tab_count": 2},
        }
        self.screen = {
            "unavailable": [],
            "windows": [self.status, self.window],
            "dialog": {
                "focused_window": {"address": "window"},
                "script_dialog_open": False,
                "focused_talk_dialog_open": False,
                "registered_talk_dialog_open": False,
                "keyboard_handler": {"type_name": "CWndMan::IUIMsgHandler"},
            },
        }
        self.item = {"slot": 1, "item_id": 2000000}
        self.actions = []
        self.release = True
        self.effect = None
        self.enterContext(patch("beidou_pilot.ui_workflow.time.monotonic", side_effect=count()))
        self.enterContext(patch("beidou_pilot.ui_workflow.time.sleep"))
        self.click = self.enterContext(patch("beidou_pilot.win32_input.click_root"))

    def read(self, name, *args):
        if name == "ui":
            return deepcopy(self.screen)
        if name == "hotkeys":
            result = deepcopy(self.keys)
            if self.effect:
                self.effect()
                self.effect = None
            return result
        if name == "inventory":
            self.assertEqual(args, ("--type", "2"))
            return {"items": [self.item.copy()], "native_values_valid": True, "unavailable": []}
        if name == "character":
            return {"skills_complete": True, "skills": {"1001004": {"level": 1}}}
        if name == "desktop":
            self.assertEqual(args, ("scroll", "down", "--ticks", "1"))
            self.actions.append("scroll")
            if self.window["vtables"][0] == "0xb39108":
                self.window["inventory"]["first_slot"] += 4
            else:
                self.window["skills"]["first_index"] += 1
            return {}
        self.fail((name, args))

    def desktop(self, actions):
        self.actions.extend(actions)
        if self.window["vtables"][0] == "0xb39108":
            self.keys["bindings"][0].update(type=2, id=2000000)
        else:
            self.keys["bindings"][0].update(type=1, id=1001004)
        self.keys["drag_object"] = {"slot": 1}
        if self.release:
            self.effect = lambda: self.keys.update(drag_object=None)

    def test_bound_without_source_or_input(self):
        self.keys["bindings"][0].update(type=1, id=1001004)
        self.keys["quickslots_open"] = False
        self.assertEqual(
            hotkeys.bind_skill(self, 1001004, "pgup"),
            {"kind": "skill", "id": 1001004, "key": "Prior", "key_code": 73, "changed": False, "bound": True},
        )
        self.click.assert_not_called()
        self.assertEqual(self.actions, [])

    def test_already_bound_leaves_unrelated_drag_untouched(self):
        self.keys["bindings"][0].update(type=2, id=2000000)
        self.keys["drag_object"] = {"slot": 12}
        self.assertFalse(hotkeys.bind_item(self, 2000000, "pgup")["changed"])
        self.assertEqual(self.keys["drag_object"], {"slot": 12})
        self.click.assert_not_called()
        self.assertEqual(self.actions, [])

    def test_drag_follows_target_swapped_during_pre_input_check(self):
        self.keys["quickslots"].append({"key": "Next", "key_code": 81, "local_x": 70, "local_y": 40})
        reads = 0
        read = self.read

        def swap_after_observation(name, *args):
            nonlocal reads
            state = read(name, *args)
            if name == "hotkeys":
                reads += 1
                if reads == 2:
                    prior, next_slot = self.keys["quickslots"]
                    prior["local_x"], next_slot["local_x"] = next_slot["local_x"], prior["local_x"]
                    self.keys["origin_y"] = 25
            return state

        with patch.object(self, "read", side_effect=swap_after_observation):
            self.assertTrue(hotkeys.bind_item(self, 2000000, "pgup")["changed"])
        self.assertEqual(self.actions, [{"action": "drag", "from_x": 124, "from_y": 266, "to_x": 396, "to_y": 481}])

    def test_drag_perform_only_sends_one_gesture_even_when_reached(self):
        self.keys["bindings"][0].update(type=2, id=2000000)
        node = hotkeys._drag_binding(self, self.keys["quickslots"][0], "item", 2000000, lambda: (5, 6), {})
        state = node.observe()
        self.assertTrue(node.reached(state))
        node.perform(state)
        self.click.assert_not_called()
        self.assertEqual(self.actions, [{"action": "drag", "from_x": 5, "from_y": 6, "to_x": 356, "to_y": 476}])

    def test_desktop_error_retains_original_reason_without_replay(self):
        with patch.object(self, "desktop", side_effect=ClientError("backend_failed", "投递失败。")) as drag:
            with self.assertRaises(ClientError) as raised:
                hotkeys.bind_item(self, 2000000, "pgup")
        self.assertEqual(raised.exception.code, "backend_failed")
        self.assertEqual(raised.exception.details["workflow"]["step"], "hotkey_bind")
        drag.assert_called_once()

    def test_native_rejections_before_window_input(self):
        for bind, identifier, reason in (
            (hotkeys.bind_skill, 1001005, "skill_not_learned"),
            (hotkeys.bind_item, 2030000, "native_item_not_bindable"),
        ):
            with self.subTest(reason=reason), self.assertRaises(ClientError) as raised:
                bind(self, identifier, "pgup")
            self.assertEqual(raised.exception.code, reason)
        self.click.assert_not_called()
        self.assertEqual(self.actions, [])

    def test_item_tab_retries_then_scrolls_and_drags_once(self):
        self.window["inventory"]["selected_type"] = 1
        self.item["slot"] = 25

        def click(_, x, y):
            if self.click.call_count == 2:
                self.window["inventory"]["selected_type"] = 2
                self.keys["origin_x"] = 20

        self.click.side_effect = click
        result = hotkeys.bind_item(self, 2000000, "PageUp")
        self.assertEqual(
            result,
            {
                "kind": "item",
                "id": 2000000,
                "key": "Prior",
                "key_code": 73,
                "changed": True,
                "bound": True,
                "previous_type": 4,
                "previous_id": 7,
            },
        )
        self.assertEqual([call.args[1:] for call in self.click.call_args_list], [(154, 234), (154, 234), (250, 290)])
        self.assertEqual(
            self.actions, ["scroll", {"action": "drag", "from_x": 124, "from_y": 436, "to_x": 366, "to_y": 476}]
        )

    def test_skill_open_tab_scroll_and_drag_use_current_page(self):
        self.screen["windows"] = [self.status]
        self.window["vtables"] = ["0xb3b5cc"]

        self.keys["bindings"].append({"key_code": 37, "key": "k", "type": 4, "id": 3})
        self.keys["bindings"][0]["key"] = "Prior"
        original = self.desktop

        def open_skill(actions):
            if actions[0]["action"] == "hold":
                self.assertEqual(actions[0]["keys"], ["k"])
                self.screen["windows"].append(self.window)
            else:
                original(actions)

        def click(_, x, y):
            if (x, y) == (154, 234):
                self.window["skills"].update(selected_tab=1, ids=[1, 2, 3, 4, 5, 1001004])

        self.click.side_effect = click
        self.desktop = open_skill
        result = hotkeys.bind_skill(self, 1001004, "pgup")
        self.assertTrue(result["changed"])
        self.assertEqual(self.screen["windows"].count(self.window), 1)
        self.assertEqual([call.args[1:] for call in self.click.call_args_list], [(154, 234), (200, 330)])
        self.assertEqual(
            self.actions,
            ["scroll", "scroll", {"action": "drag", "from_x": 126, "from_y": 438, "to_x": 356, "to_y": 476}],
        )

    def test_skill_tab_not_confirmed_stops_before_drag(self):
        self.window["vtables"] = ["0xb3b5cc"]
        with self.assertRaises(ClientError) as raised:
            hotkeys.bind_skill(self, 1001004, "pgup")
        self.assertEqual(
            raised.exception.details["workflow"],
            {"step": "skill_tab", "attempts": 2, "reason": "skill_tab_not_confirmed"},
        )
        self.assertEqual(self.click.call_count, 2)
        self.assertEqual(self.actions, [])

    def test_source_replaced_after_tab_no_drag(self):
        self.window["inventory"]["selected_type"] = 1

        def click(_, x, y):
            self.window["inventory"]["selected_type"] = 2
            self.item["item_id"] = 2000001

        self.click.side_effect = click
        with self.assertRaises(ClientError) as raised:
            hotkeys.bind_item(self, 2000000, "pgup")
        self.assertEqual(raised.exception.code, "inventory_changed")
        self.assertEqual(self.actions, [])

    def test_already_bound_after_tab_skips_drag(self):
        self.window["inventory"]["selected_type"] = 1

        def click(_, x, y):
            self.window["inventory"]["selected_type"] = 2
            self.keys["bindings"][0].update(type=2, id=2000000)

        self.click.side_effect = click
        result = hotkeys.bind_item(self, 2000000, "pgup")
        self.assertFalse(result["changed"])
        self.assertNotIn("previous_id", result)
        self.assertEqual(self.actions, [])

    def test_pending_drag_prevents_source_input(self):
        self.keys["drag_object"] = {"slot": 12}
        with self.assertRaises(ClientError) as raised:
            hotkeys.bind_item(self, 2000000, "pgup")
        self.assertEqual(raised.exception.code, "hotkey_drag_pending")
        self.click.assert_not_called()
        self.assertEqual(self.actions, [])

    def test_unchanged_target_after_missed_drop_can_retry_but_changed_target_cannot(self):
        original = self.desktop

        def miss_once(actions):
            if not self.actions:
                self.actions.extend(actions)
                return
            original(actions)

        self.desktop = miss_once
        result = hotkeys.bind_item(self, 2000000, "pgup")
        self.assertTrue(result["changed"])
        self.assertEqual(len(self.actions), 2)
        self.assertFalse(hotkeys.bind_item(self, 2000000, "pgup")["changed"])
        self.assertEqual(len(self.actions), 2)

        def changed(actions):
            self.actions.extend(actions)
            self.keys["bindings"][0].update(type=2, id=2000003)

        self.keys["bindings"][0].update(type=0, id=0)
        self.desktop = changed
        with self.assertRaises(ClientError):
            hotkeys.bind_item(self, 2000000, "pgup")
        self.assertEqual(len(self.actions), 3)

    def test_bound_but_still_dragging_is_not_success(self):
        self.release = False
        with self.assertRaises(ClientError) as raised:
            hotkeys.bind_item(self, 2000000, "pgup")
        self.assertEqual(raised.exception.code, "hotkey_bind_not_confirmed")
        self.assertEqual(raised.exception.details["drag_object"], {"slot": 1})
        self.assertEqual(raised.exception.details["id_after"], 2000000)
        self.assertEqual(raised.exception.details["workflow"]["attempts"], 1)
        self.assertEqual(len(self.actions), 1)
