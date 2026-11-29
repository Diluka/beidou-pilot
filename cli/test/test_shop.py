"""普通商店原生交易和后验核对的离线合同。"""

import itertools
import json
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot import shop


def snapshot(**overrides):
    base = {
        "observed_at": "2026-01-01T00:00:00+00:00",
        "source": "test",
        "readonly": True,
        "open": True,
        "window": {
            "address": "0x1000",
            "vtables": ["0xafe110"],
            "width": 300,
            "height": 200,
            "root_rect": {"left": 0, "top": 0, "right": 300, "bottom": 200},
            "buttons": [],
            "type_name": None,
            "game_rect": None,
            "instance_ref": "0x1000:0x10:0x20",
        },
        "npc_id": 11100,
        "buy_items": [
            {
                "index": 0,
                "item_id": 2000000,
                "unit_price": 50,
                "raw_price": 50,
                "bundle_quantity": 1,
                "quantity": 100,
                "inventory_slot": None,
            }
        ],
        "sell_items": [
            {
                "index": 0,
                "item_id": 4000000,
                "unit_price": 10,
                "raw_price": None,
                "bundle_quantity": 1,
                "quantity": 3,
                "inventory_slot": 1,
            }
        ],
        "buy_tab_index": 0,
        "buy_first_index": 0,
        "sell_first_index": 0,
        "buy_selected_index": None,
        "sell_selected_index": None,
        "busy": False,
        "quantity_dialog": None,
        "sell_tab_index": 3,
        "sell_tabs": [],
        "unavailable": [],
        "not_covered": [],
    }
    base.update(overrides)
    return base


class FakeBackend:
    def __init__(self, state, item_id=2000000, quantity=0, mesos=1000, slot=3):
        self.state = state
        self.character = {"mesos": mesos, "mesos_checksum_valid": True}
        self.inventory = {"items": [{"item_id": item_id, "quantity": quantity, "slot": slot}]}
        self.root = Path(".")
        self.name = "beidou"
        self.instance = "test"
        self.paths = SimpleNamespace(bridge=Path("."))

    def read(self, domain, *args):
        if domain == "shop":
            return self.state
        if domain == "character":
            return self.character
        raise AssertionError(f"unexpected domain {domain}")


class FakeBridgeClient:
    state = {
        "ready": True,
        "instance_id": "instance-1",
        "run_id": "run-1",
        "scene_generation": 7,
        "character": {"id": 123},
    }

    def __init__(self, *_args):
        pass

    def snapshot(self):
        return self.state


IDENTITY = {
    "request_id": "0123456789abcdef0123456789abcdef",
    "instance_id": "instance-1",
    "run_id": "run-1",
    "scene_generation": 7,
    "character_id": 123,
    "deadline_ms": 1000,
    "quote": 50,
}


class ShopNativeContract(unittest.TestCase):
    def setUp(self) -> None:
        self.inventory = patch.object(shop, "read_inventory", side_effect=lambda backend, *_: backend.inventory)
        self.bridge = patch.object(shop, "BridgeClient", FakeBridgeClient)
        self.inventory.start()
        self.bridge.start()
        self.addCleanup(self.inventory.stop)
        self.addCleanup(self.bridge.stop)

    def test_native_request_carries_window_identity_and_quote(self) -> None:
        request_id = "0123456789abcdef0123456789abcdef"
        backend = FakeBackend(snapshot())
        with tempfile.TemporaryDirectory() as temporary:
            bridge = Path(temporary)
            backend.paths = SimpleNamespace(bridge=bridge)
            (bridge / f"shop-action-result-{request_id}.json").write_text(
                json.dumps(
                    {
                        "protocol": 1,
                        "request_id": request_id,
                        "status": "sent",
                        "reason": "shop_packet_sent",
                        "quote": 50,
                    }
                )
            )
            with patch.object(shop.uuid, "uuid4", return_value=SimpleNamespace(hex=request_id)):
                identity = shop._native_trade_request(backend, backend.state, "buy", 2000000, 0, 2, 50)
            fields = (bridge / "shop-action.txt").read_text().split()
        self.assertEqual(
            ["instance-1", "run-1", request_id, "7", "123", "4096", "16", "32", "11100", "0"],
            fields[1:11],
        )
        self.assertEqual("2", fields[0])
        self.assertEqual(["2000000", "0", "2", "50", "0"], fields[11:16])
        self.assertEqual(50, identity["quote"])

    def test_filtered_tab_is_bound_to_one_published_request(self) -> None:
        request_id = "0123456789abcdef0123456789abcdef"
        backend = FakeBackend(snapshot(buy_tab_index=1))
        with tempfile.TemporaryDirectory() as temporary:
            bridge = Path(temporary)
            backend.paths = SimpleNamespace(bridge=bridge)
            (bridge / f"shop-action-result-{request_id}.json").write_text(
                json.dumps(
                    {
                        "protocol": 1,
                        "request_id": request_id,
                        "status": "sent",
                        "reason": "shop_packet_sent",
                        "quote": 50,
                    }
                )
            )
            with patch.object(shop.uuid, "uuid4", return_value=SimpleNamespace(hex=request_id)):
                shop._native_trade_request(backend, backend.state, "buy", 2000000, 0, 1, 50)
            self.assertEqual("1", (bridge / "shop-action.txt").read_text().split()[15])

    def test_missing_buy_tab_fails_before_request_publication(self) -> None:
        backend = FakeBackend(snapshot(buy_tab_index=None))
        with patch.object(shop.os, "link") as link, self.assertRaises(shop.ClientError) as error:
            shop._native_trade_request(backend, backend.state, "buy", 2000000, 0, 1, 50)
        self.assertEqual("shop_unavailable", error.exception.code)
        link.assert_not_called()

    def test_buy_uses_one_native_request_and_confirms_wallet_and_inventory(self) -> None:
        backend = FakeBackend(snapshot())

        def dispatch(_backend, _snapshot, direction, item_id, target, count, raw_price):
            self.assertEqual(("buy", 2000000, 0, 2, 50), (direction, item_id, target, count, raw_price))
            backend.inventory = {"items": [{"item_id": 2000000, "quantity": 2, "slot": 3}]}
            backend.character["mesos"] = 900
            return IDENTITY

        with patch.object(shop, "_native_trade_request", side_effect=dispatch) as native:
            result = shop.buy(backend, 2000000, 2)
        native.assert_called_once()
        self.assertTrue(result["completed"] and result["trade_result"])
        self.assertEqual(100, result["actual_total_price"])
        self.assertEqual(IDENTITY["request_id"], result["request_id"])

    def test_purchase_pending_dialog_does_not_publish_or_confirm(self) -> None:
        backend = FakeBackend(snapshot(quantity_dialog={"window": {}, "value": 1}))
        with patch.object(shop, "_native_trade_request") as native, self.assertRaises(shop.ClientError) as error:
            shop.buy(backend, 2000000, 1)
        self.assertEqual("shop_transaction_pending", error.exception.code)
        native.assert_not_called()

    def test_equipment_buy_confirms_single_inventory_and_gold_delta(self) -> None:
        equipment = {
            "index": 1,
            "item_id": 1452001,
            "raw_price": 10000,
            "unit_price": 10000,
            "bundle_quantity": 1,
            "quantity": 1,
            "inventory_slot": None,
        }
        backend = FakeBackend(
            snapshot(buy_tab_index=1, buy_items=[equipment]), item_id=1452001, quantity=0, mesos=20000
        )

        def dispatch(_backend, view, direction, item_id, target, count, raw_price):
            self.assertEqual(
                (1, "buy", 1452001, 1, 1, 10000), (view["buy_tab_index"], direction, item_id, target, count, raw_price)
            )
            backend.inventory = {"items": [{"item_id": 1452001, "quantity": 1, "slot": 3}]}
            backend.character["mesos"] = 10000
            return {**IDENTITY, "quote": 10000}

        with patch.object(shop, "_native_trade_request", side_effect=dispatch) as native:
            result = shop.buy(backend, 1452001, 1)
        native.assert_called_once()
        self.assertTrue(result["completed"] and result["trade_result"])

    def test_sell_uses_inventory_slot_without_ui_selection(self) -> None:
        backend = FakeBackend(snapshot(), item_id=4000000, quantity=3, mesos=1000, slot=1)

        def dispatch(*_args):
            backend.inventory = {"items": [{"item_id": 4000000, "quantity": 1, "slot": 1}]}
            backend.character["mesos"] = 1020
            return {**IDENTITY, "quote": 10}

        with patch.object(shop, "_native_trade_request", side_effect=dispatch) as native:
            result = shop.sell(backend, 4000000, 2, 1)
        self.assertEqual(1, native.call_count)
        self.assertEqual(1, native.call_args.args[4])
        self.assertEqual(2, native.call_args.args[5])
        self.assertEqual(0, native.call_args.args[6])
        self.assertTrue(result["quote_known_before"])
        self.assertEqual(1, result["quantity_after"])
        self.assertEqual(3, result["slot_quantity_before"])
        self.assertEqual(1, result["slot_quantity_after"])
        self.assertTrue(result["slot_quantity_changed"])

    def test_sell_does_not_accept_a_different_stack_decreasing(self) -> None:
        backend = FakeBackend(snapshot(), item_id=4000000, quantity=3, mesos=1000, slot=1)
        backend.inventory = {
            "items": [
                {"item_id": 4000000, "quantity": 3, "slot": 1},
                {"item_id": 4000000, "quantity": 2, "slot": 2},
            ]
        }

        def dispatch(*_args):
            backend.inventory = {"items": [{"item_id": 4000000, "quantity": 3, "slot": 1}]}
            backend.character["mesos"] = 1020
            return {**IDENTITY, "quote": 10}

        with (
            patch.object(shop.time, "monotonic", side_effect=itertools.count(0, 0.5)),
            patch.object(shop.time, "sleep"),
            patch.object(shop, "_native_trade_request", side_effect=dispatch) as native,
        ):
            with self.assertRaises(shop.ClientError) as raised:
                shop.sell(backend, 4000000, 2, 1)
        self.assertEqual("shop_trade_not_confirmed", raised.exception.code)
        self.assertEqual(3, raised.exception.details["slot_quantity_after"])
        native.assert_called_once()

    def test_sell_other_inventory_tab_does_not_require_gui_quote(self) -> None:
        backend = FakeBackend(snapshot(sell_items=[]), item_id=3000000, quantity=2, mesos=1000, slot=4)

        def dispatch(*_args):
            backend.inventory = {"items": [{"item_id": 3000000, "quantity": 1, "slot": 4}]}
            backend.character["mesos"] = 1007
            return {**IDENTITY, "quote": 7}

        with patch.object(shop, "_native_trade_request", side_effect=dispatch):
            result = shop.sell(backend, 3000000, 1, 4)
        self.assertEqual(7, result["shop_quote"])
        self.assertTrue(result["quote_known_before"])
        self.assertEqual(7, result["actual_total_price"])

    def test_equipment_sell_requires_slot_to_clear(self) -> None:
        item = {
            "index": 0,
            "item_id": 1060013,
            "unit_price": 10,
            "raw_price": None,
            "bundle_quantity": 1,
            "quantity": 1,
            "inventory_slot": 3,
        }
        backend = FakeBackend(snapshot(sell_items=[item]), item_id=1060013, quantity=1, slot=3)

        def dispatch(*_args):
            backend.inventory = {"items": []}
            backend.character["mesos"] = 1010
            return {**IDENTITY, "quote": 10}

        with patch.object(shop, "_native_trade_request", side_effect=dispatch):
            result = shop.sell(backend, 1060013, 1, 3)
        self.assertTrue(result["slot_cleared"])

    def test_no_effect_is_unknown_and_never_replayed(self) -> None:
        backend = FakeBackend(snapshot())
        with (
            patch.object(shop.time, "monotonic", side_effect=itertools.count(0, 0.5)),
            patch.object(shop.time, "sleep"),
            patch.object(shop, "_native_trade_request", return_value=IDENTITY) as native,
        ):
            with self.assertRaises(shop.ClientError) as raised:
                shop.buy(backend, 2000000, 1)
        self.assertEqual("shop_trade_not_confirmed", raised.exception.code)
        self.assertEqual("unknown", raised.exception.details["trade_result"])
        native.assert_called_once()

    def test_identity_change_after_send_is_unknown(self) -> None:
        backend = FakeBackend(snapshot())
        changed = {
            "ready": True,
            "instance_id": "instance-1",
            "run_id": "run-2",
            "scene_generation": 8,
            "character": {"id": 123},
        }
        with (
            patch.object(FakeBridgeClient, "state", changed),
            patch.object(shop, "_native_trade_request", return_value=IDENTITY) as native,
        ):
            with self.assertRaises(shop.ClientError) as raised:
                shop.buy(backend, 2000000, 1)
        self.assertEqual("shop_trade_not_confirmed", raised.exception.code)
        self.assertEqual("shop_trade_identity_changed", raised.exception.details["cause"])
        native.assert_called_once()

    def test_rechargeable_item_is_rejected_before_dispatch(self) -> None:
        backend = FakeBackend(snapshot(sell_items=[]), item_id=2070000, quantity=1, slot=1)
        with patch.object(shop, "_native_trade_request") as native:
            with self.assertRaises(shop.ClientError) as raised:
                shop.sell(backend, 2070000, 1, 1)
        self.assertEqual("shop_price_unsupported", raised.exception.code)
        native.assert_not_called()


if __name__ == "__main__":
    unittest.main()
