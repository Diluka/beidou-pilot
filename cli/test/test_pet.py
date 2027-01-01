"""登录单宠原版界面：状态未知、指示变化或已有宠物均不能反复双击。"""

import os
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import pet
from beidou_pilot.errors import ClientError


class PetTest(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="dev"))
        self.enterContext(patch.object(pet, "require_input_idle"))
        self.enterContext(patch.object(pet, "require_workflow_character"))
        self.enterContext(patch.object(pet.time, "sleep"))
        self.enterContext(patch.object(pet.time, "monotonic", side_effect=range(1000)))
        bridge = self.enterContext(patch.object(pet, "BridgeClient")).return_value
        bridge.snapshot.return_value = {
            "ready": True,
            "character": {"id": 6},
            "instance_id": "i",
            "run_id": "r",
            "scene_generation": 2,
            "map_id": 123,
            "pid": 12,
        }
        self.pets = [{"inventory_type": 5, "item_id": 5000003, "slot": 1}]
        self.enterContext(
            patch.object(
                pet,
                "read_inventory",
                return_value={"checksums_valid": True, "scene_generation": 2, "instance_id": "i", "items": self.pets},
            )
        )
        self.backend = Mock()
        self.backend.read.return_value = {
            "bindings": [{"key": "i", "type": 4, "id": 1}, {"key": "e", "type": 4, "id": 0}]
        }
        self.backend.desktop.side_effect = self.input
        self.bag = {
            "instance_ref": "inventory",
            "width": 175,
            "height": 289,
            "address": "a",
            "vtables": [pet._BAG],
            "inventory": {"selected_type": 5, "expanded": False, "first_slot": 1},
            "root_rect": {"left": 10, "top": 20},
        }
        self.windows = {}
        self.clicks = 0
        self.enterContext(patch.object(pet, "_window", side_effect=lambda b, marker: self.windows.get(marker)))
        self.ui = pet.ui
        self.enterContext(patch.object(self.ui, "game_focused", return_value=True))
        self.enterContext(patch.object(self.ui, "click_window"))
        self.enterContext(patch.object(self.ui, "read_ui"))
        self.ui.read_ui.side_effect = lambda _: {
            "windows": [self.bag] if pet._BAG in self.windows else [],
            "dialog": {"focused_window": {"address": "a"}},
        }
        self.indicator = self.enterContext(patch.object(pet, "_indicator", return_value=False))

    def input(self, actions):
        action = actions[0]
        if action["action"] == "double-click":
            self.clicks += 1
            self.assertEqual((action["x"], action["y"]), (34, 86))
        elif action["keys"] == ["e"]:
            if self.windows:
                self.windows.clear()
            else:
                self.windows[pet._EQUIP] = {"instance_ref": "e", "root_rect": {"right": 546, "bottom": 471}}
                self.windows[pet._PANEL] = {
                    "buttons": [{"control_id": i} for i in range(2000, 2004)],
                    "root_rect": {"left": 393, "top": 290, "bottom": 471},
                }
        elif pet._BAG in self.windows:
            self.windows.pop(pet._BAG)
        else:
            self.windows[pet._BAG] = self.bag

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_single_click_then_verify(self):
        self.indicator.side_effect = lambda panel: self.clicks == 1
        result = pet.inspect_pet(self.backend, 5000003, 1, summon=True)
        self.assertEqual((result["status"], self.clicks, self.windows), ("active", 1, {}))

    def test_check_never_toggles(self):
        self.assertEqual(pet.inspect_pet(self.backend, 5000003, 1, summon=False)["status"], "stored")
        self.assertEqual(self.indicator.call_args.args[0]["root_rect"]["left"], 543)
        self.assertEqual(self.clicks, 0)

    def test_active_or_unknown_never_toggles(self):
        for value, reason in ((True, "active"), (None, "unconfirmed")):
            self.indicator.return_value = value
            self.assertEqual(pet.inspect_pet(self.backend, 5000003, 1, summon=True)["status"], reason)
            self.assertFalse(self.windows)
            self.assertEqual(self.clicks, 0)

    def test_unknown_after_summon_is_not_replayed(self):
        result = pet.inspect_pet(self.backend, 5000003, 1, summon=True)
        self.assertEqual(result["status"], "unconfirmed")
        self.assertEqual(result["workflow"], {"step": "pet_summon", "attempts": 1, "reason": "pet_summon_unconfirmed"})
        self.assertEqual(self.clicks, 1)

    def native(self, active):
        self.backend.read.return_value.update(
            instance_id="i",
            scene_generation=2,
            pet_care={
                "character_id": 6,
                "inventory_complete": True,
                "active_count": int(active),
                "pets": [dict(self.pets[0], instance="7", active=active)],
            },
        )

    def test_native_check_and_active_summon_need_no_window(self):
        for active, summon in ((False, False), (True, True)):
            self.native(active)
            result = pet.inspect_pet(self.backend, 5000003, 1, summon=summon)
            self.assertEqual(result["status"], "active" if active else "stored")
            self.assertFalse(result["changed"])
        self.backend.desktop.assert_not_called()
        self.ui.click_window.assert_not_called()
        self.indicator.assert_not_called()

    def test_native_incomplete_never_falls_back_to_visual_or_toggles(self):
        self.native(False)
        self.backend.read.return_value["pet_care"]["inventory_complete"] = False
        result = pet.inspect_pet(self.backend, 5000003, 1, summon=True)
        self.assertEqual(result["status"], "unconfirmed")
        self.assertEqual(result["workflow"]["attempts"], 0)
        self.backend.desktop.assert_not_called()
        self.indicator.assert_not_called()

    def test_native_summon_only_opens_bag_and_waits_on_missing_ack(self):
        self.native(False)

        def input(actions):
            self.input(actions)
            if actions[0]["action"] == "double-click":
                raise ClientError("win32_input_not_confirmed", "unknown")

        self.backend.desktop.side_effect = input
        pet.time.sleep.side_effect = lambda _: self.clicks and self.native(True)
        result = pet.inspect_pet(self.backend, 5000003, 1, summon=True, instance=7)
        self.assertEqual((result["status"], result["changed"], self.clicks), ("active", True, 1))
        self.assertEqual(self.backend.desktop.call_count, 3)
        self.ui.click_window.assert_not_called()
        self.indicator.assert_not_called()

    def test_original_instance_is_bound_before_opening_bag(self):
        self.native(False)

        def replace(actions):
            self.input(actions)
            self.backend.read.return_value["pet_care"]["pets"][0]["instance"] = "8"

        self.backend.desktop.side_effect = replace
        with self.assertRaises(ClientError) as raised:
            pet.inspect_pet(self.backend, 5000003, 1, summon=True)
        self.assertEqual(raised.exception.code, "pet_state_changed")
        self.assertEqual(self.clicks, 0)
        self.assertFalse(self.windows)

    def test_already_active_at_last_check_skips_double_click(self):
        self.native(False)

        def activate(actions):
            self.input(actions)
            self.native(True)

        self.backend.desktop.side_effect = activate
        result = pet.inspect_pet(self.backend, 5000003, 1, summon=True)
        self.assertEqual((result["status"], result["changed"], self.clicks), ("active", False, 0))
        self.assertFalse(self.windows)

    def test_scroll_back_to_original_cash_slot_and_verify_before_one_click(self):
        self.bag["inventory"]["first_slot"] = 5
        self.indicator.side_effect = lambda _: self.clicks == 1
        keys = self.backend.read.return_value

        def read(domain, *args):
            if domain == "desktop":
                self.assertEqual(args, ("scroll", "up", "--ticks", "1"))
                self.assertEqual(self.clicks, 0)
                self.bag["inventory"]["first_slot"] = 1
            return keys

        self.backend.read.side_effect = read
        self.assertEqual(pet.inspect_pet(self.backend, 5000003, 1, summon=True)["status"], "active")
        self.assertEqual(self.clicks, 1)

    def test_cash_slot_rejects_no_scroll_progress_and_foreign_focus(self):
        self.bag["inventory"]["first_slot"] = 5
        with self.assertRaises(ClientError) as raised:
            pet.inspect_pet(self.backend, 5000003, 1, summon=True)
        self.assertEqual(raised.exception.details["cause"], "scroll_unconfirmed")
        self.assertEqual(raised.exception.details["workflow"]["step"], "pet_cash_scroll")
        self.bag["inventory"]["first_slot"] = 1
        self.ui.read_ui.side_effect = lambda _: {
            "windows": list(self.windows.values())[-1:] if pet._BAG in self.windows else [],
            "dialog": {"focused_window": {"address": "other", "vtables": ["other"]}},
        }
        with self.assertRaises(ClientError) as raised:
            pet.inspect_pet(self.backend, 5000003, 1, summon=True)
        self.assertEqual(raised.exception.details["cause"], "focus_changed")
        self.assertEqual(self.clicks, 0)

    def test_tab_change_can_return_focus_to_scene_before_summon(self):
        self.bag["inventory"]["selected_type"] = 1
        focus = {"address": "a"}
        self.ui.read_ui.side_effect = lambda _: {
            "windows": [self.bag] if pet._BAG in self.windows else [],
            "dialog": {"focused_window": focus, "keyboard_handler": {"type_name": "CWndMan::IUIMsgHandler"}},
        }

        def click(backend, win, x, y):
            if (x, y) == (155, 34):
                self.bag["inventory"]["selected_type"] = 5
                focus.update(address="scene", vtables=["0xb3f13c"])
            else:
                self.assertEqual((x, y), (20, 12))
                focus.update(address="a", vtables=[pet._BAG])

        self.ui.click_window.side_effect = click
        self.indicator.side_effect = lambda _: self.clicks == 1
        self.assertEqual(pet.inspect_pet(self.backend, 5000003, 1, summon=True)["status"], "active")
        self.assertEqual(self.clicks, 1)

    def test_cash_page_changed_after_verifying_pet_never_clicks(self):
        def observe(panel):
            if self.indicator.call_count == 3:
                self.bag["inventory"]["first_slot"] = 5
            return False

        self.indicator.side_effect = observe
        with self.assertRaises(ClientError) as raised:
            pet.inspect_pet(self.backend, 5000003, 1, summon=True)
        self.assertEqual(raised.exception.details["cause"], "slot_changed")
        self.assertEqual(self.clicks, 0)

    def test_two_pets_or_changed_slot_never_open_windows(self):
        self.pets.append(dict(self.pets[0], slot=2))
        with self.assertRaises(ClientError):
            pet.inspect_pet(self.backend, 5000003, 1, summon=True)
        self.backend.desktop.assert_not_called()

    def test_expected_instance_must_match_even_on_first_read(self):
        result = pet.inspect_pet(self.backend, 5000003, 1, summon=True, instance=6)
        self.assertEqual(result["status"], "unconfirmed")  # 旧桥没有实例，不能退回图像判定。
        self.backend.read.return_value.update(
            instance_id="i",
            scene_generation=2,
            pet_care={
                "character_id": 6,
                "inventory_complete": True,
                "active_count": 0,
                "pets": [dict(self.pets[0], instance="7", active=False)],
            },
        )
        result = pet.inspect_pet(self.backend, 5000003, 1, summon=True, instance=6)
        self.assertEqual(result["status"], "unconfirmed")
        self.assertEqual(self.clicks, 0)

    def test_foreign_window_refused_before_layout_validation(self):
        self.windows[pet._BAG] = self.bag
        self.bag.pop("instance_ref")
        with self.assertRaises(ClientError) as raised:
            pet.inspect_pet(self.backend, 5000003, 1, summon=True)
        self.assertEqual(raised.exception.code, "pet_window_blocked")
        self.backend.desktop.assert_not_called()

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_only_exact_login_guide_can_be_dismissed(self):
        guide = {
            "npc_id": 9010000,
            "dialog_address": "page1",
            "dialog_type": 0,
            "dialog_open": True,
            "lines": [" 冒险岛ONLINE 基本操作法"],
            "registered_talk_count": 1,
            "focused_talk_dialog_open": True,
            "choices": [],
            "buttons": [{"control_id": 2, "layout_y": 247, "root_rect": {"left": 708, "top": 588}}],
        }
        keys = self.backend.read.return_value
        self.enterContext(patch.dict(os.environ, {pet.TOKEN_ENV: "test"}))
        act = self.enterContext(patch.object(pet.dialogs, "act"))

        def close(backend, command, *, before_dispatch):
            self.assertEqual(command, "end")
            settled = {**guide["buttons"][0], "root_rect": {"left": 710, "top": 590}}
            before_dispatch({**guide, "buttons": [settled]})
            before_dispatch({**guide, "buttons": [{**settled, "uncalibrated_vector_x": 2874}]})

        act.side_effect = close
        self.backend.read.side_effect = [
            {"dialog_open": False},
            guide,
            guide,
            {"registered_talk_count": 0},
            {},
            keys,
            {},
            keys,
        ]
        self.assertEqual(pet.inspect_pet(self.backend, 5000003, 1, summon=False, login=True)["status"], "stored")
        self.backend.read.side_effect = [guide, {"registered_talk_count": 0}]
        pet.check_login_guide(self.backend)
        act.assert_called_once()
        guide["lines"] = ["另一个对话"]
        self.backend.read.side_effect = [guide, guide]
        with self.assertRaises(ClientError) as raised:
            pet.inspect_pet(self.backend, 5000003, 1, summon=False, login=True)
        self.assertEqual(raised.exception.code, "pet_window_blocked")
        self.assertEqual(self.clicks, 0)
