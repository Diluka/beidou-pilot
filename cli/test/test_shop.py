"""普通商店原生交易和后验核对的离线合同。"""

import itertools
import json
import os
from pathlib import Path
from types import SimpleNamespace
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch

from beidou_pilot import shop
from beidou_pilot.bridge import BridgeClient
from beidou_pilot.cli import parser
from beidou_pilot.control_lease import TOKEN_ENV
from test.img_fixture import write_img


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
        self.dialog = {"open": False, "npc_id": None, "unavailable": []}
        self.scene = {"player": {"x": 0, "y": 0}, "npcs": [], "unavailable": []}
        self.ui = {"windows": [{"vtables": ["0x1"]}], "unavailable": []}
        self.root = Path(".")
        self.name = "beidou"
        self.instance = "test"
        self.paths = SimpleNamespace(bridge=Path("."))

    def read(self, domain, *args):
        if domain == "shop":
            return self.state
        if domain == "observe":
            return self.observation
        if domain == "character":
            return self.character
        if domain == "dialog":
            return self.dialog
        if domain == "scene":
            return self.scene
        if domain == "ui":
            return self.ui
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
SUBJECT_FINGERPRINT = "11" * 16
DOMINATOR_FINGERPRINT = "22" * 16


class ShopNativeContract(unittest.TestCase):
    def test_native_lifecycle_protocol_and_transport_contracts(self) -> None:
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as temporary:
            for name in ("native_shop_lifecycle_protocol.cpp", "native_shop_lifecycle_transport.cpp"):
                executable = Path(temporary) / name.removesuffix(".cpp")
                subprocess.run(
                    [
                        "g++",
                        "-std=c++17",
                        "-Wall",
                        "-Wextra",
                        "-Werror",
                        str(root / "beidou-ijl15/tests" / name),
                        "-o",
                        str(executable),
                    ],
                    check=True,
                )
                subprocess.run([str(executable)], check=True)

    def setUp(self) -> None:
        FakeBridgeClient.state = {
            "ready": True,
            "instance_id": "instance-1",
            "run_id": "run-1",
            "scene_generation": 7,
            "character": {"id": 123},
        }
        self.inventory = patch.object(shop, "read_inventory", side_effect=lambda backend, *_, **__: backend.inventory)
        self.bridge = patch.object(shop, "BridgeClient", FakeBridgeClient)
        self.inventory.start()
        self.bridge.start()
        self.addCleanup(self.inventory.stop)
        self.addCleanup(self.bridge.stop)

    def test_lifecycle_source_uses_native_calls_without_graphical_input(self) -> None:
        root = Path(__file__).resolve().parents[2]
        source = (root / "cli/beidou_pilot/shop.py").read_text()
        lifecycle = source[source.index("def open_shop") : source.index("def buy")]
        self.assertNotIn("click_control", lifecycle)
        self.assertNotIn("desktop", lifecycle)
        bridge = (root / "beidou-ijl15/ezorsia/AgentBridge.cpp").read_text()
        self.assertIn("reinterpret_cast<NativeNpcTalk>(0x0095FE9E)", bridge)
        self.assertIn("reinterpret_cast<NativeNpcAddRef>(0x006D9BAD)", bridge)
        self.assertIn("reinterpret_cast<NativeShopButton>(0x00754087)", bridge)
        self.assertIn("NativeShopLifecycleNpcStillMatches(admission)", bridge)
        idle_lane = bridge.index("if (!nativeShopLaneBusy && !tickNpcInvoking && !tickReplyRelease.window) {")
        talk_tick = bridge.index("TickNativeNpcTalk()", idle_lane)
        cashshop_tick = bridge.index("TickCashShop()", talk_tick)
        center_tick = bridge.index("TickScriptCenter()", cashshop_tick)
        win32_tick = bridge.index("TickWin32Input()", center_tick)
        lifecycle_tick = bridge.index("TickNativeShopLifecycle()", win32_tick)
        trade_tick = bridge.index("BeiDouBridge::NativeShopAction::Tick(", lifecycle_tick)
        lane = bridge[talk_tick:trade_tick]
        self.assertIn("npcTalkClaimed ? false : TickCashShop()", lane)
        self.assertIn("(npcTalkClaimed || cashShopClaimed) ? false : TickScriptCenter()", lane)
        self.assertIn("(npcTalkClaimed || cashShopClaimed || scriptCenterClaimed) ? false : TickWin32Input()", lane)
        self.assertIn(": TickNativeShopLifecycle()", lane)
        self.assertIn("if (!npcTalkClaimed && !cashShopClaimed && !scriptCenterClaimed && !win32InputClaimed", lane)
        modal = bridge[trade_tick : bridge.index("BeiDouBridge::NativeSkillUp::Tick(", trade_tick)]
        self.assertEqual(modal.split("} else if (activeNpcTalk) {")[1].strip(), "TickWin32Input(activeNpcTalk);\n    }")

    def test_cli_parses_equipment_sale_guard(self) -> None:
        args = parser().parse_args(
            [
                "shop",
                "sell",
                "1060013",
                "--slot",
                "3",
                "--subject-fingerprint",
                SUBJECT_FINGERPRINT,
                "--dominator-slot",
                "-5",
                "--dominator-fingerprint",
                DOMINATOR_FINGERPRINT,
                "--max-proceeds",
                "12345",
            ]
        )
        self.assertEqual(
            (SUBJECT_FINGERPRINT, -5, DOMINATOR_FINGERPRINT, 12345),
            (args.subject_fingerprint, args.dominator_slot, args.dominator_fingerprint, args.max_proceeds),
        )

    def test_cli_parses_native_shop_open_target(self) -> None:
        args = parser().parse_args(["shop", "open", "--npc-object-id", "77", "--npc-template-id", "11100"])
        self.assertEqual((77, 11100), (args.npc_object_id, args.npc_template_id))

    def test_native_lifecycle_request_carries_open_identity(self) -> None:
        request_id = "0123456789abcdef0123456789abcdef"
        backend = FakeBackend(snapshot(open=False, window=None, npc_id=None))
        with tempfile.TemporaryDirectory() as temporary:
            bridge = Path(temporary)
            backend.paths = SimpleNamespace(bridge=bridge)
            (bridge / f"shop-lifecycle-result-{request_id}.json").write_text(
                json.dumps(
                    {
                        "protocol": 1,
                        "request_id": request_id,
                        "status": "sent",
                        "reason": "shop_open_called",
                    }
                )
            )
            with patch.object(shop.uuid, "uuid4", return_value=SimpleNamespace(hex=request_id)):
                identity = shop._native_lifecycle_request(backend, "open", npc_object_id=77, npc_template_id=11100)
            fields = (bridge / "shop-lifecycle-action.txt").read_text().split()
        self.assertEqual("1", fields[0])
        self.assertEqual(["0", "77", "11100", "0", "0", "0", "0"], fields[6:13])
        self.assertEqual(request_id, identity["request_id"])

    def test_open_uses_native_call_and_confirms_shop_template(self) -> None:
        backend = FakeBackend(snapshot(open=False, window=None, npc_id=None))
        backend.scene["player"] = {"x": -285, "y": 182}
        backend.scene["npcs"] = [{"object_id": 77, "template_id": 11100, "x": -280, "y": 122}]

        def lifecycle(*_args, **_kwargs):
            backend.state = snapshot(npc_id=11100)
            return dict(IDENTITY)

        with patch.object(shop, "_native_lifecycle_request", side_effect=lifecycle) as native:
            result = shop.open_shop(backend, 77, 11100)
        native.assert_called_once_with(backend, "open", npc_object_id=77, npc_template_id=11100)
        self.assertTrue(result["opened"] and result["changed"])

    def test_open_identity_change_after_native_call_is_unknown(self) -> None:
        backend = FakeBackend(snapshot(open=False, window=None, npc_id=None))
        backend.scene["npcs"] = [{"object_id": 77, "template_id": 11100, "x": 20, "y": 0}]

        def lifecycle(*_args, **_kwargs):
            backend.state = snapshot(npc_id=11100)
            FakeBridgeClient.state = {**FakeBridgeClient.state, "scene_generation": 8}
            return dict(IDENTITY)

        with (
            patch.object(shop, "_native_lifecycle_request", side_effect=lifecycle) as native,
            self.assertRaises(shop.ClientError) as raised,
        ):
            shop.open_shop(backend, 77, 11100)
        self.assertEqual("shop_lifecycle_not_confirmed", raised.exception.code)
        self.assertEqual("unknown", raised.exception.details["lifecycle_result"])
        native.assert_called_once()

    def test_open_rejects_host_distance_over_one_hundred_before_publication(self) -> None:
        backend = FakeBackend(snapshot(open=False, window=None, npc_id=None))
        backend.scene["npcs"] = [{"object_id": 77, "template_id": 11100, "x": 101, "y": 0}]
        with patch.object(shop, "_native_lifecycle_request") as native, self.assertRaises(shop.ClientError) as raised:
            shop.open_shop(backend, 77, 11100)
        self.assertEqual("shop_open_npc_out_of_range", raised.exception.code)
        native.assert_not_called()

    def test_open_unknown_is_never_replayed(self) -> None:
        backend = FakeBackend(snapshot(open=False, window=None, npc_id=None))
        backend.scene["npcs"] = [{"object_id": 77, "template_id": 11100, "x": 20, "y": 0}]
        with (
            patch.object(shop, "_native_lifecycle_request", return_value=dict(IDENTITY)) as native,
            patch.object(shop.time, "monotonic", side_effect=[0.0, 3.0]),
            self.assertRaises(shop.ClientError) as raised,
        ):
            shop.open_shop(backend, 77, 11100)
        self.assertEqual("shop_lifecycle_not_confirmed", raised.exception.code)
        native.assert_called_once()

    def test_close_uses_native_handler_and_confirms_closed(self) -> None:
        backend = FakeBackend(snapshot())

        def lifecycle(*_args, **_kwargs):
            backend.state = snapshot(open=False, window=None, npc_id=None)
            return dict(IDENTITY)

        with patch.object(shop, "_native_lifecycle_request", side_effect=lifecycle) as native:
            result = shop.close_shop(backend)
        native.assert_called_once_with(
            backend,
            "close",
            window=0x1000,
            window_token_a=0x10,
            window_token_b=0x20,
            shop_npc=11100,
        )
        self.assertTrue(result["closed"] and result["changed"])

    def test_close_waits_for_fresh_frame_at_publication_and_confirmation(self) -> None:
        backend = FakeBackend(snapshot())
        backend.instance = "default"
        with tempfile.TemporaryDirectory() as temporary:
            bridge = Path(temporary)
            backend.paths = SimpleNamespace(bridge=bridge)
            sent = []
            ages = iter([2, 0, 2, 0, 0])

            def sample(run):
                return {**FakeBridgeClient.state, "observed_at_ms": int((time.time() - next(ages)) * 1000)}

            def publish(source, path):
                sent.append(path.name)
                request = source.read_text().split()[3]
                (bridge / f"shop-lifecycle-result-{request}.json").write_text(
                    json.dumps(
                        {
                            "protocol": 1,
                            "request_id": request,
                            "status": "sent",
                            "reason": "shop_close_called",
                        }
                    )
                )
                backend.state = snapshot(open=False, window=None, npc_id=None)

            with (
                patch.dict(os.environ, {TOKEN_ENV: "fixture"}),
                patch.object(shop, "BridgeClient", BridgeClient),
                patch("beidou_pilot.bridge.load_runtime", return_value=SimpleNamespace(running=True, run_id="run-1")),
                patch.object(BridgeClient, "_read_state", side_effect=sample),
                patch.object(shop.os, "link", side_effect=publish),
            ):
                self.assertTrue(shop.close_shop(backend)["closed"])
            self.assertEqual(sent, ["shop-lifecycle-action.txt"])

    def test_stale_during_close_confirmation_preserves_cause_and_sent_request(self) -> None:
        with (
            patch.object(shop, "_native_lifecycle_request", return_value=IDENTITY) as native,
            patch.object(FakeBridgeClient, "snapshot", side_effect=shop.ClientError("stale_bridge_state", "expired")),
            self.assertRaises(shop.ClientError) as failure,
        ):
            shop.close_shop(FakeBackend(snapshot()))
        native.assert_called_once()
        self.assertEqual(failure.exception.code, "shop_lifecycle_not_confirmed")
        self.assertEqual(failure.exception.details["cause"], "stale_bridge_state")
        self.assertEqual(failure.exception.details["request_id"], IDENTITY["request_id"])

    def test_close_identity_change_after_native_call_is_unknown(self) -> None:
        backend = FakeBackend(snapshot())

        def lifecycle(*_args, **_kwargs):
            backend.state = snapshot(open=False, window=None, npc_id=None)
            FakeBridgeClient.state = {**FakeBridgeClient.state, "character": {"id": 124}}
            return dict(IDENTITY)

        with (
            patch.object(shop, "_native_lifecycle_request", side_effect=lifecycle) as native,
            self.assertRaises(shop.ClientError) as raised,
        ):
            shop.close_shop(backend)
        self.assertEqual("shop_lifecycle_not_confirmed", raised.exception.code)
        self.assertEqual("unknown", raised.exception.details["lifecycle_result"])
        native.assert_called_once()

    def test_close_identity_change_during_independent_ui_confirmation_is_unknown(self) -> None:
        backend = FakeBackend(snapshot())
        original_read = backend.read

        def read(domain, *args):
            if domain == "ui":
                FakeBridgeClient.state = {**FakeBridgeClient.state, "scene_generation": 8}
            return original_read(domain, *args)

        backend.read = read

        def lifecycle(*_args, **_kwargs):
            backend.state = snapshot(open=False, window=None, npc_id=None)
            return dict(IDENTITY)

        with (
            patch.object(shop, "_native_lifecycle_request", side_effect=lifecycle),
            self.assertRaises(shop.ClientError) as raised,
        ):
            shop.close_shop(backend)
        self.assertEqual("shop_lifecycle_not_confirmed", raised.exception.code)
        self.assertEqual("unknown", raised.exception.details["lifecycle_result"])

    def test_close_rejects_quantity_dialog_without_native_fallback(self) -> None:
        backend = FakeBackend(snapshot(quantity_dialog={"window": {}}))
        with patch.object(shop, "_native_lifecycle_request") as native, self.assertRaises(shop.ClientError) as raised:
            shop.close_shop(backend)
        self.assertEqual("shop_quantity_dialog_open", raised.exception.code)
        native.assert_not_called()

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
        self.assertEqual("3", fields[0])
        self.assertEqual(["2000000", "0", "2", "50", "0"], fields[11:16])
        self.assertEqual(["-", "0", "-"], fields[16:19])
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

    def test_guarded_equipment_sale_accepts_same_content_copy(self) -> None:
        request_id = "0123456789abcdef0123456789abcdef"
        backend = FakeBackend(snapshot(), item_id=1060013, quantity=1, slot=3)
        backend.inventory = {
            "items": [
                {
                    "inventory_type": 1,
                    "slot": 3,
                    "item_id": 1060013,
                    "quantity": 1,
                    "equipment": {
                        "object_ref": "replacement-copy",
                        "instance_fingerprint": SUBJECT_FINGERPRINT,
                    },
                }
            ],
            "equipped": [
                {
                    "inventory_type": 1,
                    "slot": -5,
                    "item_id": 1060014,
                    "quantity": 1,
                    "equipment": {"instance_fingerprint": DOMINATOR_FINGERPRINT},
                }
            ],
        }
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
                        "quote": 10,
                    }
                )
            )
            with patch.object(shop.uuid, "uuid4", return_value=SimpleNamespace(hex=request_id)):
                shop._native_trade_request(
                    backend,
                    backend.state,
                    "sell",
                    1060013,
                    3,
                    1,
                    0,
                    SUBJECT_FINGERPRINT,
                    -5,
                    DOMINATOR_FINGERPRINT,
                )
            fields = (bridge / "shop-action.txt").read_text().split()
        self.assertEqual([SUBJECT_FINGERPRINT, "-5", DOMINATOR_FINGERPRINT], fields[16:19])

    def test_guarded_equipment_sale_rejects_changed_subject_before_publication(self) -> None:
        backend = FakeBackend(snapshot(), item_id=1060013, quantity=1, slot=3)
        backend.inventory = {
            "items": [
                {
                    "inventory_type": 1,
                    "slot": 3,
                    "item_id": 1060013,
                    "quantity": 1,
                    "equipment": {"instance_fingerprint": "33" * 16},
                }
            ],
            "equipped": [],
        }
        with patch.object(shop.os, "link") as link, self.assertRaises(shop.ClientError) as error:
            shop._native_trade_request(
                backend,
                backend.state,
                "sell",
                1060013,
                3,
                1,
                0,
                SUBJECT_FINGERPRINT,
                -5,
                DOMINATOR_FINGERPRINT,
            )
        self.assertEqual("shop_sale_subject_changed", error.exception.code)
        link.assert_not_called()

    def test_guarded_equipment_sale_rejects_changed_dominator_before_publication(self) -> None:
        backend = FakeBackend(snapshot(), item_id=1060013, quantity=1, slot=3)
        backend.inventory = {
            "items": [
                {
                    "inventory_type": 1,
                    "slot": 3,
                    "item_id": 1060013,
                    "quantity": 1,
                    "equipment": {"instance_fingerprint": SUBJECT_FINGERPRINT},
                }
            ],
            "equipped": [
                {
                    "inventory_type": 1,
                    "slot": -5,
                    "item_id": 1060014,
                    "quantity": 1,
                    "equipment": {"instance_fingerprint": "44" * 16},
                }
            ],
        }
        with patch.object(shop.os, "link") as link, self.assertRaises(shop.ClientError) as error:
            shop._native_trade_request(
                backend,
                backend.state,
                "sell",
                1060013,
                3,
                1,
                0,
                SUBJECT_FINGERPRINT,
                -5,
                DOMINATOR_FINGERPRINT,
            )
        self.assertEqual("shop_sale_dominator_changed", error.exception.code)
        link.assert_not_called()

    def test_buy_uses_one_native_request_and_confirms_wallet_and_inventory(self) -> None:
        backend = FakeBackend(snapshot())

        def dispatch(
            _backend,
            _snapshot,
            direction,
            item_id,
            target,
            count,
            raw_price,
            subject_fingerprint,
            dominator_slot,
            dominator_fingerprint,
        ):
            self.assertEqual(("buy", 2000000, 0, 2, 50), (direction, item_id, target, count, raw_price))
            self.assertEqual((None, None, None), (subject_fingerprint, dominator_slot, dominator_fingerprint))
            backend.inventory = {"items": [{"item_id": 2000000, "quantity": 2, "slot": 3}]}
            backend.character["mesos"] = 900
            return IDENTITY

        with patch.object(shop, "_native_trade_request", side_effect=dispatch) as native:
            result = shop.buy(backend, 2000000, 2)
        native.assert_called_once()
        self.assertTrue(result["completed"] and result["trade_result"])
        self.assertEqual(100, result["actual_total_price"])
        self.assertEqual(IDENTITY["request_id"], result["request_id"])

    def test_low_wallet_without_trade_evidence_is_unknown_and_not_replayed(self) -> None:
        for quote in ({}, {"expect_npc": 11100, "expect_unit_price": 50}):
            backend = FakeBackend(snapshot(), mesos=0)
            with (
                self.subTest(quote=quote),
                patch.object(shop.time, "monotonic", side_effect=itertools.count(0, 1)),
                patch.object(shop.time, "sleep"),
                patch.object(shop, "_native_trade_request", return_value=IDENTITY) as native,
                self.assertRaises(shop.ClientError) as error,
            ):
                shop.buy(backend, 2000000, **quote)
            self.assertEqual(error.exception.code, "shop_trade_not_confirmed")
            self.assertEqual(error.exception.details["trade_result"], "unknown")
            self.assertEqual(error.exception.details["request_id"], IDENTITY["request_id"])
            native.assert_called_once()

    def test_changed_supply_shop_or_price_does_not_buy(self) -> None:
        for npc, price in ((11101, 50), (11100, 49)):
            with patch.object(shop, "_native_trade_request") as native, self.assertRaises(shop.ClientError) as error:
                shop.buy(FakeBackend(snapshot()), 2000000, expect_npc=npc, expect_unit_price=price)
            self.assertEqual("shop_quote_changed", error.exception.code)
            native.assert_not_called()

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

        def dispatch(
            _backend,
            view,
            direction,
            item_id,
            target,
            count,
            raw_price,
            subject_fingerprint,
            dominator_slot,
            dominator_fingerprint,
        ):
            self.assertEqual(
                (1, "buy", 1452001, 1, 1, 10000), (view["buy_tab_index"], direction, item_id, target, count, raw_price)
            )
            self.assertEqual((None, None, None), (subject_fingerprint, dominator_slot, dominator_fingerprint))
            backend.inventory = {"items": [{"item_id": 1452001, "quantity": 1, "slot": 3}]}
            backend.character["mesos"] = 10000
            return {**IDENTITY, "quote": 10000}

        with patch.object(shop, "_native_trade_request", side_effect=dispatch) as native:
            result = shop.buy(backend, 1452001, 1)
        native.assert_called_once()
        self.assertTrue(result["completed"] and result["trade_result"])

    def test_sell_rejects_invalid_max_proceeds_before_reading_state(self) -> None:
        backend = FakeBackend(snapshot(), item_id=4000000, quantity=3, mesos=1000, slot=1)
        with patch.object(backend, "read") as read:
            for value in (0, -1, 0x100000000):
                with self.subTest(value=value), self.assertRaises(shop.ClientError) as raised:
                    shop.sell(backend, 4000000, 2, 1, max_proceeds=value)
                self.assertEqual("invalid_max_proceeds", raised.exception.code)
        read.assert_not_called()

    def test_sell_uses_inventory_slot_without_ui_selection(self) -> None:
        backend = FakeBackend(snapshot(), item_id=4000000, quantity=3, mesos=1000, slot=1)

        def dispatch(*_args):
            backend.inventory = {"items": [{"item_id": 4000000, "quantity": 1, "slot": 1}]}
            backend.character["mesos"] = 1020
            return {**IDENTITY, "quote": 10}

        with patch.object(shop, "_native_trade_request", side_effect=dispatch) as native:
            result = shop.sell(backend, 4000000, 2, 1, max_proceeds=20)
        self.assertEqual(1, native.call_count)
        self.assertEqual(1, native.call_args.args[4])
        self.assertEqual(2, native.call_args.args[5])
        self.assertEqual(20, native.call_args.args[6])
        self.assertTrue(result["quote_known_before"])
        self.assertEqual(1, result["quantity_after"])
        self.assertEqual(3, result["slot_quantity_before"])
        self.assertEqual(1, result["slot_quantity_after"])
        self.assertTrue(result["slot_quantity_changed"])
        self.assertTrue(result["completed"])
        self.assertFalse(result["slot_cleared"])

    def test_sell_last_item_requires_empty_slot_even_at_zero_price(self) -> None:
        for remaining in ([], [{"item_id": 2101001, "slot": 4, "quantity": 0}]):
            backend = FakeBackend(snapshot(), item_id=2101001, quantity=1, mesos=1000, slot=4)

            def dispatch(*_args):
                backend.inventory = {"items": remaining}
                return {**IDENTITY, "quote": 0}

            with (
                self.subTest(remaining=remaining),
                patch.object(shop.time, "monotonic", side_effect=itertools.count(0, 0.5)),
                patch.object(shop.time, "sleep"),
                patch.object(shop, "_native_trade_request", side_effect=dispatch) as native,
            ):
                if remaining:
                    with self.assertRaises(shop.ClientError) as raised:
                        shop.sell(backend, 2101001, 1, 4)
                    self.assertEqual("shop_trade_not_confirmed", raised.exception.code)
                else:
                    result = shop.sell(backend, 2101001, 1, 4)
                    self.assertTrue(result["completed"] and result["slot_cleared"])
                native.assert_called_once()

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

        with patch.object(shop, "_native_trade_request", side_effect=dispatch) as native:
            result = shop.sell(backend, 3000000, 1, 4)
        self.assertEqual(0, native.call_args.args[6])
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

        with patch.object(shop, "_native_trade_request", side_effect=dispatch) as native:
            result = shop.sell(
                backend,
                1060013,
                1,
                3,
                subject_fingerprint=SUBJECT_FINGERPRINT,
                dominator_slot=-5,
                dominator_fingerprint=DOMINATOR_FINGERPRINT,
            )
        self.assertEqual(
            (SUBJECT_FINGERPRINT, -5, DOMINATOR_FINGERPRINT),
            native.call_args.args[7:10],
        )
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


class ShopGroupContract(unittest.TestCase):
    def setUp(self) -> None:
        self.enterContext(patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="dev"))
        os.environ.pop("MAPLE_RESOURCES_CONFIG", None)
        self.enterContext(patch.object(shop, "BridgeClient", FakeBridgeClient))
        self.enterContext(patch.object(shop, "read_inventory", side_effect=lambda backend, _: backend.inventory))
        self.enterContext(patch.object(shop.time, "monotonic", side_effect=itertools.count(0, 1)))
        self.enterContext(patch.object(shop.time, "sleep"))
        self.native = self.enterContext(patch.object(shop, "_native_trade_request", side_effect=self.dispatch))
        scene = {"instance_id": "instance-1", "scene_generation": 7}
        self.rows = [
            {
                "item_id": item,
                "index": index,
                "quantity": capacity,
                "unit_price": price,
                "raw_price": price,
                "bundle_quantity": 1,
            }
            for item, index, capacity, price in ((2070000, 24, 500, 500), (2330000, 25, 800, 600))
        ]
        self.backend = FakeBackend(snapshot(**scene, npc_id=1011100, buy_items=self.rows))
        self.backend.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.consume = self.backend.root / "Data/Item/Consume"
        write_img(self.consume / "0207.img", {"02070000": {"info": {"slotMax": 500}}})
        write_img(self.consume / "0233.img", {"02330000": {"info": {"slotMax": 800}}})
        self.backend.observation = dict(scene, native_values_valid=True, character={"id": 123, "job": 400})
        self.backend.character.update(
            scene, character_id=123, skills_complete=True, native_values_valid=True, skills={}
        )
        self.backend.inventory = {
            **scene,
            "capacities": {"2": 24},
            "items": [
                {"inventory_type": 2, "item_id": 2070000, "slot": 1, "quantity": 200},
                {"inventory_type": 2, "item_id": 2070001, "slot": 2, "quantity": 0},
                {"inventory_type": 2, "item_id": 2000000, "slot": 3, "quantity": 10},
            ],
        }
        self.order = {"npc_id": 1011100, "item_id": 2070000, "capacity": 500, "cost": 500}

    def dispatch(self, backend, _snapshot, direction, item_id, target, count, price, *_):
        self.assertEqual((direction, item_id, count, price), ("buy", self.order["item_id"], 1, self.order["cost"]))
        backend.inventory["items"].append(
            {"inventory_type": 2, "slot": 5, "item_id": item_id, "quantity": self.order["capacity"]}
        )
        backend.character["mesos"] -= price
        return {**IDENTITY, "quote": price}

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_buy_one_group_confirms_new_full_slot_and_price_not_individual_units(self) -> None:
        # 商店还卖子弹，但买飞镖时只核对指定组。
        (self.consume / "0233.img").write_bytes(b"invalid")
        result = shop.buy_group(self.backend, **self.order)
        self.native.assert_called_once()
        self.assertEqual(self.native.call_args.args[4:7], (24, 1, 500))
        self.assertEqual((result["quantity_before"], result["quantity_after"]), (200, 700))
        self.assertEqual((result["mesos_before"], result["mesos_after"]), (1000, 500))
        self.assertEqual((result["slot"], result["inventory_slot"], result["slot_quantity_after"]), (5, 5, 500))
        self.assertEqual((result["npc_id"], result["item_id"], result["capacity"]), (1011100, 2070000, 500))
        self.assertTrue(result["completed"] and result["trade_result"])
        for field in ("instance_id", "run_id", "character_id", "scene_generation", "request_id"):
            self.assertEqual(IDENTITY[field], result[field])

    def test_group_with_insufficient_funds_still_stops_before_submission(self) -> None:
        self.backend.character["mesos"] = 499
        with self.assertRaises(shop.ClientError) as error:
            shop.buy_group(self.backend, **self.order)
        self.assertEqual(error.exception.code, "insufficient_mesos")
        self.native.assert_not_called()

    def test_first_bullet_group_uses_mastery_capacity_instead_of_list_maximum(self) -> None:
        self.backend.observation["character"]["job"] = 520
        self.backend.character["skills"] = {"5200000": {"level": 10}}
        self.order.update(item_id=2330000, capacity=900, cost=600)
        result = shop.buy_group(self.backend, **self.order)
        self.native.assert_called_once()
        self.assertEqual(self.native.call_args.args[4:7], (25, 1, 600))
        self.assertEqual((result["count"], result["quantity_after"], result["shop_quote"]), (1, 900, 600))

    def test_missing_capacity_or_unreadable_item_never_dispatches(self):
        path = write_img(self.consume / "0207.img", {"02070000": {"info": {"price": 500}}})
        with self.assertRaises(shop.ClientError) as rejected:
            shop.buy_group(self.backend, **self.order)
        self.assertEqual(rejected.exception.code, "shop_quote_changed")
        path.write_bytes(b"invalid")
        with self.assertRaises(shop.ClientError) as unreadable:
            shop.buy_group(self.backend, **self.order)
        self.assertEqual(unreadable.exception.code, "metadata_unreadable")
        self.native.assert_not_called()

    def test_new_group_must_use_a_slot_available_before_purchase(self) -> None:
        def changed_inventory(*args):
            result = self.dispatch(*args)
            self.backend.inventory["capacities"]["2"] = 28
            self.backend.inventory["items"][-1]["slot"] = 25
            return result

        self.native.side_effect = changed_inventory
        with self.assertRaises(shop.ClientError) as raised:
            shop.buy_group(self.backend, **self.order)
        self.native.assert_called_once()
        self.assertEqual(raised.exception.details["trade_result"], "unknown")

    def test_regular_buy_and_sell_keep_rejecting_rechargeables(self) -> None:
        for item in (2070000, 2070001, 2330000, 2330001):
            for action in (shop.buy, shop.sell):
                with self.subTest(item=item, action=action.__name__), self.assertRaises(shop.ClientError) as raised:
                    action(self.backend, item)
                self.assertEqual(raised.exception.code, "shop_price_unsupported")
        self.native.assert_not_called()

    def test_only_known_partition_and_exact_positive_quotes_with_valid_inventory_can_dispatch(self) -> None:
        for target, overrides in (
            (os.environ, {"BEIDOU_WORKBENCH_ENV": "unknown"}),
            (self.order, {"item_id": 2070001}),
            (self.order, {"item_id": 2330001}),
            (self.order, {"item_id": 2000000}),
            (self.order, {"capacity": 501}),
            (self.order, {"npc_id": 123}),
            (self.order, {"cost": 499}),
            (self.order, {"cost": 0}),
            (self.order, {"cost": True}),
            (self.backend.state, {"busy": None}),
            (self.backend.state, {"scene_generation": 8}),
            (self.backend.state, {"buy_items": self.rows + [self.rows[0]]}),
            (self.rows[0], {"bundle_quantity": 0}),
            (self.rows[0], {"bundle_quantity": 2}),
            (self.rows[0], {"raw_price": 0}),
            (self.rows[0], {"unit_price": 0}),
            (self.backend.character, {"character_id": 5}),
            (self.backend.character, {"mesos": 499}),
            (self.backend.inventory, {"capacities": {"2": 3}}),
            (self.backend.inventory, {"scene_generation": 8}),
            (self.backend.inventory["items"][1], {"quantity": None}),
            (self.backend.inventory["items"][1], {"slot": 1}),
        ):
            with self.subTest(overrides=overrides), patch.dict(target, overrides), self.assertRaises(shop.ClientError):
                shop.buy_group(self.backend, **self.order)
        self.native.assert_not_called()

    def test_wrong_slot_or_wallet_changes_after_one_dispatch_remain_unknown(self) -> None:
        original = self.backend.inventory["items"]
        first, other, potion = original
        full = {**first, "slot": 5, "quantity": 500}
        for after, money in (
            ([*original, {**full, "quantity": 1}], 500),
            ([{**first, "quantity": 700}, other, potion], 500),
            ([{**first, "quantity": 201}, other, potion, {**full, "quantity": 499}], 500),
            ([first, {**other, "quantity": 1}, potion, full], 500),
            ([first, {**other, "quantity": None}, potion, full], 500),
            ([first, other, {**full, "slot": 3}], 500),
            ([*original, full, {**full, "slot": 6, "item_id": 2070001}], 500),
            ([*original, full], 501),
        ):

            def dispatch(*_):
                self.backend.inventory["items"] = after
                self.backend.character["mesos"] = money
                return {**IDENTITY, "quote": 500}

            with self.subTest(after=after, money=money):
                self.backend.inventory["items"] = original
                self.backend.character["mesos"] = 1000
                self.native.reset_mock()
                self.native.side_effect = dispatch
                with self.assertRaises(shop.ClientError) as raised:
                    shop.buy_group(self.backend, **self.order)
                self.native.assert_called_once()
                self.assertEqual(raised.exception.code, "shop_trade_not_confirmed")
                self.assertEqual(raised.exception.details["trade_result"], "unknown")


if __name__ == "__main__":
    unittest.main()
