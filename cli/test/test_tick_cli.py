"""tick CLI 多会话文件协议合同；对端替身不证明真实游戏输入。"""

from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
from copy import deepcopy
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot.bridge import BridgeClient, BridgeScript
from beidou_pilot.cli import main
from beidou_pilot.errors import ClientError, JsonObject
from .test_bridge import BridgeFiles
from .test_native_scripts import script_state


TICK_SOURCE = "function main(context)\n    context.state.calls = (context.state.calls or 0) + 1\nend\n"


def tick_state(script_id: str, *, stopped: bool = False) -> BridgeScript:
    script = script_state(script_id, "cancelled" if stopped else "running", "stop_requested" if stopped else None)
    script.update(
        mode="tick",
        control_released=stopped,
        tick={
            "index": 4,
            "gear": 3,
            "time": 1.5,
            "delta": 0.008,
            "scene_generation": 1,
            "overrun": False,
            "budget_ms": 100,
            "overrun_policy": "abort",
            "abort_commit": True,
            "overruns": 0,
        },
        player={
            "moving": None if stopped else "right",
            "input_action": None,
            "action": None,
            "phase": "idle",
            "busy": False,
            "held": [] if stopped else ["right"],
            "reason": "",
            "effect": "unknown",
            "dispatched": False,
        },
    )
    return script


class TickCliContract(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.files = BridgeFiles(Path(temporary.name))
        self.enterContext(patch.dict(os.environ, self.files.environment))
        self.files.state.update(script=None, scripts=[])
        self.files.publish()
        self.client = BridgeClient(self.files.root)
        self.script_path = self.files.root / "tick.lua"
        self.script_path.write_text(TICK_SOURCE, encoding="utf-8")

    def cli(self, *arguments: str) -> tuple[int, JsonObject]:
        output = io.StringIO()
        with redirect_stdout(output):
            code = main(["--json", "--root", str(self.files.root), *arguments])
        return code, json.loads(output.getvalue())

    def test_autostart_distinguishes_verified_supply_handoff_from_script_exit(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import start_default_bot

        backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=self.files.root))
        for reason, released in ((None, True), ("supply_handoff", False), ("supply_handoff", True)):
            with (
                self.subTest(reason=reason, released=released),
                patch(
                    "beidou_pilot.cli.launch_script",
                    side_effect=[
                        {"status": "running", "script_id": "protection"},
                        *[
                            {"status": "running", "script_id": name}
                            for name in ("idle", "navigate", "follow", "hunt", "equipment", "ap", "sp")
                        ],
                        {"status": "completed", "script": {"return_reason": reason, "control_released": released}},
                    ],
                ),
                patch("beidou_pilot.cli.read_strategy_entry", return_value=(TICK_SOURCE, None)),
            ):
                (self.files.root / "bot-autostart.attempt").unlink(missing_ok=True)
                (self.files.root / "bot-behavior-sessions.json").unlink(missing_ok=True)
                if reason == "supply_handoff" and released:
                    result = start_default_bot(backend, self.client, TICK_SOURCE, {}, automatic=True)
                    self.assertEqual(result["handoff"], "supply")
                else:
                    with self.assertRaises(ClientError) as raised:
                        start_default_bot(backend, self.client, TICK_SOURCE, {}, automatic=True)
                    self.assertEqual(raised.exception.code, "bot_autostart_not_running")

    def test_default_bot_restarts_dynamic_only_after_dynamic_script_error(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import start_default_bot

        backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=self.files.root))
        survival_id = "a" * 32
        protection = {
            **tick_state(survival_id),
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.survival", "file": "lib/survival.lua"}],
        }
        fault = {
            **tick_state("b" * 32, stopped=True),
            "reason": "script_error",
            "error": "navigation fault",
            "module_root": protection["module_root"],
            "modules": [{"name": "lib.idle", "file": "lib/idle.lua"}],
        }
        self.files.state.update(script=fault, scripts=[protection, fault])
        self.files.publish()
        with (
            patch("beidou_pilot.cli.read_strategy_entry", return_value=(TICK_SOURCE, None)),
            patch(
                "beidou_pilot.cli.launch_script",
                side_effect=[
                    *[
                        {"status": "running", "script_id": name}
                        for name in ("idle", "navigate", "follow", "hunt", "equipment", "ap", "sp")
                    ],
                    {"status": "running", "script_id": "c" * 32},
                ],
            ) as start,
        ):
            result = start_default_bot(backend, self.client, TICK_SOURCE, {})
        self.assertEqual(8, start.call_count)
        self.assertEqual("main.lua", start.call_args.args[1].name)
        self.assertEqual(
            {
                "survival_session_id": survival_id,
                "behavior_sessions": {name: name for name in ("idle", "navigate", "follow", "hunt")},
                "growth_sessions": {name: name for name in ("equipment", "ap", "sp")},
                "plugin_root": "/opt/beidou-pilot/bot",
                "plugin_package_root": r"Z:\opt\beidou-pilot\bot",
            },
            start.call_args.kwargs["extra_context"],
        )
        self.assertEqual(survival_id, result["survival_session_id"])
        self.assertEqual("c" * 32, result["script_id"])

    def test_default_entry_binds_exact_explicitly_started_behavior_workers(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import start_default_bot

        root = r"Z:\opt\beidou-pilot\bot"
        guard, idle = "a" * 32, "b" * 32
        protection = {
            **tick_state(guard),
            "module_root": root,
            "modules": [{"name": "lib.survival", "file": "lib/survival.lua"}],
        }
        worker = {
            **tick_state(idle),
            "module_root": root,
            "modules": [
                {"name": "lib.idle", "file": "lib/idle.lua"},
                {"name": "lib.idle_resident", "file": "lib/idle_resident.lua"},
            ],
        }
        nav_id = "d" * 32
        navigation = {
            **tick_state(nav_id),
            "module_root": root,
            "modules": [{"name": "lib.navigate_resident", "file": "lib/navigate_resident.lua"}],
        }
        hunt_id, follow_id = "e" * 32, "f" * 32
        field_workers = [
            {
                **tick_state(session_id),
                "module_root": root,
                "modules": [{"name": f"lib.{kind}_resident", "file": f"lib/{kind}_resident.lua"}],
            }
            for kind, session_id in [("hunt", hunt_id), ("follow", follow_id)]
        ]
        growth = [
            {**tick_state(name), "module_root": root, "modules": [{"name": "lib.growth_resident"}]}
            for name in ("equipment", "ap", "sp")
        ]
        (self.files.root / "bot-behavior-sessions.json").write_text(
            json.dumps({"growth_" + name: name for name in ("equipment", "ap", "sp")})
        )
        self.files.state.update(script=worker, scripts=[protection, worker, navigation, *field_workers, *growth])
        self.files.publish()
        backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=self.files.root))
        with patch(
            "beidou_pilot.cli.launch_script", return_value={"status": "running", "script_id": "c" * 32}
        ) as start:
            start_default_bot(backend, self.client, TICK_SOURCE, {})
        start.assert_called_once()
        self.assertEqual(
            {
                "survival_session_id": guard,
                "behavior_sessions": {"idle": idle, "navigate": nav_id, "hunt": hunt_id, "follow": follow_id},
                "growth_sessions": {name: name for name in ("equipment", "ap", "sp")},
                "plugin_root": "/opt/beidou-pilot/bot",
                "plugin_package_root": r"Z:\opt\beidou-pilot\bot",
            },
            start.call_args.kwargs["extra_context"],
        )

    def test_behavior_unknown_admission_is_not_replayed(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import start_default_bot

        protection = {
            **tick_state("guard"),
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.survival", "file": "lib/survival.lua"}],
        }
        self.files.state.update(scripts=[protection])
        self.files.publish()
        backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=self.files.root))
        with (
            patch("beidou_pilot.cli.read_strategy_entry", return_value=(TICK_SOURCE, None)),
            patch("beidou_pilot.cli.launch_script", side_effect=ClientError("bridge_timeout", "unknown")) as start,
        ):
            with self.assertRaises(ClientError) as first:
                start_default_bot(backend, self.client, TICK_SOURCE, {})
            self.assertEqual("bot_behavior_unknown", first.exception.code)
            with self.assertRaises(ClientError) as raised:
                start_default_bot(backend, self.client, TICK_SOURCE, {})
        self.assertEqual("bot_behavior_unknown", raised.exception.code)
        self.assertEqual(1, start.call_count)

    def test_mandatory_session_unknown_automatic_admission_blocks_manual_start(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import start_default_bot

        root = r"Z:\opt\beidou-pilot\bot"
        existing = [
            {**tick_state(kind), "module_root": root, "modules": [{"name": marker}]}
            for kind, marker in [
                ("guard", "lib.survival"),
                *[(name, f"lib.{name}_resident") for name in ("idle", "navigate", "follow", "hunt")],
            ]
        ]
        for kind, expected, scripts in (("survival", "survival.lua", []), ("controller", "main.lua", existing)):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory(dir=self.files.root) as run_dir:
                self.files.state.update(scripts=scripts)
                self.files.publish()
                backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=Path(run_dir)))
                if kind == "controller":
                    growth = [
                        {**tick_state(name), "module_root": root, "modules": [{"name": "lib.growth_resident"}]}
                        for name in ("equipment", "ap", "sp")
                    ]
                    self.files.state["scripts"] = [*scripts, *growth]
                    self.files.publish()
                    (Path(run_dir) / "bot-behavior-sessions.json").write_text(
                        json.dumps({"growth_" + name: name for name in ("equipment", "ap", "sp")})
                    )
                with (
                    patch("beidou_pilot.cli.read_strategy_entry", return_value=(TICK_SOURCE, None)),
                    patch(
                        "beidou_pilot.cli.launch_script", side_effect=ClientError("bridge_timeout", "unknown")
                    ) as start,
                ):
                    with self.assertRaises(ClientError) as first:
                        start_default_bot(backend, self.client, TICK_SOURCE, {}, automatic=True)
                    self.assertEqual("bridge_timeout", first.exception.code)
                    with self.assertRaises(ClientError) as retry:
                        start_default_bot(backend, self.client, TICK_SOURCE, {})
                    self.assertEqual("bot_behavior_unknown", retry.exception.code)
                    self.assertEqual({"behavior": kind}, retry.exception.details)
                start.assert_called_once()
                self.assertEqual(expected, start.call_args.args[1].name)

    def test_behavior_restarts_only_confirmed_released_worker(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import start_default_bot

        root = r"Z:\opt\beidou-pilot\bot"
        guard = {**tick_state("guard"), "module_root": root, "modules": [{"name": "lib.survival"}]}
        workers = [
            {
                **tick_state(kind, stopped=(kind == "idle")),
                "module_root": root,
                "modules": [{"name": f"lib.{kind}_resident"}],
            }
            for kind in ("idle", "navigate", "follow", "hunt")
        ]
        growth = [
            {**tick_state(name), "module_root": root, "modules": [{"name": "lib.growth_resident"}]}
            for name in ("equipment", "ap", "sp")
        ]
        self.files.state.update(scripts=[guard, *workers, *growth])
        self.files.publish()
        ids = {kind: kind for kind in ("idle", "navigate", "follow", "hunt")}
        ids.update({"growth_" + name: name for name in ("equipment", "ap", "sp")})
        (self.files.root / "bot-behavior-sessions.json").write_text(json.dumps(ids))
        backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=self.files.root))
        with (
            patch("beidou_pilot.cli.read_strategy_entry", return_value=(TICK_SOURCE, None)),
            patch(
                "beidou_pilot.cli.launch_script",
                side_effect=[
                    {"status": "running", "script_id": "new-idle"},
                    {"status": "running", "script_id": "main"},
                ],
            ) as start,
        ):
            result = start_default_bot(backend, self.client, TICK_SOURCE, {})
        self.assertEqual("new-idle", result["behavior_sessions"]["idle"])
        self.assertEqual(["idle_resident.lua", "main.lua"], [call.args[1].name for call in start.call_args_list])

    def test_behavior_journal_failures_stop_before_next_publication(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import start_default_bot

        guard = {
            **tick_state("guard"),
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.survival"}],
        }
        self.files.state.update(scripts=[guard])
        self.files.publish()
        backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=self.files.root))
        replace = os.replace
        for fail_at in (1, 2):
            with self.subTest(fail_at=fail_at):
                journal = self.files.root / "bot-behavior-sessions.json"
                journal.unlink(missing_ok=True)
                calls = 0

                def fail_replace(source, target):
                    nonlocal calls
                    calls += 1
                    if calls == fail_at:
                        raise OSError("disk failure")
                    return replace(source, target)

                with (
                    patch("beidou_pilot.cli.read_strategy_entry", return_value=(TICK_SOURCE, None)),
                    patch("beidou_pilot.cli.os.replace", side_effect=fail_replace),
                    patch(
                        "beidou_pilot.cli.launch_script", return_value={"status": "running", "script_id": "idle-id"}
                    ) as launch,
                ):
                    with self.assertRaises(ClientError) as raised:
                        start_default_bot(backend, self.client, TICK_SOURCE, {})
                self.assertEqual("bot_behavior_record_failed", raised.exception.code)
                self.assertEqual(fail_at - 1, launch.call_count)
                if fail_at == 2:
                    self.assertEqual({"survival": "guard", "idle": None}, json.loads(journal.read_text()))

    def test_behavior_missing_history_does_not_prove_release(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import start_default_bot

        protection = {
            **tick_state("guard"),
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.survival", "file": "lib/survival.lua"}],
        }
        self.files.state.update(scripts=[protection])
        self.files.publish()
        (self.files.root / "bot-behavior-sessions.json").write_text(json.dumps({"idle": "old"}))
        backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=self.files.root))
        with patch("beidou_pilot.cli.launch_script") as start:
            with self.assertRaises(ClientError) as raised:
                start_default_bot(backend, self.client, TICK_SOURCE, {})
        self.assertEqual("bot_behavior_unknown", raised.exception.code)
        start.assert_not_called()

    def test_uncertain_worker_start_is_never_replayed(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import start_default_bot

        protection = {
            **tick_state("a" * 32),
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.survival", "file": "lib/survival.lua"}],
        }
        self.files.state.update(scripts=[protection])
        self.files.publish()
        backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=self.files.root))
        with (
            patch("beidou_pilot.cli.read_strategy_entry", return_value=(TICK_SOURCE, None)),
            patch("beidou_pilot.cli.launch_script", side_effect=RuntimeError("admission unknown")) as start,
        ):
            with self.assertRaises(RuntimeError):
                start_default_bot(backend, self.client, TICK_SOURCE, {})
            with self.assertRaises(ClientError) as raised:
                start_default_bot(backend, self.client, TICK_SOURCE, {})
        self.assertEqual("bot_behavior_unknown", raised.exception.code)
        self.assertEqual(1, start.call_count)

    def test_growth_marker_requires_bundled_root(self) -> None:
        from beidou_pilot.bot_package import is_growth_script

        worker = {
            **tick_state("d" * 32),
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.growth_resident", "file": "lib/growth_resident.lua"}],
        }
        self.assertTrue(is_growth_script(worker))
        worker["module_root"] = "/work/scripts"
        self.assertFalse(is_growth_script(worker))

    def test_existing_growth_worker_is_not_replayed(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import start_default_bot

        worker = {
            **tick_state("d" * 32),
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.growth_resident", "file": "lib/growth_resident.lua"}],
        }
        protection = {
            **tick_state("a" * 32),
            "module_root": worker["module_root"],
            "modules": [{"name": "lib.survival", "file": "lib/survival.lua"}],
        }
        behavior = [
            {**tick_state(name), "module_root": worker["module_root"], "modules": [{"name": f"lib.{name}_resident"}]}
            for name in ("idle", "navigate", "follow", "hunt")
        ]
        self.files.state.update(scripts=[protection, worker, *behavior])
        self.files.publish()
        backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=self.files.root))
        with patch("beidou_pilot.cli.launch_script") as start:
            with self.assertRaises(ClientError) as raised:
                start_default_bot(backend, self.client, TICK_SOURCE, {})
        self.assertEqual("bot_behavior_unknown", raised.exception.code)
        start.assert_not_called()

    def test_rebinds_persisted_live_worker_ids(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import start_default_bot

        ids = {name: name for name in ("equipment", "ap", "sp")}
        (self.files.root / "bot-growth-start.attempt").touch()
        (self.files.root / "bot-growth-sessions.json").write_text(json.dumps(ids))
        root = r"Z:\opt\beidou-pilot\bot"
        workers = [
            {
                **tick_state(value),
                "module_root": root,
                "modules": [{"name": "lib.growth_resident", "file": "lib/growth_resident.lua"}],
            }
            for value in ids.values()
        ]
        protection = {
            **tick_state("guard"),
            "module_root": root,
            "modules": [{"name": "lib.survival", "file": "lib/survival.lua"}],
        }
        behavior = [
            {**tick_state(name), "module_root": root, "modules": [{"name": f"lib.{name}_resident"}]}
            for name in ("idle", "navigate", "follow", "hunt")
        ]
        self.files.state.update(scripts=[protection, *workers, *behavior])
        self.files.publish()
        backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=self.files.root))
        with patch("beidou_pilot.cli.launch_script", return_value={"status": "running", "script_id": "main"}) as start:
            result = start_default_bot(backend, self.client, TICK_SOURCE, {})
        self.assertEqual(ids, result["growth_sessions"])
        self.assertEqual(ids, start.call_args.kwargs["extra_context"]["growth_sessions"])
        start.assert_called_once()

    def test_restarts_workers_only_after_clean_supply_handoff(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import start_default_bot

        ids = {name: name for name in ("equipment", "ap", "sp")}
        (self.files.root / "bot-growth-start.attempt").touch()
        mapping = self.files.root / "bot-growth-sessions.json"
        mapping.write_text(json.dumps(ids))
        root = r"Z:\opt\beidou-pilot\bot"
        workers = [
            {
                **tick_state(value),
                "status": "completed",
                "module_root": root,
                "modules": [{"name": "lib.growth_resident", "file": "lib/growth_resident.lua"}],
                "return_reason": "supply_handoff",
                "control_released": True,
            }
            for value in ids.values()
        ]
        guard = {
            **tick_state("guard"),
            "module_root": root,
            "modules": [{"name": "lib.survival", "file": "lib/survival.lua"}],
        }
        workers[0]["control_released"] = False
        behavior = [
            {**tick_state(name), "module_root": root, "modules": [{"name": f"lib.{name}_resident"}]}
            for name in ("idle", "navigate", "follow", "hunt")
        ]
        self.files.state.update(scripts=[guard, *workers, *behavior])
        self.files.publish()
        backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=self.files.root))
        with patch("beidou_pilot.cli.launch_script") as start:
            with self.assertRaises(ClientError) as raised:
                start_default_bot(backend, self.client, TICK_SOURCE, {})
        self.assertEqual("bot_behavior_unknown", raised.exception.code)
        start.assert_not_called()
        self.assertEqual(ids, json.loads(mapping.read_text()))
        workers[0]["control_released"] = True
        self.files.publish()
        fresh = {name: "fresh-" + name for name in ids}
        with (
            patch("beidou_pilot.cli.read_strategy_entry", return_value=("function main() end", {})),
            patch(
                "beidou_pilot.cli.launch_script",
                side_effect=[{"status": "running", "script_id": value} for value in (*fresh.values(), "main")],
            ) as start,
        ):
            self.assertEqual(fresh, start_default_bot(backend, self.client, TICK_SOURCE, {})["growth_sessions"])
        self.assertEqual(4, start.call_count)
        journal = json.loads((self.files.root / "bot-behavior-sessions.json").read_text())
        self.assertEqual(fresh, {name: journal["growth_" + name] for name in fresh})

    def test_quick_actions_delegate_locking_to_their_workflows(self) -> None:
        for command, function in (("supply", "quick_supply.quick_supply"), ("revive", "quick_revive.quick_revive")):
            with (
                self.subTest(command=command),
                patch("beidou_pilot.cli.control", side_effect=AssertionError("must not acquire the outer input lock")),
                patch(f"beidou_pilot.{function}", return_value={"status": "confirmed", "message": "done"}) as workflow,
            ):
                code, response = self.cli("quick", command, "--instance-id", "run-native", "--character-id", "22")
                self.assertEqual(code, 0)
                self.assertEqual(response["data"]["status"], "confirmed")
                self.assertEqual(workflow.call_args.args[1:], ("run-native", 22))

    def start_cli(self, *arguments: str) -> subprocess.Popen[str]:
        environment = {
            **os.environ,
            "PYTHONPATH": str(Path(__file__).resolve().parents[1]),
            "PYTHONDONTWRITEBYTECODE": "1",
        }
        process = subprocess.Popen(
            [sys.executable, "-m", "beidou_pilot", "--json", "--root", str(self.files.root), *arguments],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=environment,
        )
        self.addCleanup(self.finish_process, process)
        return process

    @staticmethod
    def finish_process(process: subprocess.Popen[str]) -> None:
        if process.poll() is None:
            process.kill()
        process.communicate()

    def test_status_lists_sessions_and_selects_an_older_session_readonly(self) -> None:
        first, latest = tick_state("a" * 32), tick_state("b" * 32)
        self.files.state.update(script=latest, scripts=[first, latest])
        self.files.publish()
        code, report = self.cli("script", "status", "--session", first["id"])
        self.assertEqual(0, code, report)
        self.assertEqual(first, report["data"]["script"])
        self.assertEqual([first, latest], report["data"]["scripts"])
        code, report = self.cli("script", "status")
        self.assertEqual((0, latest), (code, report["data"]["script"]))
        code, report = self.cli("script", "status", "--session", "c" * 32)
        self.assertEqual((2, "script_session_mismatch"), (code, report["error"]["code"]))
        self.assertFalse((self.files.directory / "command.txt").exists())

    def test_snapshot_and_status_consume_sanitized_native_terminal_scripts(self) -> None:
        # 按当前共享Runtime投影维护的脱敏结构；身份、计数和时间固定化，不保留运行原件。
        native_script = json.loads(
            """{
                "id": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "mode": "tick",
                "status": "completed", "reason": "script_returned", "error": null,
                "resumes": 4, "budget_yields": 0, "last_resume_us": 12.5, "max_resume_us": 18.25,
                "control_released": true,
                "tick": {
                    "index": 4, "gear": 4, "time": 1.5, "delta": 0.008, "scene_generation": 1,
                    "overrun": false, "overruns": 0, "budget_ms": 100,
                    "overrun_policy": "abort", "abort_commit": true,
                    "profile": {
                        "scope": "runtime_lifetime", "host_tick_calls": 4,
                        "active_frames": 4, "reentrant_tick_calls": 0,
                        "tick": {"samples": 4, "total_us": 80, "max_us": 30},
                        "observe": {"samples": 4, "total_us": 8, "max_us": 3},
                        "refresh_core": {"samples": 4, "total_us": 40, "max_us": 15},
                        "lua": {"samples": 4, "total_us": 25, "max_us": 18.25}
                    }
                },
                "player": {
                    "moving": null, "input_action": null, "action": null,
                    "phase": "idle", "busy": false, "held": [], "reason": "native_jump_input_consumed",
                    "effect": "unknown", "dispatched": true
                }
            }"""
        )
        for backend, status, reason, player_reason, dispatched in (("beidou", "cancelled", "time_limit", "", False),):
            with self.subTest(backend=backend):
                self.files.register(backend)
                script = deepcopy(native_script)
                script.update(status=status, reason=reason)
                script["player"].update(reason=player_reason, dispatched=dispatched)
                self.files.state.update(
                    script=script,
                    scripts=[script],
                    command={"id": "native-command", "status": status, "reason": reason},
                )
                self.files.publish()
                with patch.dict(os.environ, self.files.environment):
                    state = BridgeClient(self.files.root, backend).snapshot()
                    code, report = self.cli("script", "status", "--session", script["id"])
                self.assertEqual(script, state["script"])
                self.assertEqual([script], state["scripts"])
                for projected in (state["script"], state["scripts"][0]):
                    self.assertNotIn("input_settled", projected["player"])
                    self.assertNotIn("control_released", projected["player"])
                    self.assertTrue(projected["control_released"])
                self.assertEqual((0, script), (code, report["data"]["script"]))
                self.assertFalse((self.files.directory / "command.txt").exists())

    def test_snapshot_keeps_held_input_separate_from_current_native_action(self) -> None:
        for player in (
            {"input_action": "skill", "input_skill_id": 1001004, "action": "attack", "held": ["right", "skill"]},
            {
                "input_action": "use_item",
                "input_item_id": 2000000,
                "action": "skill",
                "skill_id": 1001004,
                "held": ["right", "use_item"],
            },
            {"input_action": None, "action": "skill", "skill_id": 1001004, "held": ["right"]},
        ):
            with self.subTest(player=player):
                script = tick_state("a" * 32)
                script["player"].update(player, phase="running", busy=True)
                self.files.state.update(script=script, scripts=[script])
                self.files.publish()
                self.assertEqual(script["player"], self.client.snapshot()["scripts"][0]["player"])

    def test_snapshot_accepts_each_native_semantic_action(self) -> None:
        for action in ("jump", "attack", "skill", "use_item", "return_scroll", "pickup"):
            with self.subTest(action=action):
                script = tick_state("a" * 32)
                held = ["right"] if action == "return_scroll" else ["right", action]
                script["player"].update(
                    input_action=action,
                    action=None if action == "return_scroll" else action,
                    held=held,
                    phase="running",
                    busy=True,
                )
                if action == "skill":
                    script["player"].update(input_skill_id=1001004, skill_id=1001004)
                elif action == "use_item":
                    script["player"].update(input_item_id=2000000, item_id=2000000)
                elif action == "return_scroll":
                    script["player"].update(input_item_id=2030004)
                self.files.state.update(script=script, scripts=[script])
                self.files.publish()
                self.assertEqual(script["player"], self.client.snapshot()["script"]["player"])

    def test_script_status_accepts_inflight_revive_action_without_held_key(self) -> None:
        script = tick_state("b" * 32)
        script["player"].update(
            input_action="revive",
            action=None,
            phase="running",
            busy=True,
            held=[],
            reason="revive_request_dispatched",
            dispatched=True,
        )
        self.files.state.update(script=script, scripts=[script])
        self.files.publish()

        state = self.client.snapshot()
        code, report = self.cli("script", "status", "--session", script["id"])

        self.assertEqual("revive", state["script"]["player"]["input_action"])
        self.assertEqual((0, script), (code, report["data"]["script"]))
        self.assertFalse((self.files.directory / "command.txt").exists())

    def test_snapshot_accepts_held_input_before_native_action_starts_or_idle_is_known(self) -> None:
        for phase, busy in (("idle", False), ("unknown", None)):
            with self.subTest(phase=phase):
                script = tick_state("a" * 32)
                script["player"].update(
                    input_action="skill",
                    input_skill_id=1001004,
                    held=["right", "skill"],
                    phase=phase,
                    busy=busy,
                )
                self.files.state.update(script=script, scripts=[script])
                self.files.publish()
                self.assertEqual(script["player"], self.client.snapshot()["script"]["player"])

    def test_run_completes_after_input_release_while_native_animation_continues(self) -> None:
        def peer() -> list[str]:
            request = self.files.command()
            script = tick_state(request[6], stopped=True)
            script.update(status="completed", reason="script_returned")
            script["player"].update(action="skill", skill_id=1001004, phase="running", busy=True)
            self.files.state.update(
                script=script,
                scripts=[script],
                command={"id": request[3], "status": "completed", "reason": "script_returned"},
            )
            self.files.publish()
            return request

        with ThreadPoolExecutor(max_workers=1) as pool:
            native = pool.submit(peer)
            report = self.client.run_script(code=TICK_SOURCE)
            request = native.result(2)
        self.assertEqual((request[6], "completed"), (report["script_id"], report["status"]))
        self.assertTrue(report["script"]["control_released"])
        self.assertEqual(("skill", True), (report["script"]["player"]["action"], report["script"]["player"]["busy"]))
        self.assertEqual(request, self.files.command(), "终态后的动画不应触发取消或重放")

    def test_terminal_session_still_requires_own_release_when_shared_player_is_idle(self) -> None:
        for operation in ("run", "cancel"):
            with self.subTest(operation=operation):
                target = tick_state("a" * 32)
                self.files.state.update(
                    script=target if operation == "cancel" else None,
                    scripts=[target] if operation == "cancel" else [],
                )
                previous = self.files.state["command"]["id"]
                self.files.publish()

                def peer() -> list[str]:
                    request = self.files.command(previous)
                    script = tick_state(request[6], stopped=True)
                    script.update(status="completed" if operation == "run" else "cancelled", control_released=False)
                    self.files.state.update(
                        script=script,
                        scripts=[script],
                        command={"id": request[3], "status": "completed", "reason": None},
                    )
                    self.files.publish()
                    return request

                with ThreadPoolExecutor(max_workers=1) as pool:
                    native = pool.submit(peer)
                    with self.assertRaises(ClientError) as unconfirmed:
                        if operation == "run":
                            self.client.run_script(code=TICK_SOURCE)
                        else:
                            self.client.cancel_script(target["id"])
                    request = native.result(2)
                self.assertEqual("bridge_release_unconfirmed", unconfirmed.exception.code)
                self.assertFalse(unconfirmed.exception.details["script"]["control_released"])
                player = unconfirmed.exception.details["script"]["player"]
                self.assertIsNone(player["input_action"])
                self.assertEqual([], player["held"])
                self.assertNotIn("input_settled", player)
                self.assertNotIn("control_released", player)
                self.assertEqual(request, self.files.command())

    def test_cancel_confirms_only_session_release_while_shared_player_keeps_another_input(self) -> None:
        target, sibling = tick_state("a" * 32), tick_state("b" * 32)
        player = deepcopy(target["player"])
        player.update(
            input_action="use_item",
            input_item_id=2000000,
            action="skill",
            skill_id=1001004,
            phase="running",
            busy=True,
            held=["right", "use_item"],
        )
        target["player"] = deepcopy(player)
        sibling["player"] = deepcopy(player)
        self.files.state.update(script=sibling, scripts=[target, sibling], held_keys=[39])
        self.files.publish()

        def peer() -> list[str]:
            request = self.files.command()
            target.update(status="cancelled", reason="stop_requested", control_released=True)
            self.files.state["command"] = {"id": request[3], "status": "completed", "reason": None}
            self.files.publish()
            return request

        with ThreadPoolExecutor(max_workers=1) as pool:
            native = pool.submit(peer)
            report = self.client.cancel_script(target["id"])
            request = native.result(2)
        self.assertEqual(["cancel_script", "0", target["id"]], request[4:])
        self.assertEqual(("cancelled", True, [39]), (report["status"], report["control_released"], report["held_keys"]))
        self.assertEqual(player, report["script"]["player"])
        self.assertNotIn("control_released", report["script"]["player"])
        self.assertEqual("already_stopped", self.client.cancel_script(target["id"])["status"])
        self.assertEqual(request, self.files.command())

    def test_run_releases_admission_locks_for_another_tick_start_and_targeted_cancel(self) -> None:
        first_cli = self.start_cli("script", "run", str(self.script_path), "--continuous")
        first_request = self.files.command()
        first = tick_state(first_request[6])
        self.files.state.update(
            script=first,
            scripts=[first],
            held_keys=[39],
            command={"id": first_request[3], "status": "running", "reason": None},
        )
        self.files.publish()
        second_cli = self.start_cli("script", "start", str(self.script_path), "--continuous")
        second_request = self.files.command(first_request[3])
        self.assertEqual(["script", "0"], second_request[4:6])
        second = tick_state(second_request[6])
        self.files.state.update(
            script=second,
            scripts=[first, second],
            held_keys=[37, 39],
            command={"id": second_request[3], "status": "running", "reason": None},
        )
        self.files.publish()
        output, errors = second_cli.communicate(timeout=2)
        self.assertEqual(0, second_cli.returncode, errors + output)
        self.assertEqual(second["id"], json.loads(output)["data"]["script_id"])
        self.assertIsNone(first_cli.poll(), "其他会话的受理不能结束第一个run等待")

        cancel_cli = self.start_cli("script", "cancel", "--session", first["id"])
        cancel_request = self.files.command(second_request[3])
        self.assertEqual(["cancel_script", "0", first["id"]], cancel_request[4:])
        lines = (self.files.directory / "command.txt").read_text().splitlines()
        self.assertEqual(1, len(lines), "取消必须沿用原生单行命令格式")
        first = tick_state(first["id"], stopped=True)
        self.files.state.update(
            script=second,
            scripts=[first, second],
            held_keys=[37],
            command={"id": cancel_request[3], "status": "completed", "reason": None},
        )
        self.files.publish()
        output, errors = cancel_cli.communicate(timeout=2)
        self.assertEqual(0, cancel_cli.returncode, errors + output)
        cancellation = json.loads(output)["data"]
        self.assertEqual(
            ("cancelled", True, [37]),
            (cancellation["status"], cancellation["control_released"], cancellation["held_keys"]),
        )
        output, errors = first_cli.communicate(timeout=2)
        self.assertEqual(0, first_cli.returncode, errors + output)
        report = json.loads(output)["data"]
        self.assertEqual(
            (first["id"], first_request[3], "cancelled"),
            (report["script"]["id"], report["request_id"], report["status"]),
        )
        self.assertEqual(
            (second["id"], "running", [37]),
            (
                report["last_state"]["script"]["id"],
                report["last_state"]["script"]["status"],
                report["last_state"]["held_keys"],
            ),
        )
        self.assertEqual("already_stopped", self.client.cancel_script(first["id"])["status"])
        self.assertEqual(cancel_request, self.files.command())

    def test_start_reports_an_accepted_draining_tick_error_without_claiming_release(self) -> None:
        def peer() -> list[str]:
            request = self.files.command()
            script = tick_state(request[6])
            script.update(reason="tick_overrun", error="tick execution budget exceeded")
            script["player"].update(action="attack", phase="running", busy=True, held=["attack"])
            self.files.state.update(
                script=script,
                scripts=[script],
                held_keys=[18],
                command={"id": request[3], "status": "running", "reason": None},
            )
            self.files.publish()
            return request

        with ThreadPoolExecutor(max_workers=1) as pool:
            native = pool.submit(peer)
            with self.assertRaises(ClientError) as failure:
                self.client.run_script(code=TICK_SOURCE, wait_for_start=True, timeout=0.25)
            request = native.result(2)
        self.assertEqual("bridge_script_error", failure.exception.code)
        self.assertIn("已受理", failure.exception.message)
        self.assertNotIn("已停止", failure.exception.message)
        report = failure.exception.details
        self.assertEqual(
            (request[3], request[6], "running", False),
            (report["request_id"], report["script_id"], report["status"], report["script"]["control_released"]),
        )
        self.assertEqual([18], report["last_state"]["held_keys"])
        self.assertEqual(request, self.files.command(), "受理后的错误报告不应取消或重放会话")

    def test_run_waits_for_draining_error_terminal_without_holding_admission_lock(self) -> None:
        first_cli = self.start_cli("script", "run", str(self.script_path), "--continuous")
        first_request = self.files.command()
        first = tick_state(first_request[6])
        first.update(reason="tick_overrun", error="tick execution budget exceeded")
        self.files.state.update(
            script=first,
            scripts=[first],
            held_keys=[18],
            command={"id": first_request[3], "status": "running", "reason": None},
        )
        self.files.publish()
        second_cli = self.start_cli("script", "start", str(self.script_path), "--continuous")
        second_request = self.files.command(first_request[3])
        second = tick_state(second_request[6])
        self.files.state.update(
            script=second,
            scripts=[first, second],
            held_keys=[18, 39],
            command={"id": second_request[3], "status": "running", "reason": None},
        )
        self.files.publish()
        output, errors = second_cli.communicate(timeout=2)
        self.assertEqual(0, second_cli.returncode, errors + output)
        self.assertIsNone(first_cli.poll(), "同步run须等错误会话排空及输入释放，不能把error字段当成终态")
        first = tick_state(first["id"], stopped=True)
        first.update(reason="tick_overrun", error="tick execution budget exceeded")
        self.files.state.update(scripts=[first, second], held_keys=[39])
        self.files.publish()
        output, errors = first_cli.communicate(timeout=2)
        self.assertEqual(2, first_cli.returncode, errors + output)
        failure = json.loads(output)["error"]
        self.assertEqual("bridge_script_error", failure["code"])
        report = failure["details"]
        self.assertEqual(
            (first_request[3], first["id"], "cancelled", True),
            (report["request_id"], report["script_id"], report["status"], report["script"]["control_released"]),
        )
        self.assertEqual(
            (second["id"], [39]), (report["last_state"]["script"]["id"], report["last_state"]["held_keys"])
        )

    def test_cancel_file_targets_only_its_session_when_another_session_holds_keys(self) -> None:
        cancel_file = self.files.root / "cancel"
        sibling = tick_state("b" * 32)

        def peer() -> None:
            request = self.files.command()
            target = tick_state(request[6])
            self.files.state.update(
                script=sibling,
                scripts=[target, sibling],
                held_keys=[39],
                command={"id": request[3], "status": "running", "reason": None},
            )
            self.files.publish()
            cancel_file.touch()
            cancel = self.files.command(request[3])
            self.assertEqual(["cancel_script", "0", target["id"]], cancel[4:])
            self.files.state.update(
                scripts=[tick_state(target["id"], stopped=True), sibling],
                command={"id": cancel[3], "status": "completed", "reason": None},
            )
            self.files.publish()

        with ThreadPoolExecutor(max_workers=1) as pool:
            native = pool.submit(peer)
            report = self.client.run_script(code=TICK_SOURCE, seconds=None, cancel_file=cancel_file)
            native.result(2)
        self.assertTrue(report["cancelled"])
        self.assertEqual(report["script_id"], report["script"]["id"])
        self.assertEqual(
            ("running", [39]), (report["last_state"]["script"]["status"], report["last_state"]["held_keys"])
        )

    def test_batch_rejects_script_actions_that_need_file_preprocessing(self) -> None:
        batch = self.files.root / "batch.json"
        for words in (["script", "run", "/work/scripts/tick.lua"], ["script", "describe", "/work/tick.lua"]):
            with self.subTest(words=words):
                batch.write_text(json.dumps([words]))
                code, report = self.cli("batch", "--file", str(batch))
                self.assertEqual(2, code, report)
                self.assertEqual("usage", report["error"]["code"])
                self.assertEqual(0, report["error"]["details"]["index"])
                self.assertFalse((self.files.directory / "command.txt").exists())

    def test_invalid_execution_config_does_not_copy_or_publish_a_script(self) -> None:
        with self.assertRaises(ClientError) as invalid:
            self.client.run_script(code="-- @tick.overrun retry\nfunction main(context) end")
        self.assertEqual("invalid_strategy_metadata", invalid.exception.code)
        self.assertFalse((self.files.directory / "scripts").exists())
        self.assertFalse((self.files.directory / "command.txt").exists())

    def test_snapshot_keeps_the_exact_selected_tick_gear(self) -> None:
        for gear in (1, 2, 3, 4):
            with self.subTest(gear=gear):
                script = tick_state("a" * 32)
                script["tick"]["gear"] = gear
                self.files.state.update(script=script, scripts=[script])
                self.files.publish()
                self.assertEqual(gear, self.client.snapshot()["scripts"][0]["tick"]["gear"])

    def test_snapshot_keeps_positive_int32_input_and_actual_ids(self) -> None:
        for field, action_field, action in (
            ("input_skill_id", "input_action", "skill"),
            ("input_item_id", "input_action", "use_item"),
            ("skill_id", "action", "skill"),
            ("item_id", "action", "use_item"),
        ):
            for identifier in (1, 0x7FFFFFFF):
                with self.subTest(field=field, identifier=identifier):
                    script = tick_state("a" * 32)
                    script["player"].update({field: identifier, action_field: action})
                    self.files.state.update(script=script, scripts=[script])
                    self.files.publish()
                    self.assertEqual(identifier, self.client.snapshot()["script"]["player"][field])

    def package_directory(self, entry: str, modules: dict[str, str] | None = None) -> Path:
        self.package_serial = getattr(self, "package_serial", 0) + 1
        directory = self.files.root / ("policy-" + str(self.package_serial))
        directory.mkdir()
        (directory / "main.lua").write_text(entry, encoding="utf-8")
        for name, source in (modules or {}).items():
            path = directory / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(source, encoding="utf-8")
        return directory

    def test_script_return_failure_is_visible_and_not_reported_as_cancelled(self) -> None:
        def peer() -> list[str]:
            request = self.files.command()
            failed = tick_state(request[6], stopped=True)
            failed.update(
                status="failed",
                reason="script_failed",
                error="navigation_failed",
                return_value="failed",
                return_reason="navigation_failed",
                log_tail=["game.log diagnostic"],
            )
            self.files.state.update(
                script=failed,
                scripts=[failed],
                held_keys=[],
                command={"id": request[3], "status": "failed", "reason": "script_failed"},
            )
            self.files.publish()
            return request

        with ThreadPoolExecutor(max_workers=1) as pool:
            native = pool.submit(peer)
            code, report = self.cli("script", "run", str(self.script_path), "--seconds", ".3")
            request = native.result(2)
        self.assertEqual(2, code)
        failure = report["error"]
        self.assertEqual("bridge_script_error", failure["code"])
        detail = failure["details"]
        self.assertEqual(
            ("failed", "script_failed", "navigation_failed"),
            (detail["status"], detail["script"]["reason"], detail["script"]["return_reason"]),
        )
        self.assertEqual(["game.log diagnostic"], detail["script"]["log_tail"])
        status_code, status_report = self.cli("script", "status", "--session", request[6])
        self.assertEqual(0, status_code, status_report)
        self.assertEqual(
            ("failed", "failed", "navigation_failed", ["game.log diagnostic"]),
            (
                status_report["data"]["script"]["status"],
                status_report["data"]["script"]["return_value"],
                status_report["data"]["script"]["return_reason"],
                status_report["data"]["script"]["log_tail"],
            ),
        )

    def test_script_file_auto_detects_lib_root_and_cli_budget_override(self) -> None:
        directory = self.files.root / "temporary-package"
        library = directory / "lib"
        library.mkdir(parents=True)
        (library / "terrain.lua").write_text("return {}\n", encoding="utf-8")
        script = directory / "probe.lua"
        script.write_text(
            "-- @tick.budget_ms 100\nlocal terrain = require('lib.terrain')\nfunction main(context)\nend\n",
            encoding="utf-8",
        )

        def peer() -> list[str]:
            request = self.files.command()
            script_state_value = tick_state(request[6], stopped=True)
            script_state_value.update(
                status="completed", reason="script_returned", module_root=str(directory.resolve())
            )
            script_state_value["tick"]["budget_ms"] = 250
            self.files.state.update(
                script=script_state_value,
                scripts=[script_state_value],
                held_keys=[],
                command={"id": request[3], "status": "completed", "reason": "script_returned"},
            )
            self.files.publish()
            return request

        with ThreadPoolExecutor(max_workers=1) as pool:
            native = pool.submit(peer)
            code, report = self.cli("script", "run", str(script), "--budget-ms", "250", "--seconds", ".3")
            request = native.result(2)
        self.assertEqual(0, code, report)
        package = self.files.directory / "scripts" / (request[6] + ".package")
        source = (self.files.directory / "scripts" / (request[6] + ".lua")).read_text(encoding="utf-8")
        self.assertEqual(str(directory.resolve()) + "\n", package.read_text(encoding="utf-8"))
        self.assertIn("-- @tick.budget_ms 250", source)
        self.assertNotIn("-- @tick.budget_ms 100", source)
        self.assertEqual(250, report["data"]["script"]["tick"]["budget_ms"])

    def test_missing_lib_root_reports_actionable_package_error_before_publication(self) -> None:
        source = self.files.root / "tmp-script.lua"
        source.write_text("local lib = require('lib.terrain')\nfunction main(context)\nend\n", encoding="utf-8")
        code, report = self.cli("script", "run", str(source))
        self.assertEqual(2, code)
        self.assertEqual("script_package_root_missing", report["error"]["code"])
        self.assertIn("--package-root", report["error"]["message"])
        self.assertFalse((self.files.directory / "command.txt").exists())

    def test_directory_package_publishes_require_root_and_projects_loaded_modules(self) -> None:
        directory = self.package_directory(
            ""
            "-- @option[type=int,opt,default=2] ticks 观察次数\n"
            'local lib = require("lib.value")\n'
            'function main(context)\n    return "done"\nend\n',
            {"lib/value.lua": "return {}\n"},
        )
        modules = [{"name": "lib.value", "file": str(directory.resolve() / "lib/value.lua")}]

        def peer() -> list[str]:
            request = self.files.command()
            script = tick_state(request[6], stopped=True)
            script.update(
                status="completed",
                reason="script_returned",
                module_root=str(directory.resolve()),
                modules=modules,
            )
            self.files.state.update(
                script=script,
                scripts=[script],
                command={"id": request[3], "status": "completed", "reason": "script_returned"},
            )
            self.files.publish()
            return request

        with ThreadPoolExecutor(max_workers=1) as pool:
            native = pool.submit(peer)
            code, report = self.cli("script", "run", str(directory), "--ticks", "4", "--seconds", ".3")
            request = native.result(2)
        self.assertEqual(code, 0)
        self.assertEqual(request[4:6], ["script", "300"])
        package = self.files.directory / "scripts" / (request[6] + ".package")
        self.assertEqual(package.read_text(encoding="utf-8"), str(directory.resolve()) + "\n")
        source = (self.files.directory / "scripts" / (request[6] + ".lua")).read_text(encoding="utf-8")
        self.assertIn("__beidou_context", source, "目录入口按策略注入上下文")
        self.assertIn('["ticks"]=4', source)
        self.assertEqual(report["data"]["status"], "completed")
        self.assertEqual(report["data"]["package_root"], str(directory.resolve()))
        self.assertEqual(report["data"]["script_file"], str(directory / "main.lua"))
        self.assertEqual(report["data"]["script"]["modules"], modules)

    def test_rejected_package_reports_the_source_module_and_line(self) -> None:
        directory = self.package_directory(
            'local broken = require("lib.broken")\nlocal function main(context)\n    return "done"\nend\n',
            {"lib/broken.lua": "return {\n    missing = ,\n}\n"},
        )
        previous = tick_state("a" * 32)
        self.files.state.update(script=previous, scripts=[previous])
        self.files.publish()
        error_text = (
            "error loading module 'lib.broken' from file '" + str(directory.resolve() / "lib/broken.lua") + "':\n"
            "\t" + str(directory.resolve() / "lib/broken.lua") + ":2: unexpected symbol near ','\n"
            "stack traceback:\n\tmain.lua:4: in main chunk"
        )

        def peer() -> list[str]:
            request = self.files.command()
            rejected = tick_state(request[6], stopped=True)
            rejected.update(
                status="rejected",
                reason="script_error",
                error=error_text,
                module_root=str(directory.resolve()),
                modules=[],
            )
            self.files.state.update(
                script=previous,
                scripts=[previous, rejected],
                rejected_command={"id": request[3], "status": "rejected", "reason": "script_load_error"},
            )
            self.files.publish()
            return request

        with ThreadPoolExecutor(max_workers=1) as pool:
            native = pool.submit(peer)
            code, report = self.cli("script", "run", str(directory), "--seconds", ".3")
            native.result(2)
        self.assertEqual(code, 2)
        self.assertEqual(report["error"]["code"], "bridge_command_rejected")
        self.assertEqual(report["error"]["details"]["reason"], "script_load_error")
        script = report["error"]["details"]["script"]
        self.assertEqual(script["status"], "rejected")
        self.assertEqual(script["error"], error_text)
        self.assertEqual(script["module_root"], str(directory.resolve()))
        self.assertEqual(script["modules"], [])

    def test_directory_package_rejects_missing_entry_and_unknown_options_before_publication(self) -> None:
        empty = self.files.root / "empty"
        empty.mkdir()
        for arguments, code in (
            (("script", "run", str(empty)), "script_package_entry_missing"),
            (
                (
                    "script",
                    "run",
                    str(self.package_directory('function main(context)\n    return "done"\nend\n')),
                    "--library",
                    "travel",
                ),
                "invalid_strategy_option",
            ),
        ):
            with self.subTest(code=code):
                result_code, report = self.cli(*arguments)
                self.assertEqual(result_code, 2)
                self.assertEqual(report["error"]["code"], code)
                self.assertFalse((self.files.directory / "command.txt").exists())
                self.assertFalse((self.files.directory / "scripts").exists())

    def test_directory_package_describe_reports_usage_entry_and_tick_options(self) -> None:
        directory = self.package_directory(
            "-- @option[type=int,opt,default=2] ticks 观察次数\nfunction main(context)\nend\n"
        )
        code, report = self.cli("script", "describe", str(directory))
        self.assertEqual(code, 0)
        data = report["data"]
        self.assertEqual(data["file"], str(directory))
        self.assertEqual(data["package_entry"], str(directory / "main.lua"))
        self.assertNotIn("mode", data)
        self.assertEqual(
            data["usage"],
            "beidou-pilot script run/start "
            + str(directory)
            + " [--ticks <int>] [--package-root DIR] [--budget-ms N] [--seconds N|--continuous]",
        )
        self.assertEqual([option["name"] for option in data["options"]], ["ticks"])

    def test_package_root_must_be_an_absolute_container_path(self) -> None:
        with self.assertRaises(ClientError) as invalid:
            self.client.run_script(code=TICK_SOURCE, package_root="relative/path")
        self.assertEqual("invalid_bridge_options", invalid.exception.code)
        self.assertFalse((self.files.directory / "scripts").exists())


class LegacyPluginManifestContract(unittest.TestCase):
    """公共插件清单驱动现有会话启动（T4.1）。"""

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.files = BridgeFiles(Path(temporary.name))
        self.enterContext(patch.dict(os.environ, self.files.environment))
        self.files.state.update(script=None, scripts=[])
        self.files.publish()
        self.client = BridgeClient(self.files.root)

    def test_default_bot_starts_legacy_sessions_from_manifest_order_and_entries(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import LegacyBotPlugin, start_default_bot

        plugins = [
            LegacyBotPlugin("sp", "growth", "sp", "custom-sp.lua", 5),
            LegacyBotPlugin("survival", "survival", None, "custom-survival.lua", 10),
            LegacyBotPlugin("hunt", "behavior", "hunt", "custom-hunt.lua", 20),
            LegacyBotPlugin("idle", "behavior", "idle", "custom-idle.lua", 21),
            LegacyBotPlugin("navigate", "behavior", "navigate", "custom-navigate.lua", 22),
            LegacyBotPlugin("follow", "behavior", "follow", "custom-follow.lua", 23),
            LegacyBotPlugin("equipment", "growth", "equipment", "custom-equipment.lua", 30),
            LegacyBotPlugin("ap", "growth", "ap", "custom-ap.lua", 31),
        ]
        backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=self.files.root))
        with (
            patch("beidou_pilot.cli.read_bot_plugins", return_value=plugins),
            patch("beidou_pilot.cli.read_strategy_entry", return_value=(TICK_SOURCE, None)),
            patch(
                "beidou_pilot.cli.launch_script",
                side_effect=[{"status": "running", "script_id": f"s{index}"} for index in range(9)],
            ) as start,
        ):
            result = start_default_bot(backend, self.client, TICK_SOURCE, {})
        self.assertEqual(
            [
                "custom-sp.lua",
                "custom-survival.lua",
                "custom-hunt.lua",
                "custom-idle.lua",
                "custom-navigate.lua",
                "custom-follow.lua",
                "custom-equipment.lua",
                "custom-ap.lua",
                "main.lua",
            ],
            [call.args[1].name for call in start.call_args_list],
        )
        extra = start.call_args.kwargs["extra_context"]
        self.assertEqual("s1", extra["survival_session_id"])
        self.assertEqual({"hunt": "s2", "idle": "s3", "navigate": "s4", "follow": "s5"}, extra["behavior_sessions"])
        self.assertEqual({"sp": "s0", "equipment": "s6", "ap": "s7"}, extra["growth_sessions"])
        self.assertEqual("s1", result["survival_session_id"])

    def test_bot_plugin_manifest_missing_falls_back_to_builtin_defaults(self) -> None:
        from beidou_pilot.cli import DEFAULT_LEGACY_BOT_PLUGINS, read_bot_plugins

        with tempfile.TemporaryDirectory() as directory:
            self.assertEqual(list(DEFAULT_LEGACY_BOT_PLUGINS), read_bot_plugins(Path(directory)))
        self.assertEqual(
            [(plugin.role, plugin.kind, plugin.entry, plugin.order) for plugin in DEFAULT_LEGACY_BOT_PLUGINS],
            [(plugin.role, plugin.kind, plugin.entry, plugin.order) for plugin in read_bot_plugins(Path("bot"))],
        )

    def test_bot_plugin_manifest_invalid_is_rejected(self) -> None:
        from beidou_pilot.cli import read_bot_plugins

        cases = {
            "空清单": "",
            "非法 enabled": "plugin.alpha.enabled=maybe\n",
            "未知字段": "plugin.alpha.enabled=1\nplugin.alpha.bogus=1\n",
            "legacy 缺 kind": (
                "plugin.survival.enabled=1\n"
                "plugin.survival.legacy=1\n"
                "plugin.survival.role=survival\n"
                "plugin.survival.entry=survival.lua\n"
                "plugin.survival.order=10\n"
                "plugin.idle.enabled=1\n"
                "plugin.idle.legacy=1\n"
                "plugin.idle.role=behavior\n"
                "plugin.idle.entry=idle_resident.lua\n"
                "plugin.idle.order=20\n"
            ),
            "非 legacy 带 legacy 字段": "plugin.alpha.enabled=1\nplugin.alpha.order=10\n",
            "entry 越界": (
                "plugin.survival.enabled=1\n"
                "plugin.survival.legacy=1\n"
                "plugin.survival.role=survival\n"
                "plugin.survival.entry=../survival.lua\n"
                "plugin.survival.order=10\n"
            ),
        }
        for label, text in cases.items():
            with self.subTest(case=label), tempfile.TemporaryDirectory() as directory:
                (Path(directory) / "plugins.conf").write_text(text, encoding="utf-8")
                with self.assertRaises(ClientError) as raised:
                    read_bot_plugins(Path(directory))
                self.assertEqual("bot_plugin_manifest_invalid", raised.exception.code)

    def test_invalid_manifest_aborts_before_starting_any_session(self) -> None:
        from types import SimpleNamespace
        from beidou_pilot.cli import start_default_bot

        backend = SimpleNamespace(runtime=SimpleNamespace(run_dir=self.files.root))
        with (
            patch(
                "beidou_pilot.cli.read_bot_plugins",
                side_effect=ClientError("bot_plugin_manifest_invalid", "bad manifest"),
            ),
            patch("beidou_pilot.cli.launch_script") as start,
        ):
            with self.assertRaises(ClientError) as raised:
                start_default_bot(backend, self.client, TICK_SOURCE, {})
        self.assertEqual("bot_plugin_manifest_invalid", raised.exception.code)
        start.assert_not_called()
