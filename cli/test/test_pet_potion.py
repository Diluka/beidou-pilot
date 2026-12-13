"""原版宠物药栏：每次只拖一件，取消设置并独立核对商城回图后的两栏。"""

import os
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import cashshop, pet_potion, ui
from beidou_pilot.errors import ClientError


def window(marker, left, top, width, height, buttons=()):
    return dict(
        address=marker,
        instance_ref=marker + ":1",
        vtables=[marker],
        width=width,
        height=height,
        buttons=[dict(control_id=k, enabled=True) for k in buttons],
        root_rect=dict(left=left, top=top, right=left + width, bottom=top + height),
    )


class PetPotionTest(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="dev", BEIDOU_CONTROL_LEASE_CHARACTER_ID="9"))
        self.enterContext(patch.object(pet_potion.time, "sleep"))
        self.enterContext(patch.object(pet_potion.time, "monotonic", side_effect=range(5000)))
        self.spec = {"hp": 30}
        self.catalog = self.enterContext(patch.object(pet_potion, "Catalog")).return_value
        self.catalog.item.return_value = {"spec": self.spec}
        self.state = dict(
            instance_id="i",
            run_id="r",
            pid=10,
            map_id=123,
            ready=True,
            character={"id": 9},
            scene_generation=50,
            scripts=[],
            held_keys=[],
            command={"status": "idle"},
        )
        self.stale = 0
        self.bridge = self.enterContext(patch.object(cashshop, "_bridge")).return_value
        self.bridge.snapshot.side_effect = self.snapshot
        self.backend = Mock()
        self.backend.runtime.character_id = 9
        self.backend.runtime.run_id = "r"
        self.backend.read.side_effect = self.read
        self.backend.desktop.side_effect = self.desktop
        self.enterContext(patch.object(ui, "focus_game"))
        self.tab = self.enterContext(patch.object(ui, "click_window"))
        self.control = self.enterContext(patch.object(ui, "click_control", side_effect=self.click))
        self.enter_shop = self.enterContext(patch.object(cashshop, "open_shop", side_effect=self.enter))
        self.exit_shop = self.enterContext(patch.object(cashshop, "close_shop", side_effect=self.exit))
        self.args = dict(item_id=2010000, slot=1, pet_id=5000020, instance=4, column="hp", previous=0)
        self.hp = dict(inventory_type=2, slot=1, item_id=2010000, quantity=15)
        self.mp = dict(inventory_type=2, slot=2, item_id=2010003, quantity=20)
        self.cash = dict(inventory_type=5, slot=1, item_id=5000020, quantity=None)
        self.pet = dict(slot=1, item_id=5000020, instance="4", active=True)
        self.care = dict(
            inventory_complete=True,
            character_id=9,
            generation=51,
            active_count=1,
            pets=[self.pet],
            login_equipment={"24": 1812002, "25": 1812003},
            login_hp_item=0,
            login_mp_item=0,
        )
        self.refresh = dict(generation=54, login_hp_item=2010000)
        self.equip = window("0xb389e8", 371, 167, 175, 304, [3002])
        self.panel = window("0xb38a70", 543, 290, 177, 181, [2000, 2001, 2002, 2003])
        self.bag = window("0xb39108", 348, 143, 175, 289)
        self.bag["inventory"] = dict(selected_type=2, first_slot=1, expanded=False)
        self.enterContext(patch.object(ui, "open_window", return_value=self.bag))
        self.settings = window("0xb38afc", 813, 296, 299, 365)
        self.settings["vtables"] += ["0xb38ab0", "0xb38aac"]
        self.settings["buttons"] = [
            dict(control_id=k, layout_x=x, layout_y=342, width=47, height=19, enabled=True)
            for k, x in [(1, 194), (2, 244)]
        ]
        self.windows = []
        self.drag_object = None
        self.drags = []
        self.events = []
        self.effect = lambda: self.windows.append(self.settings)

    def snapshot(self):
        if self.stale:
            self.stale -= 1
            raise ClientError("stale_bridge_state", "stale")
        return self.state.copy()

    def read(self, domain, *args):
        data = dict(
            client={"run_id": "r"}, instance_id="i", scene_generation=self.state["scene_generation"], unavailable=[]
        )
        if domain == "character":
            return dict(data, character_id=9, pet_care=self.care)
        if domain == "inventory":
            self.assertEqual(args, ("--type", "2", "--type", "5"))
            return dict(data, native_values_valid=True, items=[self.hp, self.mp, self.cash])
        if domain == "hotkeys":
            return dict(
                data,
                character_id=9,
                drag_object=self.drag_object,
                bindings=[dict(key="e", type=4, id=0), dict(key="i", type=4, id=1)],
            )
        self.assertEqual(domain, "ui")
        return dict(
            data,
            windows=[
                {"vtables": ["0xb3f13c"]},
                window("0xb37bbc", 323, 119, 1280, 23),
                window("0xb3ba80", 323, 261, 1280, 698),
                window("0xafc960", 424, 307, 2, 2),
                window("0xb3aa74", 345, 148, 116, 14),
                window("0xb39d28", 329, 130, 188, 100),
                *self.windows,
            ],
            dialog={"focused_window": self.windows[-1] if self.windows else None},
        )

    def desktop(self, actions):
        action = actions[0]
        if action["action"] == "drag":
            self.assertEqual(actions[1:], [{"action": "wait", "seconds": 0.2}])
            self.drags.append(action)
            self.events.append("drag")
            self.effect()
            return
        key = action["keys"][0]
        self.assertEqual(
            actions, [{"action": "hold", "keys": [key], "seconds": 0.08}, {"action": "wait", "seconds": 0.25}]
        )
        self.events.append(key)
        if key == "i":
            if self.bag in self.windows:
                self.windows.remove(self.bag)
            else:
                self.windows.append(self.bag)
        elif self.equip in self.windows:
            self.windows.clear()
        else:
            self.windows.append(self.equip)

    def click(self, backend, win, control):
        self.events.append(control)
        if control == 3002:
            self.assertIs(win, self.equip)
            self.windows.append(self.panel)
        else:
            self.assertEqual(control, 2)
            self.assertIs(win, self.settings)
            self.windows.remove(self.settings)

    def enter(self, backend):
        self.assertFalse(self.windows)
        self.events.append("enter")
        self.state.update(ready=False, character=None, scene_generation=52)
        self.stale = 1
        return dict(opened=True, already_open=False)

    def exit(self, backend, *, before_exit):
        before_exit(dict(client={"run_id": "r"}, instance_id="i", scene_generation=52))
        self.events.append("exit")
        self.state.update(ready=True, character={"id": 9}, scene_generation=53)
        self.stale = 1
        self.care.update(self.refresh)
        return dict(closed=True, already_closed=False)

    def failed(self, attempted=False):
        with self.assertRaises(ClientError) as raised:
            pet_potion.bind(self.backend, **self.args)
        self.assertEqual(raised.exception.code, "pet_potion_unconfirmed" if attempted else "pet_potion_rejected")
        self.assertEqual(len(self.drags), int(attempted))

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_hp_cancel_settings_and_refresh_despite_transient_stale_read(self):
        self.assertEqual(pet_potion.bind(self.backend, **self.args), dict(status="bound", character_id=9, **self.args))
        self.assertEqual(self.events, ["e", 3002, "i", "drag", 2, "i", "e", "enter", "exit"])
        self.tab.assert_called_once_with(self.backend, self.bag, 54, 34)
        self.assertEqual(self.drags, [dict(action="drag", from_x=372, from_y=209, to_x=605, to_y=317)])

    def test_mp_uses_other_cell_preserving_hp_and_accepts_ratio_recovery(self):
        self.args.update(item_id=2010003, slot=2, column="mp", previous=2000001)
        self.care.update(login_hp_item=2010000, login_mp_item=2000001)
        self.refresh.update(login_mp_item=2010003)
        self.spec.update(mpR=50)
        self.assertEqual(pet_potion.bind(self.backend, **self.args)["status"], "bound")
        self.assertEqual(self.drags, [dict(action="drag", from_x=408, from_y=209, to_x=671, to_y=317)])
        self.assertEqual(self.events.count(2), 1)

    def test_reject_before_window_open(self):
        with patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="unknown"):
            self.failed()
        for data, change in (
            (self.args, dict(previous=2010000)),
            (self.args, dict(previous=2010003)),
            (self.args, dict(column="other")),
            (self.args, dict(slot=25)),
            (self.args, dict(instance=5)),
            (self.state, dict(scripts=[{"status": "running"}])),
            (self.care, dict(login_equipment={"25": 1812002})),
            (self.care, dict(active_count=2)),
            (self.care, dict(login_mp_item=None)),
            (self.care, dict(inventory_complete=False)),
            (self.pet, dict(active=False)),
            (self.cash, dict(slot=3)),
            (self.hp, dict(quantity=None)),
            (self.hp, dict(quantity=0)),
            (self.spec, dict(hp=0, mp=30)),
        ):
            with self.subTest(change=change), patch.dict(data, change):
                self.failed()
        self.drag_object = {"slot": 1}
        self.failed()
        self.backend.desktop.assert_not_called()

    def test_already_open_windows_never_touched(self):
        for original in (self.bag, self.settings, window("0xafe110", 0, 0, 463, 339)):
            self.windows = [original]
            self.failed()
            self.assertEqual(self.windows, [original])
        self.backend.desktop.assert_not_called()

    def test_shifted_panel_obscured_target_or_wrong_tab_rejected(self):
        for obj, change in (
            (self.panel["root_rect"], dict(left=544)),
            (self.bag["root_rect"], dict(left=500, right=675)),
            (self.bag["inventory"], dict(expanded=True)),
            (self.bag["inventory"], dict(selected_type=1)),
        ):
            with self.subTest(change=change), patch.dict(obj, change):
                self.failed()
                self.assertFalse(self.windows)

    def test_map_over_panel_and_tip_over_bag_never_receive_drag(self):
        self.tab.side_effect = lambda *_: self.windows.insert(-1, window("0xb39d28", 550, 290, 180, 120))
        self.failed()
        self.tab.side_effect = lambda *_: self.windows.append(window("0xb3aa74", 360, 200, 120, 22))
        self.failed()
        self.enter_shop.assert_not_called()
        self.enter_shop.assert_not_called()

    def test_recheck_after_open_before_drag(self):
        self.tab.side_effect = lambda *_: self.hp.update(quantity=14)
        self.failed()
        self.assertFalse(self.windows)

    def test_wrong_settings_layout_not_clicked(self):
        self.settings["buttons"][1]["layout_x"] += 1
        self.failed(True)
        self.assertEqual(self.events, ["e", 3002, "i", "drag"])

    def test_missing_settings_does_not_retry_drag(self):
        self.effect = lambda: None
        self.failed(True)
        self.enter_shop.assert_not_called()

    def test_driver_error_is_uncertain_not_retried(self):
        self.effect = Mock(side_effect=ClientError("backend_failed", "unknown"))
        self.failed(True)
        self.enter_shop.assert_not_called()

    def test_pending_drag_after_drop_never_clicks_settings(self):
        def pending():
            self.windows.append(self.settings)
            self.drag_object = {"slot": 1}

        self.effect = pending
        self.failed(True)
        self.assertNotIn(2, self.events)

    def test_other_column_changed_or_no_refresh_or_pet_replaced_is_uncertain(self):
        for change in (
            dict(login_mp_item=2010003),
            dict(login_hp_item=0),
            dict(generation=51),
            dict(pets=[dict(self.pet, instance="5")]),
        ):
            with (
                self.subTest(change=change),
                patch.dict(self.state),
                patch.dict(self.care),
                patch.dict(self.refresh, change),
            ):
                self.failed(True)
                self.drags.clear()

    def test_consumption_is_not_a_binding_receipt(self):
        def consumed():
            self.windows.append(self.settings)
            self.hp["quantity"] -= 1

        self.effect = consumed
        self.failed(True)
