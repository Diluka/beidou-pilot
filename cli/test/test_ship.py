"""定时船购票、检票与航行 fence 的离线合同测试。"""

import json
from contextlib import nullcontext
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot import ship
from beidou_pilot.backend import ClientError
from beidou_pilot.cli import parser


POLICY_ID = "ellinia-orbis"
POLICY = ship.POLICIES[POLICY_ID]
_UNSET = object()
TICKET_PAGE = {
    "dialog_open": True,
    "npc_id": POLICY.ticket_npc_id,
    "dialog_type": 1,
    "choices": [],
    "lines": list(POLICY.ticket_lines),
}
GATE_OPEN_PAGE = {
    "dialog_open": True,
    "npc_id": POLICY.gate_npc_id,
    "dialog_type": 1,
    "choices": [],
    "lines": list(POLICY.gate_open_lines),
}
GATE_CLOSED_PAGE = {
    "dialog_open": True,
    "npc_id": POLICY.gate_npc_id,
    "dialog_type": 0,
    "choices": [],
    "lines": list(POLICY.gate_closed_lines),
}
GATE_REJECTED_PAGE = {
    "dialog_open": True,
    "npc_id": POLICY.gate_npc_id,
    "dialog_type": 0,
    "choices": [],
    "lines": list(POLICY.gate_rejected_lines),
}


def scene(
    map_id=POLICY.source_map,
    mesos=10000,
    ticket_quantity=0,
    npc_id=None,
    dialog_open=False,
):
    inventory = []
    if ticket_quantity:
        inventory.append({"item_id": POLICY.ticket_item_id, "quantity": ticket_quantity, "slot": 1})
    npcs = []
    if npc_id is not None:
        npcs.append({"template_id": npc_id, "visible": True, "dx": 50, "dy": 0})
    return {
        "map": {"id": map_id},
        "character": {"id": 7, "job": 200, "mesos": mesos},
        "dialog": {"open": dialog_open},
        "inventory": inventory,
        "npcs": npcs,
    }


def native(
    map_id=POLICY.source_map,
    generation=4,
    *,
    run_id="run",
    character_id=7,
    scripts=None,
    monsters=_UNSET,
):
    return {
        "ready": True,
        "instance_id": "instance",
        "run_id": run_id,
        "scene_generation": generation,
        "map_id": map_id,
        "character": {"id": character_id},
        "scripts": [] if scripts is None else scripts,
        "monsters": [] if monsters is _UNSET else monsters,
        "command": {"status": "idle"},
        "held_keys": [],
    }


class FakeBackend:
    def __init__(self, root: Path, dialogs=(), *, capacity=10, inventory_items=()):
        self.root = root
        self.name = "beidou"
        self.instance = "default"
        self.paths = SimpleNamespace(runtime_directory=root / "runtime")
        self.paths.runtime_directory.mkdir(parents=True, exist_ok=True)
        self.dialogs = iter(dialogs)
        self.capacity = capacity
        self.inventory_items = list(inventory_items)

    def read(self, domain, *arguments):
        if domain == "shop":
            return {"open": False}
        if domain == "dialog":
            return next(self.dialogs)
        if domain == "inventory":
            self.assert_inventory_arguments(arguments)
            return {
                "checksums_valid": True,
                "capacities": {"4": self.capacity},
                "items": self.inventory_items,
            }
        raise AssertionError(domain)

    @staticmethod
    def assert_inventory_arguments(arguments):
        if arguments != ("--type", "4"):
            raise AssertionError(arguments)


class FakeBridge:
    def __init__(self, states, guard_results=()):
        self.states = iter(states)
        self.guard_results = iter(guard_results)
        self.run_script_calls = []

    def snapshot(self, max_age=1.0):
        return next(self.states)

    def run_script(self, **keywords):
        self.run_script_calls.append(keywords)
        return next(self.guard_results)


def record_talk(calls):
    def talk(_backend, target, before_dispatch=None):
        if before_dispatch is not None:
            before_dispatch()
        calls.append(("talk", target))

    return talk


def record_act(calls, pages):
    def act(_backend, action, selector=None, before_dispatch=None):
        if before_dispatch is not None:
            before_dispatch(pages[action])
        calls.append((action, selector))

    return act


def board_record(stage="boarded", guard_script_id=None):
    record = {
        "protocol": 1,
        "policy": POLICY_ID,
        "operation": "board",
        "instance_id": "instance",
        "run_id": "run",
        "character_id": 7,
        "source_map": POLICY.source_map,
        "target_map": POLICY.target_map,
        "source_generation": 4,
        "ticket_item_id": POLICY.ticket_item_id,
        "ticket_before": 1,
        "allowed_maps": [POLICY.waiting_map, POLICY.deck_map, POLICY.cabin_map, POLICY.target_map],
        "stage": stage,
        "boarding_generation": 5,
    }
    if guard_script_id is not None:
        record["guard_script_id"] = guard_script_id
    return record


def write_pending(backend, record):
    pending = ship._pending_path(backend)
    pending.write_text(json.dumps(record, ensure_ascii=False) + "\n", encoding="utf-8")
    return pending


class ScheduledShipTest(unittest.TestCase):
    def test_cli_parser_exposes_staged_ship_contract(self):
        args = parser().parse_args(["ship", "await", POLICY_ID, "--seconds", "12.5"])
        self.assertEqual(args.command, "ship")
        self.assertEqual(args.action, "await")
        self.assertEqual(args.policy, POLICY_ID)
        self.assertEqual(args.seconds, 12.5)
        deepest_common = parser().parse_args(["ship", "await", POLICY_ID, "--json"])
        self.assertTrue(deepest_common.json)
        for action in ("status", "ticket", "board"):
            command = ["ship", action]
            if action != "status":
                command.append(POLICY_ID)
            command.extend(["--seconds", "1"])
            with self.subTest(action=action), self.assertRaises(ClientError) as rejected:
                parser().parse_args(command)
            self.assertEqual(rejected.exception.code, "usage")

    def test_policy_values_are_independent_exact_contract(self):
        self.assertEqual(
            POLICY.gate_rejected_lines,
            ("飞往天空之城的船已经准备好起飞了，请耐心等待下一班。",),
        )
        self.assertEqual(
            (
                POLICY.source_map,
                POLICY.ticket_npc_id,
                POLICY.gate_npc_id,
                POLICY.ticket_item_id,
                POLICY.fare,
                POLICY.waiting_map,
                POLICY.deck_map,
                POLICY.cabin_map,
                POLICY.target_map,
                POLICY.cabin_portal_name,
                POLICY.cabin_portal_target_name,
                POLICY.cabin_portal_x,
                POLICY.cabin_portal_y,
            ),
            (
                101000300,
                1032007,
                1032008,
                4031045,
                5000,
                101000301,
                200090010,
                200090011,
                200000100,
                "in00",
                "st01",
                -2,
                164,
            ),
        )

    def test_status_reports_idle_and_persisted_pending_state(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory))
            self.assertEqual(ship.status(backend), {"status": "idle", "pending": None})

            pending = write_pending(backend, board_record())
            report = ship.status(backend)
            self.assertEqual(report["status"], "in_progress")
            self.assertEqual(report["pending"]["stage"], "boarded")
            self.assertTrue(pending.exists())

            report["pending"]["stage"] = "gate_confirmation_sent"
            pending.write_text(json.dumps(report["pending"]) + "\n", encoding="utf-8")
            self.assertEqual(ship.status(backend)["status"], "unknown")

    def test_unsupported_policy_rejects_without_bridge_or_click(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory))
            with (
                patch.object(ship, "BridgeClient") as bridge,
                patch.object(ship.dialogs, "talk") as talk,
            ):
                for operation in (
                    lambda: ship.ticket(backend, "unsupported"),
                    lambda: ship.board(backend, "unsupported"),
                    lambda: ship.await_arrival(backend, "unsupported", seconds=1),
                ):
                    with self.subTest(operation=operation):
                        with self.assertRaises(ClientError) as raised:
                            operation()
                        self.assertEqual(raised.exception.code, "ship_policy_unsupported")
            bridge.assert_not_called()
            talk.assert_not_called()
            self.assertFalse(ship._pending_path(backend).exists())

    def test_preflight_rejections_never_click_or_create_fence(self):
        cases = (
            (
                "ticket_wrong_source",
                ship.ticket,
                native(POLICY.target_map),
                scene(POLICY.target_map, npc_id=POLICY.ticket_npc_id),
                "ship_source_mismatch",
            ),
            (
                "board_without_exact_ticket",
                ship.board,
                native(),
                scene(ticket_quantity=0, npc_id=POLICY.gate_npc_id),
                "ship_ticket_required",
            ),
        )
        for label, operation, first, observed, code in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as directory:
                backend = FakeBackend(Path(directory))
                bridge = FakeBridge([first, first])
                with (
                    patch.object(ship, "BridgeClient", return_value=bridge),
                    patch.object(ship, "collect", return_value=observed),
                    patch.object(ship.dialogs, "talk") as talk,
                ):
                    with self.assertRaises(ClientError) as raised:
                        operation(backend, POLICY_ID)
                self.assertEqual(raised.exception.code, code)
                talk.assert_not_called()
                self.assertFalse(ship._pending_path(backend).exists())

    def test_ticket_exact_success_confirms_once_and_clears_fence(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [TICKET_PAGE])
            bridge = FakeBridge([native(), native(), native(), native(), native()])
            calls = []
            with (
                patch.object(ship, "BridgeClient", return_value=bridge),
                patch.object(
                    ship,
                    "collect",
                    side_effect=[
                        scene(npc_id=POLICY.ticket_npc_id),
                        scene(npc_id=POLICY.ticket_npc_id),
                        scene(mesos=5000, ticket_quantity=1),
                    ],
                ),
                patch.object(ship.dialogs, "talk", side_effect=record_talk(calls)),
                patch.object(ship.dialogs, "act", side_effect=record_act(calls, {"yes": TICKET_PAGE})),
            ):
                result = ship.ticket(backend, POLICY_ID)

            self.assertEqual(result["status"], "ticket_purchased")
            self.assertEqual(result["ticket_before"], 0)
            self.assertEqual(result["ticket_after"], 1)
            self.assertEqual(result["mesos_before"], 10000)
            self.assertEqual(result["mesos_after"], 5000)
            self.assertEqual(result["fare"], 5000)
            self.assertEqual(calls, [("talk", str(POLICY.ticket_npc_id)), ("yes", None)])
            self.assertFalse(ship._pending_path(backend).exists())

    def test_ticket_final_page_toctou_stops_without_yes_and_keeps_fence(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [TICKET_PAGE])
            bridge = FakeBridge([native(), native(), native(), native()])
            calls = []

            def changed_act(_backend, action, selector=None, before_dispatch=None):
                self.assertEqual(action, "yes")
                before_dispatch({**TICKET_PAGE, "lines": ["另一个页面"]})
                calls.append(("blocked", selector))

            with (
                patch.object(ship, "BridgeClient", return_value=bridge),
                patch.object(
                    ship,
                    "collect",
                    side_effect=[scene(npc_id=POLICY.ticket_npc_id), scene(npc_id=POLICY.ticket_npc_id)],
                ),
                patch.object(ship.dialogs, "talk", side_effect=record_talk(calls)),
                patch.object(ship.dialogs, "act", side_effect=changed_act),
            ):
                with self.assertRaises(ClientError) as raised:
                    ship.ticket(backend, POLICY_ID)

            self.assertEqual(raised.exception.code, "ship_result_unknown")
            self.assertNotIn(("yes", None), calls)
            pending = ship._pending_path(backend)
            self.assertTrue(pending.exists())
            self.assertEqual(json.loads(pending.read_text(encoding="utf-8"))["stage"], "ticket_confirmation_sent")

    def test_ticket_unknown_result_keeps_fence_and_never_repeats_yes(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [TICKET_PAGE])
            bridge = FakeBridge([native(), native(), native(), native(), native()])
            calls = []
            with (
                patch.object(ship, "BridgeClient", return_value=bridge),
                patch.object(
                    ship,
                    "collect",
                    side_effect=[
                        scene(npc_id=POLICY.ticket_npc_id),
                        scene(npc_id=POLICY.ticket_npc_id),
                        scene(mesos=4999, ticket_quantity=1),
                        scene(mesos=4999, ticket_quantity=1),
                    ],
                ),
                patch.object(ship.time, "monotonic", side_effect=[0, 0, 5]),
                patch.object(ship.time, "sleep"),
                patch.object(ship.dialogs, "talk", side_effect=record_talk(calls)),
                patch.object(ship.dialogs, "act", side_effect=record_act(calls, {"yes": TICKET_PAGE})),
            ):
                with self.assertRaises(ClientError) as raised:
                    ship.ticket(backend, POLICY_ID)

            self.assertEqual(raised.exception.code, "ship_result_unknown")
            self.assertEqual(calls.count(("yes", None)), 1)
            self.assertTrue(ship._pending_path(backend).exists())

            with (
                patch.object(ship, "BridgeClient", return_value=FakeBridge([native()])),
                patch.object(ship, "collect", return_value=scene(mesos=4999, ticket_quantity=1)),
                patch.object(ship.dialogs, "act") as act,
            ):
                with self.assertRaises(ClientError) as retry:
                    ship.ticket(backend, POLICY_ID)
            self.assertEqual(retry.exception.code, "ship_result_unknown")
            act.assert_not_called()

    def test_closed_gate_returns_unavailable_and_retains_ticket(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [GATE_CLOSED_PAGE])
            bridge = FakeBridge([native(), native(), native()])
            calls = []
            with (
                patch.object(ship, "BridgeClient", return_value=bridge),
                patch.object(ship, "collect", return_value=scene(ticket_quantity=1, npc_id=POLICY.gate_npc_id)),
                patch.object(ship.dialogs, "talk", side_effect=record_talk(calls)),
                patch.object(ship.dialogs, "act", side_effect=record_act(calls, {"end": GATE_CLOSED_PAGE})),
            ):
                result = ship.board(backend, POLICY_ID)

            self.assertEqual(result, {"status": "boarding_unavailable", "policy": POLICY_ID, "ticket_retained": True})
            self.assertEqual(calls, [("talk", str(POLICY.gate_npc_id)), ("end", None)])
            self.assertFalse(ship._pending_path(backend).exists())

    def test_post_confirmation_rejection_retains_ticket_and_clears_fence(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [GATE_OPEN_PAGE, GATE_REJECTED_PAGE])
            bridge = FakeBridge([native(), native(), native(), native(), native(), native()])
            calls = []
            rejected = scene(ticket_quantity=1, npc_id=POLICY.gate_npc_id, dialog_open=True)
            rejected["dialog"] = {
                "open": True,
                "npc_id": POLICY.gate_npc_id,
                "type": 0,
                "lines": list(POLICY.gate_rejected_lines),
                "choices": [],
            }
            with (
                patch.object(ship, "BridgeClient", return_value=bridge),
                patch.object(
                    ship,
                    "collect",
                    side_effect=[
                        scene(ticket_quantity=1, npc_id=POLICY.gate_npc_id),
                        scene(ticket_quantity=1, npc_id=POLICY.gate_npc_id),
                        rejected,
                        scene(ticket_quantity=1, npc_id=POLICY.gate_npc_id),
                    ],
                ),
                patch.object(ship.dialogs, "talk", side_effect=record_talk(calls)),
                patch.object(
                    ship.dialogs,
                    "act",
                    side_effect=record_act(calls, {"yes": GATE_OPEN_PAGE, "end": GATE_REJECTED_PAGE}),
                ),
            ):
                result = ship.board(backend, POLICY_ID)

            self.assertEqual(result, {"status": "boarding_unavailable", "policy": POLICY_ID, "ticket_retained": True})
            self.assertEqual(calls.count(("yes", None)), 1)
            self.assertEqual(calls.count(("end", None)), 1)
            self.assertFalse(ship._pending_path(backend).exists())

    def test_pending_post_confirmation_rejection_reconciles_without_yes(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [GATE_REJECTED_PAGE])
            write_pending(backend, board_record("gate_confirmation_sent"))
            rejected = scene(ticket_quantity=1, npc_id=POLICY.gate_npc_id, dialog_open=True)
            rejected["dialog"] = {
                "open": True,
                "npc_id": POLICY.gate_npc_id,
                "type": 0,
                "lines": list(POLICY.gate_rejected_lines),
                "choices": [],
            }
            calls = []
            with (
                patch.object(ship, "BridgeClient", return_value=FakeBridge([native(), native()])),
                patch.object(
                    ship,
                    "collect",
                    side_effect=[rejected, scene(ticket_quantity=1, npc_id=POLICY.gate_npc_id)],
                ),
                patch.object(
                    ship.dialogs,
                    "act",
                    side_effect=record_act(calls, {"end": GATE_REJECTED_PAGE}),
                ),
            ):
                result = ship.board(backend, POLICY_ID)

            self.assertEqual(result["status"], "boarding_unavailable")
            self.assertEqual(calls, [("end", None)])
            self.assertFalse(ship._pending_path(backend).exists())

    def test_board_exact_success_consumes_ticket_starts_guard_and_keeps_fence(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [GATE_OPEN_PAGE])
            waiting = native(POLICY.waiting_map, 5)
            bridge = FakeBridge(
                [native(), native(), native(), native(), waiting, waiting],
                [{"status": "running", "script_id": "guard-1"}],
            )
            calls = []
            with (
                patch.object(ship, "BridgeClient", return_value=bridge),
                patch.object(
                    ship,
                    "collect",
                    side_effect=[
                        scene(ticket_quantity=1, npc_id=POLICY.gate_npc_id),
                        scene(ticket_quantity=1, npc_id=POLICY.gate_npc_id),
                        scene(POLICY.waiting_map, ticket_quantity=0),
                    ],
                ),
                patch.object(ship, "compile_strategy", return_value="compiled guard") as compile_strategy,
                patch.object(ship.dialogs, "talk", side_effect=record_talk(calls)),
                patch.object(ship.dialogs, "act", side_effect=record_act(calls, {"yes": GATE_OPEN_PAGE})),
            ):
                result = ship.board(backend, POLICY_ID)

            self.assertEqual(result["status"], "boarded")
            self.assertEqual(result["waiting_map"], POLICY.waiting_map)
            self.assertEqual(result["ticket_before"], 1)
            self.assertEqual(result["ticket_after"], 0)
            self.assertEqual(result["guard_script_id"], "guard-1")
            self.assertEqual(calls.count(("yes", None)), 1)
            self.assertEqual(len(bridge.run_script_calls), 1)
            self.assertEqual(bridge.run_script_calls[0]["code"], "compiled guard")
            compile_strategy.assert_called_once()
            pending = ship._pending_path(backend)
            self.assertTrue(pending.exists())
            record = json.loads(pending.read_text(encoding="utf-8"))
            self.assertEqual(record["stage"], "guard_running")
            self.assertEqual(record["guard_script_id"], "guard-1")

    def test_board_identity_or_target_anomaly_is_unknown_and_not_replayed(self):
        changed_run = native(POLICY.waiting_map, 5, run_id="other-run")
        wrong_target = native(999999999, 5)
        cases = (("identity", changed_run), ("target", wrong_target))
        for label, anomalous in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as directory:
                backend = FakeBackend(Path(directory), [GATE_OPEN_PAGE])
                bridge = FakeBridge([native(), native(), native(), native(), anomalous, anomalous])
                calls = []
                with (
                    patch.object(ship, "BridgeClient", return_value=bridge),
                    patch.object(
                        ship,
                        "collect",
                        side_effect=[
                            scene(ticket_quantity=1, npc_id=POLICY.gate_npc_id),
                            scene(ticket_quantity=1, npc_id=POLICY.gate_npc_id),
                        ],
                    ),
                    patch.object(ship.dialogs, "talk", side_effect=record_talk(calls)) as talk,
                    patch.object(ship.dialogs, "act", side_effect=record_act(calls, {"yes": GATE_OPEN_PAGE})),
                ):
                    with self.assertRaises(ClientError) as first:
                        ship.board(backend, POLICY_ID)
                    with self.assertRaises(ClientError) as replay:
                        ship.board(backend, POLICY_ID)

                self.assertEqual(first.exception.code, "ship_result_unknown")
                self.assertEqual(replay.exception.code, "ship_result_unknown")
                self.assertEqual(calls.count(("yes", None)), 1)
                self.assertEqual(talk.call_count, 1)
                self.assertTrue(ship._pending_path(backend).exists())

    def test_await_intermediate_maps_keeps_fence_and_ensures_guard(self):
        for map_id in (POLICY.waiting_map, POLICY.deck_map, POLICY.cabin_map):
            with self.subTest(map_id=map_id), tempfile.TemporaryDirectory() as directory:
                backend = FakeBackend(Path(directory))
                pending = write_pending(backend, board_record())
                current = native(map_id, 6)
                bridge = FakeBridge(
                    [current, current],
                    [{"status": "running", "script_id": f"guard-{map_id}"}],
                )
                admission = nullcontext()
                with (
                    patch.object(ship, "BridgeClient", return_value=bridge),
                    patch.object(ship, "compile_strategy", return_value="compiled guard"),
                    patch.object(ship.time, "monotonic", side_effect=[0, 0, 2]),
                    patch.object(ship.time, "sleep"),
                ):
                    result = ship.await_arrival(
                        backend,
                        POLICY_ID,
                        seconds=1,
                        control_factory=lambda: admission,
                    )

                self.assertEqual(result["status"], "in_progress")
                self.assertTrue(pending.exists())
                record = json.loads(pending.read_text(encoding="utf-8"))
                self.assertEqual(record["stage"], "guard_running")
                self.assertEqual(record["guard_script_id"], f"guard-{map_id}")
                self.assertEqual(len(bridge.run_script_calls), 1)
                self.assertIs(bridge.run_script_calls[0]["admission_control"], admission)

    def test_await_exact_arrival_clears_fence(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory))
            pending = write_pending(backend, board_record("guard_running", "guard-1"))
            arrived = native(
                POLICY.target_map,
                8,
                scripts=[{"id": "guard-1", "status": "completed", "control_released": True}],
            )
            bridge = FakeBridge([arrived])
            with (
                patch.object(ship, "BridgeClient", return_value=bridge),
                patch.object(ship, "collect", return_value=scene(POLICY.target_map, ticket_quantity=0)),
                patch.object(ship.time, "monotonic", side_effect=[0, 0]),
            ):
                result = ship.await_arrival(backend, POLICY_ID, seconds=1)

            self.assertEqual(result["status"], "completed")
            self.assertEqual(result["target_map"], POLICY.target_map)
            self.assertEqual(result["ticket_before"], 1)
            self.assertEqual(result["ticket_after"], 0)
            self.assertFalse(pending.exists())

    def test_await_identity_map_and_balrog_anomalies_remain_unknown(self):
        cases = (
            ("run", native(POLICY.waiting_map, 6, run_id="other-run")),
            ("character", native(POLICY.waiting_map, 6, character_id=8)),
            ("unexpected_map", native(999999999, 6)),
            (
                "balrog",
                native(
                    POLICY.deck_map,
                    6,
                    scripts=[{"id": "guard-1", "status": "running", "control_released": False}],
                    monsters=[{"template_id": 8150000}],
                ),
            ),
            ("monster_collection_unknown", native(POLICY.deck_map, 6, monsters=None)),
            ("monster_identity_unknown", native(POLICY.deck_map, 6, monsters=[{"template_id": None}])),
            (
                "guard_failure",
                native(
                    POLICY.waiting_map,
                    6,
                    scripts=[
                        {
                            "id": "guard-1",
                            "status": "cancelled",
                            "reason": "script_error",
                            "error": "ship_cabin_move_failed",
                            "control_released": True,
                        }
                    ],
                ),
            ),
        )
        for label, current in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as directory:
                backend = FakeBackend(Path(directory))
                pending = write_pending(backend, board_record("guard_running", "guard-1"))
                bridge = FakeBridge([current])
                with (
                    patch.object(ship, "BridgeClient", return_value=bridge),
                    patch.object(ship.time, "monotonic", side_effect=[0, 0]),
                ):
                    with self.assertRaises(ClientError) as raised:
                        ship.await_arrival(backend, POLICY_ID, seconds=1)

                self.assertEqual(raised.exception.code, "ship_result_unknown")
                self.assertTrue(pending.exists())
                self.assertEqual(bridge.run_script_calls, [])


if __name__ == "__main__":
    unittest.main()
