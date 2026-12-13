import contextlib
import importlib.machinery
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

MODULE = Path(__file__).resolve().parents[2] / "tools/botctl"
spec = importlib.util.spec_from_loader("botctl", importlib.machinery.SourceFileLoader("botctl", str(MODULE)))
botctl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(botctl)


def response(data):
    return json.dumps({"ok": True, "data": data})


SESSION = "0123456789abcdef0123456789abcdef"
OTHER_SESSION = "fedcba9876543210fedcba9876543210"
NOW_MS = 1_700_000_000_000


def native_status(*, session=SESSION, status="running", reason=None, error=None, module_root="/opt/beidou-pilot/bot"):
    script = {
        "id": session,
        "status": status,
        "reason": reason,
        "error": error,
        "module_root": module_root,
    }
    return {
        "instance_id": "instance-1",
        "run_id": "run-1",
        "script": script,
        "scripts": [script],
        "command": {"status": status, "script_id": session},
        "held_keys": [],
    }


def install_mailbox(root):
    queue = root / "private/workbenches/dev/hero/bot/queue"
    (queue / "done").mkdir(parents=True, exist_ok=True)
    (queue / "rejected").mkdir(exist_ok=True)
    return queue


def write_bot_state(root, *, session=SESSION, ts_ms=NOW_MS, mode="idle"):
    queue = install_mailbox(root)
    (queue.parent / "state.json").write_text(json.dumps({"session_id": session, "ts_ms": ts_ms, "mode": mode}))


class Result:
    def __init__(self, returncode=0, stdout="", stderr=""):
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr


class BotctlTests(unittest.TestCase):
    def run_botctl(self, argv, responses, root):
        calls = []

        def fake_run(command, *args, **kwargs):
            calls.append(command)
            return responses[len(calls) - 1]

        with patch.object(botctl, "ROOT", root), patch.object(botctl.subprocess, "run", side_effect=fake_run):
            code = botctl.main(argv)
        return code, calls

    def test_help_lists_all_subcommands(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output), self.assertRaises(SystemExit) as raised:
            botctl.main(["--help"])
        self.assertEqual(raised.exception.code, 0)
        for command in ("install", "start", "status", "ready", "stop", "logs", "plan", "send"):
            self.assertIn(command, output.getvalue())

    def test_name_requires_partition(self):
        for name in ("hero", "live/", "live/hero/extra", "/hero", "dev/.."):
            with self.subTest(name=name), self.assertRaises(SystemExit):
                botctl.main(["status", name])

    def test_install_only_prepares_persistent_bot_directories(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            role = root / "private/workbenches/dev/hero"
            scripts = role / "scripts/bot"
            scripts.mkdir(parents=True)
            (scripts / "main.lua").write_text("manually validated")
            bot = role / "bot"
            bot.mkdir()
            (bot / "state.json").write_text("state")
            (bot / "events.jsonl").write_text("event\n")
            (bot / "queue").mkdir()
            (bot / "queue/slot1.cmd").write_text("pending")

            with patch.object(botctl, "ROOT", root), patch.object(botctl.subprocess, "run") as run:
                self.assertEqual(botctl.main(["install", "dev/hero"]), 0)
                run.assert_not_called()

            self.assertEqual((scripts / "main.lua").read_text(), "manually validated")
            self.assertEqual((bot / "state.json").read_text(), "state")
            self.assertEqual((bot / "events.jsonl").read_text(), "event\n")
            self.assertEqual((bot / "queue/slot1.cmd").read_text(), "pending")
            self.assertTrue((bot / "queue/done").is_dir())
            self.assertTrue((bot / "queue/rejected").is_dir())
            for status in ("ready", "pending", "done", "unknown"):
                self.assertTrue((bot / "equipment-sales" / status).is_dir())

    def test_install_rejects_a_missing_or_redirected_workbench(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            dev = root / "private/workbenches/dev"
            dev.mkdir(parents=True)
            outside = root / "other"
            outside.mkdir()
            (dev / "redirected").symlink_to(outside, target_is_directory=True)
            with patch.object(botctl, "ROOT", root), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(botctl.main(["install", "dev/missing"]), 1)
                self.assertEqual(botctl.main(["install", "dev/redirected"]), 1)
            self.assertFalse((dev / "missing").exists())
            self.assertFalse((outside / "bot").exists())

    def test_install_is_idempotent_without_rebuilding_existing_state(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            bot = root / "private/workbenches/dev/hero/bot"
            (bot / "queue/done").mkdir(parents=True)
            (bot / "queue/done/receipt").write_text("ok")
            (bot / "equipment-sales/ready").mkdir(parents=True)
            (bot / "equipment-sales/ready/item").write_text("sale")

            with patch.object(botctl, "ROOT", root):
                self.assertEqual(botctl.main(["install", "dev/hero"]), 0)
                self.assertEqual(botctl.main(["install", "dev/hero"]), 0)

            self.assertEqual((bot / "queue/done/receipt").read_text(), "ok")
            self.assertEqual((bot / "equipment-sales/ready/item").read_text(), "sale")

    def test_plan_generates_route_and_updates_plan(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            bot = root / "private/workbenches/dev/hero/bot"
            bot.mkdir(parents=True)
            (bot / "plan.conf").write_text("owner=hero\nhunt_map=2\nsafe_map=100\nroute=/old\nplan_revision=1\n")
            (bot / "config.conf").write_text("hp_item=old\n")
            route = '{"from": 100, "goal": 200, "legs": []}\n'
            supply = "version=2\ncharacter_id=7\nplan_revision=123\n"
            with patch.object(botctl.time, "time_ns", return_value=123):
                code, calls = self.run_botctl(
                    ["plan", "dev/hero", "--hunt-map", "200"],
                    [Result(stdout=response({"map_id": 100})), Result(stdout=route), Result(stdout=supply)],
                    root,
                )
            self.assertEqual(code, 0)
            self.assertEqual(calls[0][1:], ["dev/hero", "inspect", "scene"])
            self.assertEqual(calls[1][-3:], ["dev/hero", "100", "200"])
            self.assertEqual(
                calls[2][-7:],
                [
                    "dev/hero",
                    "--hunt-map",
                    "200",
                    "--safe-map",
                    "100",
                    "--plan-revision",
                    "123",
                ],
            )
            self.assertEqual((bot / "route.json").read_text(), route)
            self.assertEqual(
                (bot / "plan.conf").read_text(), "owner=hero\nsafe_map=100\nhunt_map=200\nplan_revision=123\n"
            )
            self.assertEqual((bot / "supply.conf").read_text(), supply)
            self.assertEqual((bot / "config.conf").read_text(), "hp_item=old\n")

    def test_plan_failure_preserves_existing_files(self):
        cases = (
            [Result(stdout=response({"map_id": None}))],
            [Result(returncode=1, stderr="scene failed")],
            [Result(stdout=response({"map_id": 100})), Result(returncode=1, stderr="no route")],
            [
                Result(stdout=response({"map_id": 100})),
                Result(stdout='{"from":100,"goal":200,"legs":[]}\n'),
                Result(returncode=1, stderr="supply failed"),
            ],
        )
        for responses in cases:
            with self.subTest(responses=responses), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                bot = root / "private/workbenches/dev/hero/bot"
                bot.mkdir(parents=True)
                (bot / "plan.conf").write_text("hunt_map=42\nsafe_map=100\n")
                (bot / "route.json").write_text("old route")
                (bot / "supply.conf").write_text("old supply")
                with contextlib.redirect_stderr(io.StringIO()):
                    code, _ = self.run_botctl(["plan", "dev/hero", "--hunt-map", "200"], responses, root)
                self.assertEqual(code, 1)
                self.assertEqual((bot / "plan.conf").read_text(), "hunt_map=42\nsafe_map=100\n")
                self.assertEqual((bot / "route.json").read_text(), "old route")
                self.assertEqual((bot / "supply.conf").read_text(), "old supply")

    def test_plan_without_safe_binding_keeps_legacy_navigation_and_supply(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            bot = root / "private/workbenches/dev/hero/bot"
            bot.mkdir(parents=True)
            (bot / "plan.conf").write_text("owner=hero\nhunt_map=42\n")
            (bot / "supply.conf").write_text("old supply\n")
            route = '{"from": 100, "goal": 200, "legs": []}\n'
            with patch.object(botctl.time, "time_ns", return_value=123):
                code, calls = self.run_botctl(
                    ["plan", "dev/hero", "--hunt-map", "200"],
                    [Result(stdout=response({"map_id": 100})), Result(stdout=route)],
                    root,
                )
            self.assertEqual(0, code)
            self.assertEqual(2, len(calls))
            self.assertEqual((bot / "route.json").read_text(), route)
            self.assertEqual((bot / "plan.conf").read_text(), "owner=hero\nhunt_map=200\nplan_revision=123\n")
            self.assertEqual((bot / "supply.conf").read_text(), "old supply\n")

    def test_plan_rejects_explicit_invalid_or_duplicate_safe_binding(self):
        for content in (
            "hunt_map=42\nsafe_map=nope\n",
            "hunt_map=42\nsafe_map=1\nsafe_map=2\n",
            "hunt_map=42\nsafe_map=1\nsafe_map=nope\n",
        ):
            with self.subTest(content=content), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                bot = root / "private/workbenches/dev/hero/bot"
                bot.mkdir(parents=True)
                (bot / "plan.conf").write_text(content)
                stderr = io.StringIO()
                with contextlib.redirect_stderr(stderr):
                    code, calls = self.run_botctl(["plan", "dev/hero", "--hunt-map", "200"], [], root)
                self.assertEqual(1, code)
                self.assertEqual([], calls)
                self.assertIn("未配置", stderr.getvalue())
                self.assertFalse((bot / "supply.conf").exists())

    def test_ready_reports_current_image_or_legacy_bot_session(self):
        for module_root in (
            "/opt/beidou-pilot/bot",
            r"Z:\opt\beidou-pilot\bot",
            "/work/scripts/bot",
            r"Z:\work\scripts\bot",
        ):
            with self.subTest(module_root=module_root), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                write_bot_state(root)
                output = io.StringIO()
                with (
                    patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                    contextlib.redirect_stdout(output),
                ):
                    code, calls = self.run_botctl(
                        ["ready", "dev/hero"],
                        [Result(stdout=response(native_status(module_root=module_root)))],
                        root,
                    )
                self.assertEqual(code, 0)
                self.assertEqual(json.loads(output.getvalue()), {"ready": True, "reason": None})
                self.assertEqual(calls[0][-2:], ["script", "status"])

    def test_ready_finds_bot_session_when_another_lua_session_is_latest(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_bot_state(root)
            status = native_status()
            latest = native_status(session=OTHER_SESSION, module_root="/work/scripts/probe")["script"]
            status["script"] = latest
            status["scripts"].append(latest)
            output = io.StringIO()
            with (
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                contextlib.redirect_stdout(output),
            ):
                code, _ = self.run_botctl(["ready", "dev/hero"], [Result(stdout=response(status))], root)
            self.assertEqual(code, 0)
            self.assertEqual(json.loads(output.getvalue()), {"ready": True, "reason": None})

    def test_ready_reports_terminal_native_reason(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_bot_state(root)
            status = native_status(status="failed", reason="script_error", error="trace")
            latest = native_status(session=OTHER_SESSION, module_root="/work/scripts/probe")["script"]
            status["script"] = latest
            status["scripts"].append(latest)
            output = io.StringIO()
            with (
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                contextlib.redirect_stdout(output),
            ):
                code, _ = self.run_botctl(["ready", "dev/hero"], [Result(stdout=response(status))], root)
            self.assertEqual(code, 0)
            self.assertEqual(json.loads(output.getvalue()), {"ready": False, "reason": "script_error"})

    def test_ready_treats_replacement_running_bot_as_session_mismatch(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_bot_state(root)
            status = native_status(status="cancelled", reason="stop_requested")
            replacement = native_status(session=OTHER_SESSION)["script"]
            status["script"] = replacement
            status["scripts"].append(replacement)
            output = io.StringIO()
            with (
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                contextlib.redirect_stdout(output),
            ):
                code, _ = self.run_botctl(["ready", "dev/hero"], [Result(stdout=response(status))], root)
            self.assertEqual(code, 0)
            self.assertEqual(json.loads(output.getvalue()), {"ready": False, "reason": "session_mismatch"})

    def test_ready_rejects_recover_before_bot_is_ready(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_bot_state(root, mode="recover")
            output = io.StringIO()
            with (
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                contextlib.redirect_stdout(output),
            ):
                code, _ = self.run_botctl(["ready", "dev/hero"], [Result(stdout=response(native_status()))], root)
            self.assertEqual(code, 0)
            self.assertEqual(json.loads(output.getvalue()), {"ready": False, "reason": "bot_recovering"})

    def test_ready_reports_unpublished_state(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            install_mailbox(root)
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                code, _ = self.run_botctl(["ready", "dev/hero"], [Result(stdout=response(native_status()))], root)
            self.assertEqual(code, 0)
            self.assertEqual(json.loads(output.getvalue()), {"ready": False, "reason": "state_not_published"})

    def test_ready_reports_unavailable_state_file(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_bot_state(root)
            output = io.StringIO()
            with (
                patch.object(Path, "read_text", side_effect=PermissionError("busy")),
                contextlib.redirect_stdout(output),
            ):
                code, _ = self.run_botctl(["ready", "dev/hero"], [Result(stdout=response(native_status()))], root)
            self.assertEqual(code, 0)
            self.assertEqual(json.loads(output.getvalue()), {"ready": False, "reason": "state_unavailable"})

    def test_ready_reports_missing_mailbox(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            bot = root / "private/workbenches/dev/hero/bot"
            bot.mkdir(parents=True)
            (bot / "state.json").write_text(json.dumps({"session_id": SESSION, "ts_ms": NOW_MS, "mode": "idle"}))
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                code, _ = self.run_botctl(["ready", "dev/hero"], [Result(stdout=response(native_status()))], root)
            self.assertEqual(code, 0)
            self.assertEqual(json.loads(output.getvalue()), {"ready": False, "reason": "mailbox_missing"})

    def test_ready_reports_workbench_status_failure_as_not_ready(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code, _ = self.run_botctl(["ready", "dev/hero"], [Result(returncode=1, stderr="offline")], Path("/repo"))
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(output.getvalue()), {"ready": False, "reason": "workbench_status_failed"})

    def test_ready_reports_only_explicit_stale_bridge_without_replaying_commands(self):
        for failure, reason in (
            ({"ok": False, "error": {"code": "stale_bridge_state"}}, "stale_bridge_state"),
            ({"ok": False, "error": {"code": "bridge_session_mismatch"}}, "workbench_status_failed"),
            ({"ok": False, "error": {"message": "stale_bridge_state"}}, "workbench_status_failed"),
            ({"ok": True, "error": {"code": "stale_bridge_state"}}, "workbench_status_failed"),
            ({"ok": False, "error": None}, "workbench_status_failed"),
        ):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                write_bot_state(root)
                result = Result(returncode=2, stdout=json.dumps(failure))
                output, error = io.StringIO(), io.StringIO()
                with contextlib.redirect_stdout(output), contextlib.redirect_stderr(error):
                    code, _ = self.run_botctl(["ready", "dev/hero"], [result], root)
                    self.assertEqual(code, 0)
                    self.assertEqual(json.loads(output.getvalue()), {"ready": False, "reason": reason})
                    code, calls = self.run_botctl(["send", "dev/hero", "--kind", "stop"], [result], root)
                self.assertEqual(code, 1)
                self.assertEqual(len(calls), 1)
                self.assertIn(reason, error.getvalue())
                self.assertFalse(list((root / "private/workbenches/dev/hero/bot/queue").glob("slot*.cmd")))

    def test_targets_excludes_only_identifiably_mismatched_hunt_snapshots(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            bot = install_mailbox(root).parent
            state = {"session_id": SESSION, "map_id": 0, "scene_generation": 4}
            (bot / "state.json").write_text(json.dumps(state))
            targets = {**state, "hunt_supported": True, "hunt": {"request_id": "hunt1", "phase": "stopped"}}
            for change, expected in (
                ({}, 0),
                ({"session_id": OTHER_SESSION}, 1),
                ({"map_id": 42}, 1),
                ({"scene_generation": 5}, 1),
                ({"hunt_supported": False, "session_id": OTHER_SESSION}, 0),
                ({"hunt": None, "map_id": 42}, 0),
                ({"session_id": OTHER_SESSION, "scene_generation": None}, 0),
            ):
                with self.subTest(change=change):
                    raw = json.dumps({**targets, **change}) + "\n"
                    (bot / "targets.json").write_text(raw)
                    output, error = io.StringIO(), io.StringIO()
                    with contextlib.redirect_stdout(output), contextlib.redirect_stderr(error):
                        code, calls = self.run_botctl(["targets", "dev/hero"], [], root)
                    self.assertEqual(code, expected)
                    self.assertEqual(calls, [])
                    self.assertEqual(output.getvalue(), "" if expected else raw)
                    if expected:
                        self.assertIn("不符", error.getvalue())

    def test_send_publishes_and_reads_receipt(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            queue = root / "private/workbenches/dev/hero/bot/queue"
            (queue / "done").mkdir(parents=True)
            (queue / "rejected").mkdir()
            write_bot_state(root)

            def receive(_):
                fields = dict(line.split("=", 1) for line in (queue / "slot1.cmd").read_text().splitlines())
                self.assertEqual(fields["kind"], "status")
                self.assertEqual(fields["source"], "host")
                self.assertEqual(fields["ttl"], "10")
                self.assertTrue(int(fields["created_ms"]) > 0)
                (queue / "done" / fields["id"]).write_text("ok\n")

            output = io.StringIO()
            with (
                patch.object(botctl, "ROOT", root),
                patch.object(botctl.subprocess, "run", return_value=Result(stdout=response(native_status()))),
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                patch.object(botctl.time, "sleep", side_effect=receive),
                contextlib.redirect_stdout(output),
            ):
                self.assertEqual(botctl.main(["send", "dev/hero", "--kind", "status", "--ttl", "10"]), 0)
            result = json.loads(output.getvalue())
            self.assertEqual((result["slot"], result["receipt"], result["content"]), (1, "done", "ok"))

    def test_send_waits_for_started_bot_heartbeat_before_publishing(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            queue = install_mailbox(root)
            write_bot_state(root)
            starting = native_status(status="cancelled", reason="stop_requested")
            replacement = native_status(session=OTHER_SESSION)["script"]
            replacement["modules"] = [{"name": "lib.agent.manager"}, {"name": "lib.agent.scheduler"}]
            starting["script"] = replacement
            starting["scripts"].append(replacement)
            ready = native_status(session=OTHER_SESSION)
            sleeps = 0

            def advance(_):
                nonlocal sleeps
                sleeps += 1
                if sleeps == 1:
                    write_bot_state(root, session=OTHER_SESSION)
                    return
                fields = dict(line.split("=", 1) for line in (queue / "slot1.cmd").read_text().splitlines())
                (queue / "done" / fields["id"]).write_text("ok\n")

            output = io.StringIO()
            with (
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                patch.object(botctl.time, "sleep", side_effect=advance),
                contextlib.redirect_stdout(output),
            ):
                code, calls = self.run_botctl(
                    ["send", "dev/hero", "--kind", "hunt"],
                    [Result(stdout=response(starting)), Result(stdout=response(ready))],
                    root,
                )
            self.assertEqual(code, 0)
            self.assertEqual(len(calls), 2)
            self.assertEqual(json.loads(output.getvalue())["receipt"], "done")

    def test_send_readiness_timeout_does_not_publish(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            queue = install_mailbox(root)
            status = Result(stdout=response(native_status()))
            stderr = io.StringIO()
            with (
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                patch.object(botctl.time, "monotonic", side_effect=[0, 0, 1.5]),
                patch.object(botctl.time, "sleep"),
                contextlib.redirect_stderr(stderr),
            ):
                code, calls = self.run_botctl(["send", "dev/hero", "--kind", "hunt"], [status, status], root)
            self.assertEqual(code, 1)
            self.assertEqual(len(calls), 2)
            self.assertIn("state_not_published", stderr.getvalue())
            self.assertEqual(list(queue.glob("slot*.cmd")), [])

    def test_send_full_queue_does_not_overwrite(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            queue = root / "private/workbenches/dev/hero/bot/queue"
            (queue / "done").mkdir(parents=True)
            (queue / "rejected").mkdir()
            write_bot_state(root)
            for index in range(1, 9):
                (queue / f"slot{index}.cmd").write_text("occupied")
            with (
                patch.object(botctl, "ROOT", root),
                patch.object(botctl.subprocess, "run", return_value=Result(stdout=response(native_status()))),
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                contextlib.redirect_stderr(io.StringIO()),
            ):
                self.assertEqual(botctl.main(["send", "dev/hero", "--kind", "stop"]), 1)
            self.assertTrue(all((queue / f"slot{i}.cmd").read_text() == "occupied" for i in range(1, 9)))

    def test_send_timeout_does_not_replay(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            queue = root / "private/workbenches/dev/hero/bot/queue"
            (queue / "done").mkdir(parents=True)
            (queue / "rejected").mkdir()
            write_bot_state(root)
            stderr = io.StringIO()
            with (
                patch.object(botctl, "ROOT", root),
                patch.object(botctl.subprocess, "run", return_value=Result(stdout=response(native_status()))),
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                patch.object(botctl.time, "monotonic", side_effect=[0, 4]),
                contextlib.redirect_stderr(stderr),
            ):
                self.assertEqual(botctl.main(["send", "dev/hero", "--kind", "stop"]), 1)
            self.assertIn("可能仍在处理", stderr.getvalue())
            self.assertEqual(len(list(queue.glob("slot*.cmd"))), 1)

    def test_send_refuses_failed_stale_or_wrong_session_without_publishing(self):
        cases = (
            (native_status(status="failed", reason="script_error", error="trace"), SESSION, NOW_MS, "script_error"),
            (native_status(), SESSION, NOW_MS - 6_000, "state_stale"),
            (native_status(), "fedcba9876543210fedcba9876543210", NOW_MS, "session_mismatch"),
        )
        for status, session, ts_ms, reason in cases:
            with self.subTest(reason=reason), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                queue = root / "private/workbenches/dev/hero/bot/queue"
                (queue / "done").mkdir(parents=True)
                (queue / "rejected").mkdir()
                write_bot_state(root, session=session, ts_ms=ts_ms)
                stderr = io.StringIO()
                with (
                    patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                    patch.object(botctl.time, "monotonic", side_effect=[0, 1.5]),
                    contextlib.redirect_stderr(stderr),
                ):
                    code, calls = self.run_botctl(
                        ["send", "dev/hero", "--kind", "stop"], [Result(stdout=response(status))], root
                    )
                self.assertEqual(code, 1)
                self.assertEqual(len(calls), 1)
                self.assertIn(reason, stderr.getvalue())
                self.assertEqual(list(queue.glob("slot*.cmd")), [])

    def test_start_uses_workbench_default_script(self):
        root = Path("/repo")
        code, calls = self.run_botctl(["start", "dev/hero"], [Result(stdout="ok\n")], root)
        self.assertEqual(code, 0)
        self.assertEqual(calls[0][-2:], ["script", "start"])

    def test_status_prints_workbench_summary_and_bot_state(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            role = root / "private/workbenches/dev/hero"
            (role / "bot").mkdir(parents=True)
            (role / "bot/state.json").write_text('{"mode":"follow"}')
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                code, _ = self.run_botctl(
                    ["status", "dev/hero"],
                    [Result(stdout=response({"scripts": [{"id": "a", "status": "running"}]}))],
                    root,
                )
            self.assertEqual(code, 0)
            self.assertIn('"a"', output.getvalue())
            self.assertIn('"mode":"follow"', output.getvalue())

    def test_stop_cancels_running_script_and_verifies_release(self):
        running = {"command": {"status": "running", "script_id": "session-1"}, "scripts": []}
        stopped = {
            "command": {"status": "cancelled", "script_id": "session-1"},
            "scripts": [{"id": "session-1", "status": "cancelled", "control_released": True}],
            "held_keys": [],
        }
        root = Path("/repo")
        code, calls = self.run_botctl(
            ["stop", "dev/hero"],
            [Result(stdout=response(running)), Result(stdout=response({})), Result(stdout=response(stopped))],
            root,
        )
        self.assertEqual(code, 0)
        self.assertEqual(calls[1][-3:], ["cancel", "--session", "session-1"])

    def test_stop_cancels_both_default_bot_sessions(self):
        package = r"Z:\opt\beidou-pilot\bot"
        guard = {"id": "survival", "status": "running", "module_root": package, "modules": [{"name": "lib.survival"}]}
        dynamic = {"id": "dynamic", "status": "running", "module_root": package, "modules": [{"name": "lib.idle"}]}
        running = {"command": {"status": "running", "script_id": "dynamic"}, "scripts": [guard, dynamic]}
        stopped = {
            "scripts": [{**script, "status": "cancelled", "control_released": True} for script in (guard, dynamic)],
            "held_keys": [],
        }
        with contextlib.redirect_stdout(io.StringIO()):
            code, calls = self.run_botctl(
                ["stop", "dev/hero"],
                [
                    Result(stdout=response(running)),
                    Result(stdout=response({})),
                    Result(stdout=response({})),
                    Result(stdout=response(stopped)),
                ],
                Path("/repo"),
            )
        self.assertEqual(0, code)
        self.assertEqual(
            [["cancel", "--session", "dynamic"], ["cancel", "--session", "survival"]],
            [call[-3:] for call in calls[1:3]],
        )

    def test_stop_after_profession_resume_includes_current_combat_executor(self):
        sessions = [
            {"id": name, "status": "running", "module_root": "/opt/beidou-pilot/bot", "modules": [{"name": name}]}
            for name in ("lib.agent.manager", "lib.agent.scheduler", "lib.movement.executor", "lib.combat.executor")
        ]
        sessions[0]["modules"].append({"name": "lib.agent.scheduler"})
        final = [{**s, "status": "cancelled", "control_released": True} for s in sessions]
        with contextlib.redirect_stdout(io.StringIO()):
            code, calls = self.run_botctl(
                ["stop", "dev/hero"],
                [
                    Result(stdout=response({"scripts": sessions})),
                    *[Result(stdout=response({})) for _ in sessions],
                    Result(stdout=response({"scripts": final, "held_keys": []})),
                ],
                Path("/repo"),
            )
        self.assertEqual(code, 0)
        self.assertEqual([call[-1] for call in calls[1:-1]], [s["id"] for s in sessions])

    def test_stop_includes_bound_growth_residents(self):
        package = r"Z:\opt\beidou-pilot\bot"
        scripts = [
            {"id": script, "status": "running", "module_root": package, "modules": [{"name": module}]}
            for script, module in [("guard", "lib.survival"), ("main", "lib.idle"), ("ap", "lib.growth_resident")]
        ]
        running = {"command": {"status": "running", "script_id": "main"}, "scripts": scripts}
        stopped = {
            "scripts": [{**script, "status": "cancelled", "control_released": True} for script in scripts],
            "held_keys": [],
        }
        code, calls = self.run_botctl(
            ["stop", "dev/hero"],
            [
                Result(stdout=response(running)),
                *[Result(stdout=response({})) for _ in scripts],
                Result(stdout=response(stopped)),
            ],
            Path("/repo"),
        )
        self.assertEqual(0, code)
        self.assertEqual(
            [["cancel", "--session", name] for name in ("main", "ap", "guard")],
            [call[-3:] for call in calls[1:4]],
        )

    def test_stop_uses_unique_active_script_when_command_lacks_id(self):
        running = {"command": {"status": "running"}, "scripts": [{"id": "session-9", "status": "running"}]}
        stopped = {
            "command": {"status": "cancelled"},
            "scripts": [{"id": "session-9", "status": "cancelled", "control_released": True}],
            "held_keys": [],
        }
        with contextlib.redirect_stdout(io.StringIO()):
            code, calls = self.run_botctl(
                ["stop", "dev/hero"],
                [Result(stdout=response(running)), Result(stdout=response({})), Result(stdout=response(stopped))],
                Path("/repo"),
            )
        self.assertEqual(code, 0)
        self.assertEqual(calls[1][-3:], ["cancel", "--session", "session-9"])

    def test_stop_rejects_unreleased_control(self):
        running = {"command": {"status": "running", "script_id": "session-1"}, "scripts": []}
        stopped = {
            "command": {"status": "cancelled", "script_id": "session-1"},
            "scripts": [{"id": "session-1", "status": "cancelled", "control_released": False}],
        }
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            code, _ = self.run_botctl(
                ["stop", "dev/hero"],
                [Result(stdout=response(running)), Result(stdout=response({})), Result(stdout=response(stopped))],
                Path("/repo"),
            )
        self.assertEqual(code, 1)
        self.assertIn("control_released", stderr.getvalue())

    def test_stop_refuses_without_unique_session(self):
        idle = {"command": {"status": "idle", "script_id": None}, "scripts": [{"id": "a", "status": "stopped"}]}
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            code, calls = self.run_botctl(["stop", "dev/hero"], [Result(stdout=response(idle))], Path("/repo"))
        self.assertEqual(code, 1)
        self.assertEqual(len(calls), 1)
        self.assertIn("script.id", stderr.getvalue())

    def test_logs_tails_existing_event_file(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            role = root / "private/workbenches/dev/hero"
            (role / "bot").mkdir(parents=True)
            events = role / "bot/events.jsonl"
            events.write_text('{"event":1}\n')
            code, calls = self.run_botctl(["logs", "dev/hero", "--lines", "2"], [Result()], root)
            self.assertEqual(code, 0)
            self.assertEqual(calls[0][:2], ["tail", "-n"])
            self.assertEqual(Path(calls[0][-1]), events)

    def test_logs_reports_missing_event_file(self):
        stderr = io.StringIO()
        with tempfile.TemporaryDirectory() as temp:
            with contextlib.redirect_stderr(stderr):
                code, _ = self.run_botctl(["logs", "dev/hero"], [], Path(temp))
        self.assertEqual(code, 1)
        self.assertIn("事件日志不存在", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
