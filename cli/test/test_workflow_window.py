import os
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest import TestCase
from unittest.mock import patch

from beidou_pilot.cli import dispatch, parser
from beidou_pilot.control_lease import TOKEN_ENV
from beidou_pilot.errors import ClientError, JsonObject
from beidou_pilot.quest_supervisor import QuestRequest, QuestSupervisor, SupervisorError
from beidou_pilot.workflow_window import INTERACTION_ENV, WorkflowWindow, interaction_line


TOKEN = "a" * 32
CONTROLLER = "c" * 32
SURVIVAL = "d" * 32


def report(*, token: str | None = None, interaction: bool = False, run: str = "test-run") -> JsonObject:
    return {
        "instance_id": "123-run-q",
        "run_id": run,
        "held_keys": [],
        "scripts": [
            {"id": CONTROLLER, "status": "running", "control_released": True},
            {"id": SURVIVAL, "status": "running", "control_released": True},
        ],
        "observers": [
            {
                "id": "resident-primary-goal",
                "status": "running",
                "return_value": {
                    "kind": "quest" if token else "idle",
                    "request_id": token,
                    "workflow_token": token if interaction else None,
                    "status": "ready",
                    "executor_session_id": CONTROLLER,
                    "controller_session_id": CONTROLLER,
                    "scene_generation": 17,
                    "character_id": 7,
                    "workflow_members": {"controller": CONTROLLER, "survival": SURVIVAL},
                },
            }
        ],
    }


class WorkflowWindowTest(TestCase):
    def test_expiry_does_not_remove_hold_and_identity_change_fails_closed(self) -> None:
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            window = WorkflowWindow.from_status(root, "quest", TOKEN, report())
            assert window is not None
            window.project(report())
            self.assertEqual(f"1 quest {TOKEN} 123-run-q {CONTROLLER} 7 17 0\n", window.path.read_text())
            self.assertTrue(window.ready(report(token=TOKEN)))
            self.assertFalse(window.ready(report(token=TOKEN), interaction=True))
            self.assertFalse(window.ready({**report(token=TOKEN), "held_keys": ["Left"]}))
            extra = {"id": "extra", "status": "running", "control_released": True}
            state = report(token=TOKEN)
            assert isinstance(state["scripts"], list)
            state["scripts"].append(extra)
            self.assertFalse(window.ready(state))
            with self.assertRaisesRegex(ClientError, "已变化"):
                window.ready(report(token=TOKEN, run="successor"))
            self.assertTrue(window.path.exists())
            successor = WorkflowWindow.from_status(root, "quest", "b" * 32, report())
            assert successor is not None
            with self.assertRaisesRegex(ClientError, "尚未确认"):
                successor.project(report(), seconds=25)
            successor.release()
            self.assertTrue(window.path.exists())
            window.release()
            self.assertFalse(window.path.exists())

    def test_protocol_variant_uses_only_explicit_matching_lease(self) -> None:
        with patch.dict(os.environ, {TOKEN_ENV: TOKEN}, clear=True):
            self.assertEqual("1 a b\n", interaction_line(1, "a b"))
            self.assertEqual("3 a b\n", interaction_line(3, "a b"))
            with patch.dict(os.environ, {INTERACTION_ENV: "b" * 32}):
                with self.assertRaises(ClientError):
                    interaction_line(3, "a b")
            with patch.dict(os.environ, {INTERACTION_ENV: TOKEN}):
                self.assertEqual(f"2 a b {TOKEN}\n", interaction_line(1, "a b"))
                self.assertEqual(f"4 a b {TOKEN}\n", interaction_line(3, "a b"))

    def test_cli_admits_only_matching_scoped_command_with_resident_survival(self) -> None:
        with TemporaryDirectory() as tmp, patch.dict(os.environ, {TOKEN_ENV: TOKEN}, clear=True):
            root = Path(tmp)
            backend = SimpleNamespace(root=root, name="beidou", instance="default")
            raw = {**report(token=TOKEN, interaction=True), "scene_generation": 17}
            goal = raw["observers"][0]["return_value"]
            goal["kind"] = "supply"
            window = WorkflowWindow.from_status(root, "supply", TOKEN, raw)
            assert window is not None
            (root / "state.json").touch()
            bridge = SimpleNamespace(directory=root, snapshot=lambda: raw)
            cmd = parser().parse_args(["shop", "open", "--npc-object-id", "81", "--npc-template-id", "9000040"])
            with (
                patch("beidou_pilot.bridge.BridgeClient", return_value=bridge),
                patch("beidou_pilot.shop.open_shop", return_value={"opened": True}) as opened,
            ):
                with self.assertRaisesRegex(ClientError, "Lua仍在控制"):
                    dispatch(backend, cmd)
                with window.interaction():
                    self.assertEqual({"opened": True}, dispatch(backend, cmd))
                    raw["scene_generation"] = 18
                    with self.assertRaisesRegex(ClientError, "没有可核对的交接"):
                        dispatch(backend, cmd)
                    raw["scene_generation"] = 17
                    with self.assertRaisesRegex(ClientError, "Lua仍在控制"):
                        dispatch(backend, parser().parse_args(["click", "31", "42"]))
                    goal["kind"] = "quest"
                    with self.assertRaisesRegex(ClientError, "没有可核对的交接"):
                        dispatch(backend, cmd)
                opened.assert_called_once_with(backend, 81, 9000040)

    def test_supervisor_retains_unknown_hold_without_cancel_or_second_lease(self) -> None:
        with TemporaryDirectory() as tmp, patch.dict(os.environ, {}, clear=True):
            root = Path(tmp)
            marker = root / "bot" / "workflow-input.conf"
            calls: list[list[str]] = []

            def runner(args: list[str], timeout: float) -> JsonObject:
                calls.append(args)
                self.assertEqual(["script", "status"], args)
                token = os.environ[TOKEN_ENV] if marker.exists() else None
                return {"ok": True, "data": report(token=token, interaction=bool(token))}

            supervisor = QuestSupervisor(root, runner=runner, direct=True)
            request = QuestRequest("request", "tester", "quest")
            with self.assertRaisesRegex(SupervisorError, "不可确认"):
                with supervisor._workflow_control(request):
                    supervisor._ensure_lua_released(request, "accept:talk", interaction=True)
                    self.assertTrue(marker.exists())
                    raise SupervisorError("原版结果不可确认", uncertain=True)
            self.assertGreaterEqual(len(calls), 2)
            self.assertTrue(marker.exists())
            self.assertTrue(supervisor.control_lease_path.exists())
            with self.assertRaisesRegex(SupervisorError, "未重放"):
                with supervisor._workflow_control(QuestRequest("another", "tester", "quest")):
                    self.fail("retained result must not open another lease")
            self.assertTrue(marker.exists())

    def test_confirmed_workflow_releases_only_own_marker_and_lease(self) -> None:
        with TemporaryDirectory() as tmp, patch.dict(os.environ, {}, clear=True):
            root = Path(tmp)
            marker = root / "bot" / "workflow-input.conf"

            def runner(args: list[str], timeout: float) -> JsonObject:
                self.assertEqual(["script", "status"], args)
                token = os.environ[TOKEN_ENV] if marker.exists() else None
                return {"ok": True, "data": report(token=token)}

            supervisor = QuestSupervisor(root, runner=runner, direct=True)
            request = QuestRequest("request", "tester", "quest")
            with supervisor._workflow_control(request):
                supervisor._ensure_lua_released(request, "navigate")
                self.assertTrue(marker.exists())
            self.assertFalse(marker.exists())
            self.assertFalse(supervisor.control_lease_path.exists())
