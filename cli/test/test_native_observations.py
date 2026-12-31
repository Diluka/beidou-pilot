"""原生观察消费合同；文件对端只验证 IPC，不代表游戏效果。"""

from contextlib import contextmanager, redirect_stdout
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from beidou_pilot.backend import Backend
from beidou_pilot.cli import main
from beidou_pilot.engines.observe import read_observation
from beidou_pilot.engines.stage import read_stage
from beidou_pilot.errors import ClientError
from beidou_pilot.observations import DOMAINS, NativeObserver, Session, active_session, content_geometry
from .test_bridge import BridgeFiles


class NativeObservationContract(unittest.TestCase):
    def test_window_query_does_not_hold_the_shared_reader_forever(self):
        with patch(
            "beidou_pilot.observations.subprocess.run", side_effect=subprocess.TimeoutExpired("xwininfo", 3)
        ) as run:
            with self.assertRaises(ClientError) as failure:
                content_geometry()
            self.assertEqual(failure.exception.code, "observation_runtime_unavailable")
            self.assertLessEqual(run.call_args.kwargs["timeout"], 3)

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.files = BridgeFiles(self.root)
        self.enterContext(patch.dict(os.environ, self.files.environment))
        self.directory = self.files.directory
        self.requests: list[list[str]] = []
        self.session = Session(
            "bridge-container", "bridge-contract", Path(self.files.runtime["run_dir"]), "beidou", "sha256:image"
        )
        self.state = {
            "protocol": 1,
            "run_id": "bridge-contract",
            "instance_id": "native-1",
            "seq": 1,
            "scene_generation": 1,
            "observed_at_ms": int(time.time() * 1000),
            "ready": True,
            "map_id": 100,
            "character": {"id": 4},
            "position": {"x": 10, "y": 20},
            "held_keys": [],
            "command": {"status": "running"},
        }
        (self.directory / "state.json").write_text(json.dumps(self.state))

    @contextmanager
    def responder(self, data, *, status="ok"):
        stop = threading.Event()
        request = self.directory / "observation-request.txt"
        request.unlink(missing_ok=True)

        def respond():
            while not stop.wait(0.001):
                if request.is_file():
                    fields = request.read_text().split()
                    _, instance, request_id, domain = fields[:4]
                    self.requests.append(fields)
                    response = {
                        **self.state,
                        "instance_id": instance,
                        "request_id": request_id,
                        "domain": domain,
                        "status": status,
                        "data": data,
                        "error": None,
                    }
                    temporary = self.directory / "response.tmp"
                    temporary.write_text(json.dumps(response))
                    temporary.replace(self.directory / "observation.json")
                    return

        thread = threading.Thread(target=respond)
        thread.start()
        try:
            yield
        finally:
            stop.set()
            thread.join()

    def test_read_lane_preserves_running_control_and_normalizes_real_validation(self) -> None:
        command = self.directory / "command.txt"
        command.write_text("running Lua command\n")
        domain = {"items": [], "checksums_valid": True, "unavailable": []}
        with patch("beidou_pilot.observations.active_session", return_value=self.session):
            observer = NativeObserver(self.root)
            with self.responder(domain):
                result = observer.observe("inventory", timeout=0.2)
        self.assertTrue(result["native_values_valid"])
        self.assertTrue(result["checksums_valid"])
        self.assertEqual("client-native-api", result["source"])
        self.assertEqual("running Lua command\n", command.read_text())
        self.assertEqual("running", json.loads((self.directory / "state.json").read_text())["command"]["status"])

    def test_stage_preserves_raw_windows_before_ready(self) -> None:
        self.state["ready"] = False
        (self.directory / "state.json").write_text(json.dumps(self.state))
        domain = {
            "stage": "UNKNOWN",
            "login": {"raw_step": 7, "raw_world_selection": {"count": 3, "selected_index": 0, "raw_world_id": 0}},
            "windows": [
                {
                    "address": "0x1234",
                    "vtables": ["0x5678"],
                    "type_name": None,
                    "login_page_candidate": "gender",
                    "creation_name_candidate": "",
                    "login_edit_focus": "password",
                    "account_empty": False,
                    "password_empty": True,
                    "raw_gender_selection": 0,
                    "layer_rect": None,
                    "game_rect": None,
                    "window_position_source": None,
                    "raw_appearance_candidates": [1, 2, 3, 4, 5, 6, 7, 8],
                    "buttons": [{"control_id": 3, "layout_x": None, "layout_y": None, "enabled": None}],
                },
                {
                    "address": "0x5678",
                    "vtables": [],
                    "type_name": None,
                    "login_page_candidate": None,
                    "creation_name_candidate": None,
                    "login_edit_focus": None,
                    "account_empty": None,
                    "password_empty": None,
                    "raw_gender_selection": None,
                    "raw_appearance_candidates": None,
                    "buttons": [],
                },
            ],
            "unavailable": [],
        }
        with patch("beidou_pilot.observations.active_session", return_value=self.session):
            with self.responder(domain):
                result = NativeObserver(self.root).observe("stage", timeout=0.2)
        self.assertEqual(domain["windows"], result["windows"])
        self.assertEqual(7, result["login"]["raw_step"])
        self.assertEqual(domain["login"]["raw_world_selection"], result["login"]["raw_world_selection"])

    def test_starting_stage_preserves_unavailable_window_reason(self) -> None:
        self.state["ready"] = False
        (self.directory / "state.json").write_text(json.dumps(self.state))
        reason = "Window observation unavailable: current stage is not available."
        domain = {"stage": "STARTING", "stage_pointer": None, "windows": None, "unavailable": [reason]}
        with patch("beidou_pilot.observations.active_session", return_value=self.session):
            with self.responder(domain):
                result = NativeObserver(self.root).observe("stage", timeout=0.2)
        self.assertIsNone(result["windows"])
        self.assertIn(reason, result["unavailable"])

    def test_death_facts_require_a_ready_native_character(self) -> None:
        self.state.update(dead=True, revive_requestable=True)
        with patch("beidou_pilot.observations.active_session", return_value=self.session):
            observer = NativeObserver(self.root)
            observer.directory = self.directory
            for ready in (True, False):
                self.state["ready"] = ready
                (self.directory / "state.json").write_text(json.dumps(self.state))
                sampled = read_observation(observer)
                self.assertEqual(True if ready else None, sampled["dead"])
                self.assertEqual(True if ready else None, sampled["revive_requestable"])

    def test_unsupported_and_no_response_are_explicit_and_bounded(self) -> None:
        with patch("beidou_pilot.observations.active_session", return_value=self.session):
            observer = NativeObserver(self.root)
            with self.responder({}, status="unsupported"), self.assertRaises(ClientError) as failure:
                observer.observe("ui", timeout=0.2)
            self.assertEqual("unsupported_capability", failure.exception.code)
            with self.assertRaises(ClientError) as failure:
                observer.observe("scene", timeout=0.03)
            self.assertEqual("native_observation_timeout", failure.exception.code)

    def test_remote_attack_request_carries_cursor_and_preserves_scene_envelope(self) -> None:
        report = {
            "source": "beidou_v17_remote_attack_broadcast",
            "map_id": 100,
            "first_seq": 8,
            "last_seq": 8,
            "events": [{"seq": 8, "character_id": 9}],
        }
        with patch("beidou_pilot.observations.active_session", return_value=self.session):
            observer = NativeObserver(self.root)
            with self.responder(report):
                result = observer.remote_attacks(6, timeout=0.2)
            self.assertEqual(report, result["data"])
            self.assertEqual(1, result["scene_generation"])
            self.assertEqual(["remote-attacks", "6"], self.requests[-1][3:])
            self.state["run_id"] = "another-run"
            (self.directory / "observation-request.txt").unlink()
            with self.responder(report), self.assertRaises(ClientError) as failure:
                observer.remote_attacks(8, timeout=0.2)
        self.assertEqual("remote_attacks_identity_changed", failure.exception.code)
        self.assertNotIn("remote-attacks", DOMAINS)

    def test_world_route_request_carries_both_maps_in_order_and_parses_success(self) -> None:
        report = {
            "source": "native_world_map",
            "status": "ok",
            "error": None,
            "start": 100000000,
            "goal": 100000100,
            "model": {"logic_version": 1, "source_fingerprint": "0011223344556677", "maps": 3, "edges": 4},
            "cache": "built",
            "legs": [{"from": 100000000, "portal": "east00", "to": 100000100, "portal_at": [[1400, 300]]}],
        }
        with patch("beidou_pilot.observations.active_session", return_value=self.session):
            observer = NativeObserver(self.root)
            with self.responder(report):
                result = observer.route(100000000, 100000100, timeout=0.2)
        self.assertEqual(report, result)
        self.assertEqual(1, len(self.requests))
        fields = self.requests[0]
        self.assertEqual(["1", "native-1", fields[2], "world-route", "100000000", "100000100"], fields)
        self.assertRegex(fields[2], r"^[0-9a-f]{32}$")

    def test_world_route_failure_returns_data_status_instead_of_observation_error(self) -> None:
        report = {
            "source": "native_world_map",
            "status": "no_route",
            "error": "no_route",
            "start": 100000000,
            "goal": 200000000,
            "legs": [],
        }
        with patch("beidou_pilot.observations.active_session", return_value=self.session):
            observer = NativeObserver(self.root)
            with self.responder(report):
                result = observer.route(100000000, 200000000, timeout=0.2)
        self.assertEqual("no_route", result["status"])
        self.assertEqual("no_route", result["error"])
        self.assertEqual([], result["legs"])

    def test_world_route_is_not_a_regular_observation_domain(self) -> None:
        self.assertNotIn("world-route", DOMAINS)
        with patch("beidou_pilot.observations.active_session", return_value=self.session):
            with self.assertRaises(ClientError) as failure:
                NativeObserver(self.root).observe("world-route", timeout=0.2)
        self.assertEqual("unsupported_observation", failure.exception.code)

    def test_world_route_channel_failures_keep_observation_errors(self) -> None:
        with patch("beidou_pilot.observations.active_session", return_value=self.session):
            observer = NativeObserver(self.root)
            with self.responder({}, status="unsupported"), self.assertRaises(ClientError) as failure:
                observer.route(100000000, 200000000, timeout=0.2)
        self.assertEqual("unsupported_capability", failure.exception.code)

    def test_cli_world_map_route_presents_route_status_without_observation_error(self) -> None:
        report = {
            "source": "native_world_map",
            "status": "no_route",
            "error": "no_route",
            "start": 100000000,
            "goal": 200000000,
            "legs": [],
        }
        output = io.StringIO()
        with patch("beidou_pilot.observations.active_session", return_value=self.session):
            with self.responder(report), redirect_stdout(output):
                code = main(
                    [
                        "--root",
                        str(self.root),
                        "--json",
                        "world-map",
                        "route",
                        "100000000",
                        "200000000",
                    ]
                )
        self.assertEqual(0, code)
        result = json.loads(output.getvalue())
        self.assertIs(True, result["ok"])
        self.assertEqual("world-map", result["command"])
        self.assertEqual("no_route", result["data"]["status"])

    def test_cli_scene_preserves_empty_and_incomplete_lists_independently(self) -> None:
        report = {"map_id": 100, "monsters": [], "monsters_complete": True, "drops": None, "drops_complete": False}
        output = io.StringIO()
        with self.responder(report), redirect_stdout(output):
            code = main(["--root", str(self.root), "--json", "inspect", "scene"])
        self.assertEqual(0, code)
        result = json.loads(output.getvalue())["data"]
        self.assertEqual([], result["monsters"])
        self.assertIs(result["monsters_complete"], True)
        self.assertIsNone(result["drops"])
        self.assertIs(result["drops_complete"], False)

    def test_regular_observation_requests_keep_four_tokens(self) -> None:
        with patch("beidou_pilot.observations.active_session", return_value=self.session):
            observer = NativeObserver(self.root)
            with self.responder({}):
                observer.observe("scene", timeout=0.2)
        self.assertEqual(4, len(self.requests[0]))
        self.assertEqual(["1", "native-1", self.requests[0][2], "scene"], self.requests[0])

    def test_bootstrap_uses_this_container_before_native_observation_is_ready(self) -> None:
        session = active_session(self.root, "beidou")
        self.assertEqual("bridge-contract", session.run_id)
        (session.run_dir / "renderer.log").write_text("OpenGL renderer string: Mesa Intel(R) Graphics (ADL GT2)\n")
        with patch("beidou_pilot.observations.active_session", return_value=None):
            self.assertEqual("STOPPED", read_stage(self.root)["stage"])
        with patch("beidou_pilot.observations.active_session", return_value=session):
            with patch.object(
                NativeObserver, "observe", side_effect=ClientError("native_observation_not_ready", "starting")
            ):
                with patch("beidou_pilot.engines.stage.project_geometry", side_effect=lambda report: report):
                    stage = read_stage(self.root)
        self.assertEqual("STARTING", stage["stage"])
        self.assertTrue(stage["running"])
        self.assertEqual("intel", stage["renderer"])

    def test_engine_module_uses_source_package_before_an_old_runtime_copy(self) -> None:
        self.files.register("beidou")
        engines = self.root / "beidou_pilot/engines"
        engines.mkdir(parents=True)
        (engines.parent / "__init__.py").write_text("")
        (engines / "__init__.py").write_text("")
        (engines / "observe.py").write_text('print("stale runtime engine loaded")\n')
        help_text = Backend(self.root, "beidou").text("observe", "--help")
        self.assertIn("--interval", help_text)

    def test_backend_reads_bound_root_and_rechecks_identity_without_engine_process(self) -> None:
        other = BridgeFiles(self.root / "other")
        other.state["map_id"] = 900
        other.publish()
        backend = Backend(self.root)
        environment = {"CLIENT_ROOT": str(other.root), "MAPLE_BACKEND": "wrong", "MAPLE_INSTANCE": "other"}
        with (
            patch.dict(os.environ, environment),
            patch("subprocess.Popen", side_effect=AssertionError("unexpected process")),
            patch("beidou_pilot.observations.content_geometry", return_value={"x": 5, "y": 8}),
        ):
            self.assertEqual(100, backend.read("observe")["map_id"])
            self.assertEqual(900, Backend(other.root).read("observe")["map_id"])
            with self.responder({"stage": "IN_GAME"}):
                report = backend.read("stage", "--open-deadline", str(time.monotonic() + 1))
            self.assertTrue(report["running"])
            self.assertEqual("IN_GAME", report["stage"])
            self.assertEqual({"x": 5, "y": 8}, report["game_geometry"])
            self.assertEqual("stage", self.requests[0][3])
            self.assertEqual(environment, {key: os.environ[key] for key in environment})
            with patch.dict(os.environ, RUN_ID="different-run"), self.assertRaises(ClientError) as failed:
                backend.read("observe")
            self.assertEqual("backend_failed", failed.exception.code)
            self.assertEqual("container_identity_changed", failed.exception.__cause__.code)

    def test_backend_distinguishes_stopped_stage_from_missing_character(self) -> None:
        backend = Backend(self.root)
        with (
            patch("subprocess.Popen", side_effect=AssertionError("unexpected process")),
            patch("beidou_pilot.observations.active_session", return_value=None),
        ):
            stage = backend.read("stage")
            self.assertEqual("STOPPED", stage["stage"])
            self.assertFalse(stage["running"])
            with self.assertRaises(ClientError) as failed:
                backend.read("observe")
            self.assertEqual("backend_failed", failed.exception.code)
            self.assertEqual("client_not_running", failed.exception.__cause__.code)

    def test_backend_preserves_inventory_and_quest_projections_in_process(self) -> None:
        backend = Backend(self.root)
        item = {"item_id": 42, "inventory_type": 1, "quantity": 1}
        bag = {
            "items": [item, {**item, "inventory_type": 2}],
            "equipped": [item],
            "capacities": {"1": 10, "2": 20},
            "checksums_valid": True,
            "unavailable": [],
            "not_covered": [],
        }
        with patch("subprocess.Popen", side_effect=AssertionError("unexpected process")):
            with self.responder(bag):
                default = backend.read("inventory")
            self.assertEqual({"2": 20}, default["capacities"])
            self.assertEqual([], default["equipped"])
            self.assertIn("equipped_items", default["not_covered"])
            with self.responder(bag), patch("argparse.ArgumentParser.parse_args", side_effect=AssertionError):
                inventory = backend.inventory([1], equipped=True)
            self.assertEqual([item], inventory["items"])
            self.assertEqual([item], inventory["equipped"])
            with self.responder(bag):
                result = backend.read("inventory", "--type", "1", "--equipped", "--item-id", "42")
            self.assertEqual(2, result["total_quantity"])
            self.assertTrue(result["native_values_valid"])
            with self.responder({"quests": [{"quest_id": 7, "state": "started"}], "unavailable": []}):
                quests = backend.read("quests", "--quest-id", "8", "--quest-id", "7")["quests"]
            self.assertEqual(["not_in_client_records", "started"], [quest["state"] for quest in quests])

    def test_backend_preserves_native_domains_and_geometry_without_engine_process(self) -> None:
        backend = Backend(self.root)
        data = {
            "mesos_checksum_valid": True,
            "skills_complete": True,
            "unavailable": [],
            "dialog": {},
            "game_rect": {"left": 1, "right": 2, "top": 3, "bottom": 4},
        }
        with (
            patch("subprocess.Popen", side_effect=AssertionError("unexpected process")),
            patch("beidou_pilot.observations.content_geometry", return_value={"x": 5, "y": 8}),
        ):
            for domain in ("scene", "character", "interaction", "shop", "dialog", "hotkeys", "notifications", "ui"):
                with self.subTest(domain=domain), self.responder(data):
                    result = backend.read(domain)
                    self.assertEqual(domain, self.requests[-1][3])
                    if domain in {"shop", "dialog", "hotkeys", "notifications", "ui"}:
                        self.assertEqual(6, result["root_rect"]["left"])
                    if domain == "ui":
                        self.assertEqual(result["observed_at"], result["dialog"]["observed_at"])
                    if domain == "character":
                        self.assertTrue(result["native_values_valid"])

    def test_backend_rejects_bad_options_and_native_errors_without_exiting_or_retrying(self) -> None:
        backend = Backend(self.root)
        with patch("subprocess.Popen", side_effect=AssertionError("unexpected process")):
            for name, option, value in (
                ("stage", "--open-deadline", "inf"),
                ("inventory", "--type", "6"),
                ("quests", "--quest-id", "0"),
            ):
                with self.subTest(name=name), self.assertRaises(ClientError) as failed:
                    backend.read(name, option, value)
                self.assertEqual("backend_failed", failed.exception.code)
                self.assertEqual(2, failed.exception.details["exit_code"])
            self.assertFalse((self.directory / "observation-request.txt").exists())
            with self.responder({}, status="unsupported"), self.assertRaises(ClientError) as failed:
                backend.read("scene")
            self.assertEqual("backend_failed", failed.exception.code)
            self.assertEqual("scene", failed.exception.details["engine"])
            self.assertEqual(1, failed.exception.details["exit_code"])
            self.assertEqual("", failed.exception.details["stdout"])
            self.assertIn("客户端未能提供该观察领域", failed.exception.details["stderr"])
            with self.responder({}), self.assertRaises(ClientError) as malformed:
                backend.inventory([1])
            self.assertEqual("backend_failed", malformed.exception.code)
            self.assertEqual("inventory", malformed.exception.details["engine"])

    def test_backend_keeps_streams_and_actions_on_process_path(self) -> None:
        backend = Backend(self.root)
        with patch.object(backend, "_run", return_value="{}") as run:
            backend.stream("observe", ["--watch"])
            run.assert_called_once_with("observe", ["--watch"], stream=True, stream_stdout=False)
            backend.read("desktop", "screenshot", "view")
            run.assert_called_with("desktop", ["screenshot", "view"], payload=None)
            backend.read("record", "view")
            run.assert_called_with("record", ["view"], payload=None)


if __name__ == "__main__":
    unittest.main()
