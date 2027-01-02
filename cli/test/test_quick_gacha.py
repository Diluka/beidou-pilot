"""原版 V17 现金栏、百宝券选择窗和背包后验回放；只模拟 GUI 输入和观察边界。"""

from copy import deepcopy
import os
from unittest.mock import patch

from beidou_pilot import quick_gacha as gacha
from beidou_pilot.bridge import BridgeClient
from beidou_pilot.control_lease import CHARACTER_ENV
from beidou_pilot.errors import ClientError
from beidou_pilot.inventory_ui import open_inventory
from beidou_pilot.ui_workflow import Workflow
from .test_quick_service import CLOSED, REQUEST, QuickServiceCase


class TestGacha(QuickServiceCase):
    def setUp(self):
        super().setUp()
        self.enterContext(patch.dict(os.environ, {CHARACTER_ENV: "42", "BEIDOU_HANDOFF_FROM": REQUEST}))
        self.enterContext(patch.object(gacha.time, "sleep"))
        self.enterContext(patch.object(gacha, "_WAIT", 0))
        self.enterContext(patch.object(BridgeClient, "win32_input", side_effect=self.click))
        self.backend.desktop.side_effect = self.desktop
        self.state["character"].update(hp=108, on_ground=True)
        self.handoff = {
            "kind": "agent_operation",
            "character_id": 42,
            "map_id": 100000000,
            "scene_generation": 5,
            "done": True,
            "command_handoff": True,
            "operation": {"kind": "gacha", "pool": 10},
            "resume": {
                "kind": "gacha",
                "pool": 10,
                "count": 3,
                "drawn": 0,
                "tickets_before": 1,
                "expires_ms": 4102444800000,
            },
        }
        self.state["script"] = {
            "id": REQUEST,
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.agent.manager"}],
            "status": "completed",
            "control_released": True,
            "reason": "script_returned",
            "return_reason": "agent_handoff",
            "return_value": self.handoff,
        }
        self.state["scripts"] = [self.state["script"]]
        self.ticket = {"slot": 2, "item_id": 5451000, "inventory_type": 5, "quantity": 1}
        self.items = [self.ticket, {"slot": 1, "item_id": 5000041, "inventory_type": 5, "quantity": None}]
        self.inv = {
            "instance_id": "test",
            "client": {"run_id": "run"},
            "scene_generation": 5,
            "native_values_valid": True,
            "checksums_valid": True,
            "unavailable": [],
            "capacities": {str(i): 96 for i in range(1, 6)},
            "items": self.items,
        }
        self.windows = []
        self.bag = {
            "address": "0xb",
            "instance_ref": "bag",
            "vtables": ["0xb39108"],
            "width": 175,
            "height": 289,
            "root_rect": {"left": 347, "top": 142},
            "inventory": {"selected_type": 2, "expanded": False, "first_slot": 1},
        }
        buttons = [{"control_id": 2000, "layout_x": 227, "layout_y": 8, "width": 12, "height": 12, "enabled": True}]
        for line, ids in enumerate(((1, 2), (3, 4), (10, 5), (6, 9), (7, 8))):
            for col, pool in enumerate(ids):
                buttons.append(
                    {
                        "control_id": 2000 + pool,
                        "layout_x": 15 + col * 113,
                        "layout_y": 113 + line * 21,
                        "width": 103,
                        "height": 18,
                        "enabled": True,
                    }
                )
        self.menu = {
            "address": "0xc",
            "instance_ref": "menu",
            "vtables": ["0xb38f08", "0xb38ebc", "0xb38eb8"],
            "width": 246,
            "height": 235,
            "root_rect": {"left": 840, "top": 361},
            "buttons": buttons,
        }
        self.draws = []
        self.reward = self.equipment

    def read(self, domain, *args):
        if domain == "ui":
            dialog = {
                **CLOSED,
                "keyboard_handler": {"type_name": "CWndMan::IUIMsgHandler"},
                "focused_window": self.windows[-1] if self.windows else None,
            }
            return deepcopy({"windows": self.windows, "unavailable": [], "dialog": dialog})
        if domain == "inventory":
            self.assertEqual(args, ("--type", "1", "--type", "2", "--type", "3", "--type", "4", "--type", "5"))
            return deepcopy(self.inv)
        if domain == "hotkeys":
            return {"bindings": [{"key": "i", "type": 4, "id": 1}], "drag_object": None}
        if domain == "stage":
            return {"game_geometry": {"x": 323, "y": 119}}
        if domain == "desktop":
            self.assertEqual(args, ("scroll", "down", "--ticks", "1"))
            self.bag["inventory"]["first_slot"] += 4
            return {}
        return super().read(domain)

    def desktop(self, actions):
        action = actions[0]
        if action["action"] == "hold":
            self.assertEqual(action["keys"], ["i"])
            if self.windows:
                self.assertEqual(self.windows, [self.bag])
                self.windows.clear()
            else:
                self.windows.append(self.bag)
        else:
            slot = self.bag["inventory"]
            self.assertEqual(slot["selected_type"], 5)
            index = self.ticket["slot"] - slot["first_slot"]
            self.assertTrue(0 <= index < 24)
            self.assertEqual(
                action, {"action": "double-click", "x": 371 + 36 * (index % 4), "y": 208 + 34 * (index // 4)}
            )
            self.windows.append(self.menu)

    def click(self, action, *, x, y, **_):
        self.assertEqual(action, "click")
        if self.windows == [self.bag]:
            if (x, y) == (180, 57):
                self.bag["inventory"]["selected_type"] = 5
            else:
                self.assertIn((x, y), [(44, 35), (174, 113)])
        else:
            self.assertEqual(self.windows.pop(), self.menu)
            if (x, y) == (750, 256):
                return
            self.draws.append((x, y))
            self.reward()

    def equipment(self):
        self.items.remove(self.ticket)
        self.items.append(
            {"inventory_type": 1, "slot": 1, "item_id": 1002121, "quantity": 1, "equipment": {"ordinary": True}}
        )

    def test_open_activation_tab_and_slot_do_not_start_each_other(self):
        flow = Workflow({}, lambda: None)
        opening = flow.ensure(open_inventory(self.backend))
        self.assertEqual(opening.attempts, 1)
        self.assertEqual(self.windows, [self.bag])
        self.assertEqual(self.bag["inventory"]["selected_type"], 2)
        bag = opening.state
        self.assertEqual(flow.ensure(open_inventory(self.backend)).attempts, 0)
        self.assertEqual(flow.ensure(bag.activate()).attempts, 0)
        self.assertEqual(flow.ensure(bag.select_tab(5)).attempts, 1)
        self.assertEqual(self.bag["inventory"]["first_slot"], 1)
        self.assertEqual(flow.ensure(bag.select_tab(5)).attempts, 0)
        self.assertEqual(flow.ensure(bag.reveal_slot(27)).attempts, 1)
        self.assertEqual(flow.ensure(bag.reveal_slot(27)).attempts, 0)
        self.assertEqual(self.backend.desktop.call_count, 1)
        self.assertEqual(self.draws, [])
        self.assertEqual(flow.ensure(bag.close()).attempts, 1)
        self.assertEqual(flow.ensure(bag.close()).attempts, 0)
        self.assertEqual(self.windows, [])

    def test_same_open_operation_can_stop_or_retry_by_workflow_policy(self):
        self.backend.desktop.side_effect = None
        node = open_inventory(self.backend)
        for attempts in (1, 3):
            self.backend.desktop.reset_mock()
            log = {}
            flow = Workflow(log, lambda: None)
            with self.assertRaises(ClientError):
                flow.ensure(node, attempts=attempts)
            self.assertEqual(self.backend.desktop.call_count, attempts)
            self.assertEqual(
                log["workflow"],
                {"step": "inventory_open", "attempts": attempts, "reason": "inventory_toggle_unconfirmed"},
            )
            self.assertEqual(self.draws, [])

    def test_expired_batch_never_opens_inventory(self):
        self.handoff["resume"]["expires_ms"] = 1
        self.assertEqual(gacha.draw(self.backend, 10, REQUEST)["reason"], "gacha_expired")
        self.backend.desktop.assert_not_called()

    def test_single_commit_last_ticket_with_pet_and_duplicate(self):
        result = gacha.draw(self.backend, 10, REQUEST)
        self.assertEqual(result["status"], "drawn", result)
        self.assertEqual((result["request_id"], result["pool"], result["character_id"]), (REQUEST, 10, 42))
        self.assertEqual(
            (result["tickets_before"], result["remaining"], result["item_id"], result["quantity"]), (1, 0, 1002121, 1)
        )
        self.assertEqual(self.windows, [])
        self.assertEqual(gacha.draw(self.backend, 10, REQUEST)["reason"], "duplicate")
        self.assertEqual(self.draws, [(583, 406)])

    def test_old_stack_increment_ignores_changing_drop_ref(self):
        old = {"inventory_type": 4, "slot": 7, "item_id": 4004004, "quantity": 8, "drop_ref": "old"}
        self.items.append(old)
        self.ticket["quantity"] = 3
        self.handoff["resume"]["tickets_before"] = 3

        def receive():
            old.update(quantity=9, drop_ref="new")
            self.ticket["quantity"] -= 1

        self.reward = receive
        result = gacha.draw(self.backend, 10, REQUEST)
        self.assertEqual((result["status"], result["item_id"], result["remaining"]), ("drawn", 4004004, 2))

    def test_scroll_to_ticket_and_add_duplicate_in_new_slot(self):
        self.ticket["slot"] = 27
        self.items.append({"inventory_type": 3, "slot": 1, "item_id": 3010019, "quantity": 1})
        self.items.append({**self.ticket, "slot": 28, "quantity": 2})
        self.handoff["resume"].update(tickets_before=3, pool=5)
        self.handoff["operation"]["pool"] = 5

        def receive():
            self.items.remove(self.ticket)
            self.items.append({"inventory_type": 3, "slot": 2, "item_id": 3010019, "quantity": 1})

        self.reward = receive
        result = gacha.draw(self.backend, 5, REQUEST)
        self.assertEqual((result["status"], result["item_id"], result["remaining"]), ("drawn", 3010019, 2))
        self.assertEqual(self.draws, [(696, 406)])

    def test_each_receiving_bag_must_fit(self):
        for kind in range(1, 5):
            req = str(kind) * 32
            self.state["script"]["id"] = req
            self.items.append({"inventory_type": kind, "slot": 1, "item_id": kind * 1_000_000 + 1, "quantity": 1})
            with (
                self.subTest(kind=kind),
                patch.dict(self.inv["capacities"], {str(kind): 1}),
                patch.dict(os.environ, {"BEIDOU_HANDOFF_FROM": req}),
            ):
                result = gacha.draw(self.backend, 10, req)
                self.assertEqual((result["status"], result["reason"]), ("rejected", "inventory_full"))
        self.backend.desktop.assert_not_called()

    def test_missing_ticket_does_not_open_bag(self):
        self.items.remove(self.ticket)
        self.assertEqual(gacha.draw(self.backend, 10, REQUEST)["reason"], "insufficient_tickets")
        self.backend.desktop.assert_not_called()

    def test_no_handoff_never_opens_bag(self):
        self.state["script"]["return_reason"] = "other"
        self.assertEqual(gacha.draw(self.backend, 10, REQUEST)["reason"], "gacha_handoff_invalid")
        self.backend.desktop.assert_not_called()

    def test_pool_must_match_handoff(self):
        self.assertEqual(gacha.draw(self.backend, 9, REQUEST)["reason"], "gacha_handoff_invalid")
        self.backend.desktop.assert_not_called()

    def test_handoff_tickets_must_match_actual_inventory(self):
        self.handoff["resume"]["tickets_before"] = 99
        self.assertEqual(gacha.draw(self.backend, 10, REQUEST)["reason"], "inventory_changed")
        self.backend.desktop.assert_not_called()

    def test_recent_remote_input_does_not_cancel_explicit_draw_or_bag_cleanup(self):
        (self.options.parent / "remote-input").write_text(str(int(gacha.time.time())))
        result = gacha.draw(self.backend, 10, REQUEST)
        self.assertEqual(result["status"], "drawn", result)
        self.assertEqual(self.draws, [(583, 406)])
        self.assertEqual(self.windows, [])

    def test_existing_menu_only_needs_requested_control(self):
        self.menu["buttons"][1].update(layout_x=99, enabled=False)
        self.windows.append(self.menu)
        self.assertEqual(gacha.draw(self.backend, 10, REQUEST)["status"], "drawn")
        self.backend.desktop.assert_not_called()
        self.assertEqual(self.draws, [(583, 406)])

    def test_menu_behind_bag_with_own_ticket_drag_returns_it_and_activates_menu(self):
        self.ticket["slot"] = 1
        self.bag["root_rect"].update(right=522, bottom=431)
        drag = None

        def read(domain, *args):
            result = self.read(domain, *args)
            if domain == "hotkeys":
                result["drag_object"] = drag
            return result

        def desktop(actions):
            nonlocal drag
            if actions[0]["action"] == "click":
                self.assertEqual(actions, [{"action": "click", "x": 371, "y": 208}])
                self.assertIsNotNone(drag)
                drag = None
                return
            self.desktop(actions)
            if actions[0]["action"] == "double-click":
                self.windows.reverse()
                drag = {"inventory_type": 5, "slot": 1}

        def click(action, *, x, y, **kwargs):
            self.assertIsNone(drag)
            if self.windows == [self.menu, self.bag]:
                self.assertEqual((x, y), (537, 254))
                self.windows.reverse()
                return
            self.click(action, x=x, y=y, **kwargs)

        self.backend.read.side_effect = read
        self.backend.desktop.side_effect = desktop
        with patch.object(BridgeClient, "win32_input", side_effect=click):
            result = gacha.draw(self.backend, 10, REQUEST)
        self.assertEqual(result["status"], "drawn", result)
        self.assertEqual(self.draws, [(583, 406)])
        self.assertEqual(self.windows, [])

    def test_only_requested_button_disabled(self):
        next(b for b in self.menu["buttons"] if b["control_id"] == 2010)["enabled"] = False
        result = gacha.draw(self.backend, 10, REQUEST)
        self.assertEqual((result["status"], result["reason"]), ("rejected", "gacha_layout_changed"))
        self.assertEqual(result["workflow"], {"step": "ticket_draw", "attempts": 1, "reason": "gacha_layout_changed"})
        self.assertEqual(self.draws, [])
        self.assertEqual(self.windows, [])

    def test_retry_open_bag_when_first_key_had_no_effect(self):
        def miss_first_key(actions):
            if self.backend.desktop.call_count > 1:
                self.desktop(actions)

        self.backend.desktop.side_effect = miss_first_key
        result = gacha.draw(self.backend, 10, REQUEST)
        self.assertEqual(result["status"], "drawn", result)
        self.assertEqual(len(self.draws), 1)
        self.assertEqual(self.windows, [])

    def test_existing_cash_page_skips_toggles_and_only_retries_missing_menu(self):
        self.windows.append(self.bag)
        self.bag["inventory"]["selected_type"] = 5

        def missed_once(actions):
            self.assertEqual(actions[0]["action"], "double-click")
            if self.backend.desktop.call_count == 2:
                self.desktop(actions)

        self.backend.desktop.side_effect = missed_once
        self.assertEqual(gacha.draw(self.backend, 10, REQUEST)["status"], "drawn")
        self.assertEqual(self.backend.desktop.call_count, 2)
        self.assertEqual(self.draws, [(583, 406)])
        self.assertEqual(self.windows, [self.bag])

    def test_retry_tab_only_if_still_not_selected(self):
        self.windows.append(self.bag)
        tabs = []

        def click(action, *, x, y, **kwargs):
            if (x, y) == (180, 57):
                tabs.append((x, y))
                if len(tabs) == 1:
                    return
            self.click(action, x=x, y=y, **kwargs)

        with patch.object(BridgeClient, "win32_input", side_effect=click):
            self.assertEqual(gacha.draw(self.backend, 10, REQUEST)["status"], "drawn")
        self.assertEqual(len(tabs), 2)
        self.assertEqual(self.windows, [self.bag])
        self.assertEqual(len(self.draws), 1)

    def test_changed_inventory_on_menu_closes_only_owned_windows(self):
        def change(actions):
            self.desktop(actions)
            if actions[0]["action"] == "double-click":
                self.ticket["quantity"] = 2

        self.backend.desktop.side_effect = change
        result = gacha.draw(self.backend, 10, REQUEST)
        self.assertEqual((result["status"], result["reason"]), ("rejected", "inventory_changed"))
        self.assertEqual(self.draws, [])
        self.assertEqual(self.windows, [])

    def test_inventory_from_another_instance_cannot_authorize_use(self):
        self.inv["instance_id"] = "other"
        result = gacha.draw(self.backend, 10, REQUEST)
        self.assertEqual((result["status"], result["reason"]), ("rejected", "inventory_unavailable"))
        self.backend.desktop.assert_not_called()

    def test_input_without_workflow_is_rejected(self):
        del os.environ["BEIDOU_HANDOFF_FROM"]
        self.assertEqual(gacha.draw(self.backend, 10, REQUEST)["reason"], "gacha_handoff_invalid")
        self.backend.desktop.assert_not_called()

    def test_delayed_prize_after_debit_only_polls_the_inventory(self):
        self.reward = lambda: self.items.remove(self.ticket)

        def arrive(_seconds):
            if self.draws:
                self.items.append({"inventory_type": 2, "slot": 1, "item_id": 2044901, "quantity": 1})

        with patch.object(gacha, "_WAIT", 2), patch.object(gacha.time, "sleep", side_effect=arrive):
            result = gacha.draw(self.backend, 10, REQUEST)
        self.assertEqual((result["status"], result["item_id"]), ("drawn", 2044901))
        self.assertEqual(len(self.draws), 1)

    def test_ticket_debited_without_prize_does_not_replay(self):
        self.reward = lambda: self.items.remove(self.ticket)
        result = gacha.draw(self.backend, 10, REQUEST)
        self.assertEqual((result["status"], result["remaining"]), ("drawn", 0))
        self.assertNotIn("item_id", result)
        self.assertEqual(gacha.draw(self.backend, 10, REQUEST)["status"], "unknown")
        self.assertEqual(len(self.draws), 1)

    def test_ambiguous_increase_counts_ticket_but_does_not_guess_prize(self):
        def receive():
            self.equipment()
            self.items.append({"inventory_type": 2, "slot": 1, "item_id": 2000000, "quantity": 1})

        self.reward = receive
        result = gacha.draw(self.backend, 10, REQUEST)
        self.assertEqual(result["status"], "drawn")
        self.assertNotIn("item_id", result)
        self.assertEqual(len(self.draws), 1)

    def test_lost_click_reply_and_simultaneous_potion_consumption_still_count(self):
        potion = {"inventory_type": 2, "slot": 4, "item_id": 2000000, "quantity": 20}
        self.items.append(potion)

        def receive():
            self.equipment()
            potion["quantity"] -= 1
            raise ClientError("win32_input_not_confirmed", "回执丢失")

        self.reward = receive
        result = gacha.draw(self.backend, 10, REQUEST)
        self.assertEqual((result["status"], result["item_id"]), ("drawn", 1002121))
        self.assertEqual(len(self.draws), 1)

    def test_lost_click_reply_does_not_replay(self):
        def receive():
            raise ClientError("win32_input_not_confirmed", "回执丢失")

        self.reward = receive
        self.assertEqual(gacha.draw(self.backend, 10, REQUEST)["status"], "unknown")
        self.assertEqual(len(self.draws), 1)
