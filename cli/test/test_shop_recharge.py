"""普通商店充值：按实测 V17 页签、行控件和确认框做离线回放。"""

from copy import deepcopy
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from beidou_pilot import shop_recharge as action
from beidou_pilot.cli import dispatch, parser
from beidou_pilot.errors import ClientError
from test.img_fixture import Real, write_img


def button(control_id, x, y, width):
    return {"control_id": control_id, "layout_x": x, "layout_y": y, "width": width, "height": 19, "enabled": True}


class Store:
    name = "beidou"
    instance = "default"

    def __init__(self, root):
        self.root = root
        self.skills = {}
        self.state = {
            "instance_id": "instance",
            "run_id": "run",
            "pid": 123,
            "scene_generation": 2,
            "ready": True,
            "map_id": 100000102,
            "character": {"id": 8},
            "scripts": [],
            "command": {"status": "idle"},
            "held_keys": [],
        }
        self.cash = 5050000
        self.items = [
            {"slot": i, "inventory_type": 2, "quantity": count, "item_id": 2330000 if i == 2 else 2070000}
            for i, count in enumerate((1, 100, 300, 50, 60, 70, 80, 90, 110), 1)
        ]
        self.tab = 0
        self.buy_tab = 1
        self.offers = [1372002, 1372004, 1382003, 1382005, 1382004, 1322002]
        self.first = 0
        self.selected = -1
        self.modal = None
        self.inputs = []
        self.shop_ref = "original"
        self.quote = {"item_id": 2070000, "slot": 1, "quantity": 1, "capacity": 500, "cost": 156}

    def snapshot(self):
        return deepcopy(self.state)

    def read(self, domain, *args):
        data = self.observe(domain)
        data.update(instance_id="instance", scene_generation=2, client={"run_id": "run"}, unavailable=[])
        return deepcopy(data)

    def observe(self, domain):
        if domain == "observe":
            return {"native_values_valid": True, "character": {"id": 8, "job": 410}}
        if domain == "character":
            return {
                "character_id": 8,
                "mesos": self.cash,
                "mesos_checksum_valid": True,
                "native_values_valid": True,
                "skills_complete": True,
                "skills": self.skills,
            }
        if domain == "inventory":
            return {"items": self.items, "native_values_valid": True, "checksums_valid": True, "capacities": {"2": 24}}
        buttons = [button(2, 142, 15, 70), button(1000, 142, 35, 70), button(1001, 372, 35, 70)]
        rows = []
        if self.tab == 1:
            for i, item in enumerate(self.items):
                rows.append(
                    {
                        "index": i,
                        "inventory_type": 2,
                        "inventory_slot": item["slot"],
                        "item_id": item["item_id"],
                        "quantity": item["quantity"],
                        "unit_price": None,
                        "raw_price": 251,
                    }
                )
            # 故意颠倒按钮枚举顺序。控件编号随可见行变化，物品和选中行仍为绝对索引。
            for offset, row in reversed(list(enumerate(rows[self.first : self.first + 5]))):
                if row["quantity"] not in (500, 800):
                    buttons.append(button(2000 + offset, 404, 127 + offset * 40, 35))
        window = {
            "address": "shop",
            "instance_ref": self.shop_ref,
            "vtables": ["0xafe110", "0xafe0c4", "0xafe0c0"],
            "width": 463,
            "height": 339,
            "root_rect": {"left": 731, "top": 309, "right": 1194, "bottom": 648},
            "buttons": buttons,
        }
        if domain == "shop":
            return {
                "open": True,
                "window": window,
                "npc_id": 1011100,
                "busy": False,
                "quantity_dialog": None,
                "buy_tab_index": self.buy_tab,
                "buy_items": [{"item_id": item} for item in self.offers],
                "sell_tab_index": self.tab,
                "sell_tabs": [{"index": 1, "left": 51, "right": 84}],
                "sell_first_index": self.first,
                "sell_items": rows,
                "sell_selected_index": self.selected,
            }
        if domain == "ui":
            windows = [window] if self.modal is None else [window, self.modal]
            return {
                "windows": windows,
                "dialog": {
                    "focused_window": windows[-1],
                    "script_dialog_open": False,
                    "focused_talk_dialog_open": False,
                    "registered_talk_dialog_open": False,
                    "keyboard_handler": {"type_name": "CCtrlButton::IUIMsgHandler" if self.modal else None},
                },
            }
        raise AssertionError(domain)

    def click_window(self, backend, window, x, y):
        self.inputs.append((x, y))
        if (x, y) == (32, 107):
            self.buy_tab = 0
        elif (x, y) == (301, 107):
            self.tab = 1
        elif (x, y) in ((448, 316), (448, 132)):
            self.first += 1 if y == 316 else -1
        else:
            raise AssertionError((x, y))

    def click_control(self, backend, window, control_id):
        self.inputs.append(control_id)
        if 2000 <= control_id <= 2004:
            self.selected = self.first + control_id - 2000
            self.modal = {
                "address": "question",
                "instance_ref": "new",
                "vtables": ["0xb3bb24", "0xb3bad8", "0xb3bad4"],
                "width": 506,
                "height": 116,
                "root_rect": {"left": 830, "top": 421, "right": 1336, "bottom": 537},
                "buttons": [button(6, 155, 86, 47), button(7, 205, 86, 47)],
            }
        elif control_id == 6 and self.modal:
            self.modal = None
            self.items[self.selected]["quantity"] = self.quote["capacity"]
            self.cash -= self.quote["cost"]
        else:
            raise AssertionError(control_id)


class RechargeTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, {"BEIDOU_WORKBENCH_ENV": "dev"}))
        os.environ.pop("MAPLE_RESOURCES_CONFIG", None)
        self.root = Path(self.enterContext(TemporaryDirectory()))
        self.store = Store(self.root)
        consume = self.root / "Data/Item/Consume"
        self.stars = write_img(consume / "0207.img", {"02070000": {"info": {"slotMax": 500, "unitPrice": Real(0.3)}}})
        self.bullets = write_img(consume / "0233.img", {"02330000": {"info": {"slotMax": 800, "unitPrice": Real(0.3)}}})
        self.enterContext(patch.object(action, "BridgeClient", side_effect=lambda *_: self.store))
        self.enterContext(patch.object(action.ui, "click_window", self.store.click_window))
        self.control = self.enterContext(patch.object(action.ui, "click_control", side_effect=self.store.click_control))

    def test_missing_weapon_only_reveals_all_goods(self):
        with patch.object(action, "require_management") as check:
            result = {}
            action.reveal_equipment(self.store, 1011100, 1372002, result)
            self.assertEqual(result["tab_attempts"], 0)
            action.reveal_equipment(self.store, 1011100, 1372005, result)
            self.assertEqual(result["tab_attempts"], 1)
            self.assertEqual(self.store.buy_tab, 0)
            action.reveal_equipment(self.store, 1011100, 1372005, result)
            self.assertEqual(result["tab_attempts"], 0)
            self.assertEqual(self.store.inputs, [(32, 107)])
            check.assert_called_once()

    def test_missing_weapon_never_clicks_an_unknown_tab_or_without_permission(self):
        for tab, code in ((None, "tab_unknown"), (1, "management_disabled")):
            self.store.buy_tab = tab
            with self.assertRaises(ClientError) as error:
                action.reveal_equipment(self.store, 1011100, 1372005, {})
            self.assertEqual(error.exception.code, code)
        self.assertEqual(self.store.inputs, [])

    def test_open_for_quote_reports_the_existing_shop_even_when_tab_is_blocked(self):
        args = parser().parse_args(["shop", "open", "1372005", "--npc-object-id", "77", "--npc-template-id", "1011100"])
        result = dispatch(self.store, args)
        self.assertTrue(result["opened"] and result["already_open"])
        self.assertEqual(result["quote_error"], "management_disabled")
        self.assertFalse(self.store.inputs)

    def charge(self, **kwargs):
        return action.recharge(self.store, **{"npc_id": 1011100, **self.store.quote, **kwargs})

    def fail_with(self, code, **kwargs):
        with self.assertRaises(ClientError) as error:
            self.charge(**kwargs)
        self.assertEqual(error.exception.code, code, error.exception.details)
        return error.exception.details

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_single_charge_and_receipt(self):
        # 消费栏还有子弹，核价和确认只需要当前飞镖槽的静态属性。
        self.bullets.write_bytes(b"invalid")
        self.assertEqual(
            self.charge(),
            {
                "completed": True,
                "npc_id": 1011100,
                "item_id": 2070000,
                "slot": 1,
                "quantity_before": 1,
                "quantity_after": 500,
                "mesos_before": 5050000,
                "mesos_after": 5049844,
                "character_id": 8,
                "instance_id": "instance",
                "run_id": "run",
                "scene_generation": 2,
            },
        )
        self.assertEqual(self.store.inputs, [(301, 107), 2000, 6])

    def test_scroll_down_uses_relative_button_and_absolute_selection(self):
        self.store.tab = 1
        self.store.quote.update(slot=7, quantity=80, cost=132)
        self.assertEqual(self.charge()["slot"], 7)
        self.assertEqual(self.store.items[0]["quantity"], 1)
        self.assertEqual(self.store.inputs, [(448, 316), (448, 316), 2004, 6])

    def test_recharge_after_etc_sale_in_same_shop(self):
        self.store.tab = 3
        self.store.quote.update(quantity=0, cost=157)
        self.store.items[0]["quantity"] = 0
        self.assertEqual(self.charge()["quantity_after"], 500)
        self.assertEqual(self.store.inputs, [(301, 107), 2000, 6])

    def test_unknown_tab_never_clicks(self):
        self.store.tab = None
        self.fail_with("shop_recharge_rejected")
        self.assertEqual(self.store.inputs, [])

    def test_scroll_up_to_bullet_row(self):
        self.store.tab, self.store.first = 1, 2
        self.store.quote.update(item_id=2330000, slot=2, quantity=100, capacity=800, cost=219)
        self.assertEqual(self.charge()["quantity_after"], 800)
        self.assertEqual(self.store.inputs, [(448, 132), 2000, 6])

    def test_zero_quantity_is_an_occupied_slot(self):
        self.store.quote.update(quantity=0, cost=157)
        self.store.items[0]["quantity"] = 0
        self.assertEqual(self.charge()["quantity_after"], 500)
        self.assertEqual(self.store.inputs, [(301, 107), 2000, 6])

    def test_scroll_stall_does_not_retry(self):
        self.store.tab, self.store.first = 1, 2
        with patch.object(action.ui, "click_window") as click:
            details = self.fail_with("shop_recharge_rejected")
            click.assert_called_once()
            self.assertEqual(
                details["workflow"], {"step": "shop_scroll_row", "attempts": 1, "reason": "scroll_changed"}
            )
        self.control.assert_not_called()

    def test_unknown_partition_never_operates(self):
        with patch.dict(os.environ, {"BEIDOU_WORKBENCH_ENV": "unknown"}):
            self.fail_with("unsupported_capability")
        self.assertEqual(self.store.inputs, [])

    def test_unknown_preexisting_modal_is_not_safe_to_reject(self):
        self.store.click_control(self.store, None, 2000)
        self.store.inputs.clear()
        self.fail_with("shop_recharge_not_confirmed")
        self.assertEqual(self.store.inputs, [])

    def test_prompt_appearing_during_quote_error_is_not_safe_to_reject(self):
        self.store.tab = 1
        observe = self.store.observe

        def unavailable(domain):
            if domain == "inventory":
                self.store.modal = {"address": "other", "vtables": ["unrelated"], "root_rect": None}
                raise ClientError("inventory_unavailable", "原槽未知")
            return observe(domain)

        with patch.object(self.store, "observe", side_effect=unavailable):
            self.fail_with("shop_recharge_not_confirmed")
        self.assertEqual(self.store.inputs, [])

    def test_target_metadata_and_other_stack_integrity_are_both_required(self):
        self.store.tab = 1
        with patch.dict(self.store.items[1], quantity=None):
            self.fail_with("shop_recharge_rejected")
        self.stars.write_bytes(b"invalid")
        self.fail_with("shop_recharge_rejected")
        self.assertEqual(self.store.inputs, [])

    def test_attempted_row_click_with_lost_response_is_never_replayed(self):
        self.store.tab = 1
        self.control.side_effect = ClientError("unknown", "行按钮结果丢失")
        self.fail_with("shop_recharge_not_confirmed")
        self.control.assert_called_once()

    def test_late_question_only_reobserves_original_shop(self):
        self.store.tab = 1
        old = {domain: self.store.read(domain) for domain in ("shop", "ui")}
        read = self.store.read

        def delayed(domain, *args):
            if self.store.inputs == [2000] and domain in old:
                return old.pop(domain)
            return read(domain, *args)

        with (
            patch.object(self.store, "read", side_effect=delayed),
            patch("beidou_pilot.ui_workflow.time.sleep"),
        ):
            self.assertTrue(self.charge()["completed"])
        self.assertFalse(old, "旧帧之后应继续读取，直到目标确认窗出现")
        self.assertEqual(self.store.inputs, [2000, 6])

    def test_missing_question_times_out_without_replaying_row(self):
        self.store.tab = 1
        self.control.side_effect = lambda backend, window, control: self.store.inputs.append(control)
        with (
            patch("beidou_pilot.ui_workflow.time.sleep") as wait,
            patch("beidou_pilot.ui_workflow.time.monotonic", side_effect=lambda: 13 if wait.called else 10),
        ):
            details = self.fail_with("shop_recharge_not_confirmed")
        self.assertEqual(details["cause"], "confirmation_missing")
        self.assertEqual(details["workflow"]["attempts"], 1)
        self.assertEqual(self.store.inputs, [2000])

    def test_confirmation_timeout_does_not_repeat_click(self):
        self.store.tab = 1

        def unchanged(backend, window, control):
            if control == 6:
                self.store.inputs.append(control)
                return
            self.store.click_control(backend, window, control)

        self.control.side_effect = unchanged
        with (
            patch("beidou_pilot.ui_workflow.time.sleep") as wait,
            patch("beidou_pilot.ui_workflow.time.monotonic", side_effect=lambda: 13 if wait.called else 10),
        ):
            details = self.fail_with("shop_recharge_not_confirmed")
        self.assertEqual(
            details["workflow"], {"step": "shop_recharge_confirm", "attempts": 1, "reason": "effect_unknown"}
        )
        self.assertEqual(self.store.inputs, [2000, 6])

    def test_lost_input_receipts_and_late_debit_only_reobserve(self):
        self.store.tab = 1

        def lost(backend, window, control):
            self.store.click_control(backend, window, control)
            if control == 6:
                self.store.cash += self.store.quote["cost"]
            raise ClientError("win32_input_not_confirmed", "未取得输入回执")

        self.control.side_effect = lost
        with patch("beidou_pilot.ui_workflow.time.sleep") as wait:
            wait.side_effect = lambda _: setattr(self.store, "cash", 5049844)
            self.assertEqual(self.charge()["mesos_after"], 5049844)
        self.assertEqual(self.store.inputs, [2000, 6])

    def test_wrong_shop_or_script_busy_does_not_act(self):
        self.fail_with("shop_recharge_not_confirmed", npc_id=123)
        self.store.state["held_keys"] = [12]
        self.fail_with("shop_recharge_not_confirmed")
        self.assertEqual(self.store.inputs, [])

    def test_wrong_quote_raw_sell_price_or_insufficient_mesos(self):
        self.store.tab = 1
        for changes in ({"cost": 251}, {"quantity": 0}, {"capacity": 501}, {"item_id": 2000000}, {"slot": 2}):
            self.fail_with("shop_recharge_rejected", **changes)
        self.store.cash = 155
        self.fail_with("shop_recharge_rejected")
        self.assertEqual(self.store.inputs, [])

    def test_row_control_geometry_must_match(self):
        self.store.tab = 1
        observe = self.store.observe

        def moved(domain):
            data = observe(domain)
            if domain in ("shop", "ui"):
                window = data["window"] if domain == "shop" else data["windows"][0]
                window["buttons"][-1]["layout_y"] += 40
            return data

        with patch.object(self.store, "observe", moved):
            self.fail_with("shop_recharge_rejected")
        self.control.assert_not_called()

    def test_changed_modal_or_selection_prevents_confirmation(self):
        for change in ("controls", "selection", "identity", "quote", "scene", "wallet", "focus", "character", "run"):
            with self.subTest(change=change):
                self.store = Store(self.root)
                self.store.tab = 1

                def changed(*args):
                    self.store.click_control(*args)
                    match change:
                        case "controls":
                            self.store.modal["buttons"][0]["control_id"] = 7
                        case "selection":
                            self.store.selected = 1
                        case "identity":
                            self.store.shop_ref = "replaced"
                        case "quote":
                            self.store.skills["4100000"] = {"level": 1}
                        case "scene":
                            self.store.state["scene_generation"] += 1
                        case "wallet":
                            self.store.cash -= 1
                        case "focus":
                            self.store.modal["vtables"] = ["other"]
                        case "character":
                            self.store.state["character"]["id"] += 1
                        case "run":
                            self.store.state["run_id"] = "other"

                self.control.side_effect = changed
                self.fail_with("shop_recharge_not_confirmed")
                self.assertEqual(self.store.inputs, [2000])

    def test_after_confirmation_wrong_debit_or_other_stack_is_unknown(self):
        for mismatch in ("cash", "other", "partial", "lost"):
            with self.subTest(mismatch=mismatch):
                self.store = Store(self.root)
                self.store.tab = 1

                def changed(backend, window, control):
                    self.store.click_control(backend, window, control)
                    if control == 6:
                        match mismatch:
                            case "cash":
                                self.store.cash -= 1
                            case "other":
                                self.store.items[2]["quantity"] -= 1
                            case "partial":
                                self.store.items[0]["quantity"] = 499
                            case "lost":
                                raise ClientError("unknown", "确认回执丢失")

                self.control.side_effect = changed
                self.fail_with("shop_recharge_not_confirmed")
                self.assertEqual(self.store.inputs, [2000, 6])
