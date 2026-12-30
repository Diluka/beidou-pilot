import contextlib
import importlib.machinery
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot.bot_management import require_management
from beidou_pilot.errors import ClientError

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
        "control_released": status != "running",
        "module_root": module_root,
        "modules": [{"name": "lib.agent.manager"}],
    }
    return {
        "instance_id": "instance-1",
        "ready": True,
        "character_id": 7,
        "map_id": 100,
        "scene_generation": 3,
        "command_session_id": session if status == "running" else None,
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


def write_bot_state(root, *, session=SESSION, ts_ms=NOW_MS, mode="agent"):
    queue = install_mailbox(root)
    (queue.parent / "state.json").write_text(json.dumps({"session_id": session, "ts_ms": ts_ms, "mode": mode}))


class Result:
    def __init__(self, returncode=0, stdout="", stderr=""):
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr


class BotctlTests(unittest.TestCase):
    def test_management_is_offline_and_scoped_to_the_role(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            dev = root / "private/workbenches/dev/hero"
            live = root / "private/workbenches/live/hero"
            live.mkdir(parents=True)
            (dev / "bot").mkdir(parents=True)
            path = dev / "bot/config.conf"
            path.write_text("# keep\npot_hp=77\nresident_ap_enabled=0\ncoordination=off\ntarget_job=112\n")
            (dev / "bot/supply_host.json").write_text('{"equipment_enabled":false}')
            legacy = botctl.management_settings(dev, None)
            self.assertFalse({"ap", "coordination", "buy_equipment"}.intersection(legacy["enabled"]))
            full = botctl.management_settings(live, None)
            self.assertEqual(full["enabled"], botctl.MODULES)
            hunt = {"enabled": ["hunt", "potions", "buffs"], "targetJob": None}
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                code, calls = self.run_botctl(["settings", "dev/hero", "--save", json.dumps(hunt)], [], root)
            self.assertEqual((code, calls), (0, []))
            self.assertRegex(json.loads(output.getvalue())["revision"], r"^hunt,potions,buffs:0:[0-9a-f]{16}$")
            self.assertEqual(json.loads(output.getvalue()), botctl.management_settings(dev, None))
            self.assertEqual(botctl.management_settings(live, None), full)
            self.assertIn("# keep\npot_hp=77\n", path.read_text())
            self.assertTrue((dev / "bot/queue/done").is_dir())
            for invalid in (["sp"], ["advance"], ["hunt\nmanage_cash=1"]):
                with self.assertRaises(ValueError):
                    botctl.management_settings(dev, json.dumps({**hunt, "enabled": invalid}))
            self.assertEqual(botctl.management_settings(dev, None)["enabled"], hunt["enabled"])
            botctl.management_settings(dev, json.dumps({"enabled": full["enabled"], "targetJob": 112}))
            self.assertEqual(botctl.management_settings(dev, None)["enabled"], full["enabled"])
            again = botctl.management_settings(dev, json.dumps(hunt))
            self.assertNotEqual(again["revision"], json.loads(output.getvalue())["revision"])

    def test_manuals_and_expansion_default_on_and_respect_saved_settings(self):
        with tempfile.TemporaryDirectory() as temp:
            role = Path(temp)
            root = role / "bot"
            root.mkdir()
            config = root / "config.conf"
            for content in (None, "manage_cash=1\nresident_rewards_enabled=1\n"):
                if content is not None:
                    config.write_text(content)
                require_management(root, "cash", "rewards", "manuals", "expand")
                self.assertEqual(botctl.management_settings(role, None)["enabled"], botctl.MODULES)
            for enabled in (["manuals"], ["expand"], ["cash", "manuals", "expand"]):
                saved = botctl.management_settings(role, json.dumps({"enabled": enabled[::-1], "targetJob": None}))
                self.assertEqual(botctl.management_settings(role, None), saved)
                self.assertEqual(saved["revision"].split(":")[0], ",".join(enabled))
                require_management(root, *enabled)
                for disabled in {"manuals", "expand", "cash"} - set(enabled):
                    with self.assertRaisesRegex(ClientError, "manage_" + disabled):
                        require_management(root, disabled)

    def test_failed_mailbox_setup_does_not_publish_permissions(self):
        with tempfile.TemporaryDirectory() as temp:
            role = Path(temp) / "private/workbenches/dev/hero"
            bot = role / "bot"
            bot.mkdir(parents=True)
            (bot / "maps").write_text("not a directory")
            path = bot / "config.conf"
            path.write_text("manage_cash=0\n")
            with self.assertRaises(FileExistsError):
                botctl.management_settings(role, json.dumps({"enabled": botctl.MODULES, "targetJob": 112}))
            self.assertEqual(path.read_text(), "manage_cash=0\n")
            self.assertFalse((bot / "queue").exists())

    def test_management_report_requires_current_native_session(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            path = install_mailbox(root).parent / "state.json"
            state = {"session_id": SESSION, "ts_ms": NOW_MS, "mode": "agent", "management": "hunt:0"}
            path.write_text(json.dumps(state))
            report = {}
            botctl.bot_readiness(native_status(session=OTHER_SESSION), path, NOW_MS, report)
            self.assertNotIn("management", report)
            botctl.bot_readiness(native_status(), path, NOW_MS, report)
            self.assertEqual(report["management"], "hunt:0")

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
        for command in ("install", "start", "status", "ready", "stop", "logs", "targets", "send"):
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
            self.assertTrue((bot / "maps").is_dir())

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

    def test_ready_requires_the_current_image_manager(self):
        for module_root in (
            "/opt/beidou-pilot/bot",
            r"Z:\opt\beidou-pilot\bot",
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
                self.assertEqual(json.loads(output.getvalue()), {"ready": True, "can_receive": True, "reason": None})
                self.assertEqual(calls[0][-2:], ["script", "status"])

    def test_ready_finds_bot_session_when_an_executor_is_latest(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_bot_state(root)
            status = native_status()
            latest = native_status(session=OTHER_SESSION)["script"]
            latest["modules"] = [{"name": "lib.movement.executor"}]
            status["script"] = latest
            status["scripts"].append(latest)
            output = io.StringIO()
            with (
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                contextlib.redirect_stdout(output),
            ):
                code, _ = self.run_botctl(["ready", "dev/hero"], [Result(stdout=response(status))], root)
            self.assertEqual(code, 0)
            self.assertEqual(json.loads(output.getvalue()), {"ready": True, "can_receive": True, "reason": None})

    def test_ready_reports_terminal_native_reason(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_bot_state(root)
            status = native_status(status="failed", reason="script_error", error="trace")
            latest = native_status(session=OTHER_SESSION, status="completed", module_root="/work/scripts/probe")[
                "script"
            ]
            status["script"] = latest
            status["scripts"].append(latest)
            output = io.StringIO()
            with (
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                contextlib.redirect_stdout(output),
            ):
                code, _ = self.run_botctl(["ready", "dev/hero"], [Result(stdout=response(status))], root)
            self.assertEqual(code, 0)
            self.assertEqual(
                json.loads(output.getvalue()),
                {"ready": False, "can_receive": False, "reason": "script_error"},
            )

    def test_unknown_sessions_never_receive_agent_commands(self):
        reason = "unknown_script_running"
        for module_root, markers in (
            ("/opt/beidou-pilot/bot", ["lib.agent.scheduler"]),
            ("/opt/beidou-pilot/bot", ["lib.world"]),
            ("/opt/beidou-pilot/bot", []),
            ("/work/scripts/probe", ["lib.agent.manager"]),
        ):
            with self.subTest(markers=markers), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                write_bot_state(root)
                status = native_status(module_root=module_root)
                status["script"]["modules"] = [{"name": marker} for marker in markers]
                result = Result(stdout=response(status))
                output, error = io.StringIO(), io.StringIO()
                with (
                    patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                    contextlib.redirect_stdout(output),
                    contextlib.redirect_stderr(error),
                ):
                    code, _ = self.run_botctl(["ready", "dev/hero"], [result], root)
                    self.assertEqual(code, 0)
                    self.assertEqual(
                        json.loads(output.getvalue()),
                        {"ready": False, "can_receive": False, "reason": reason},
                    )
                    code, _ = self.run_botctl(["send", "dev/hero", "--kind", "hunt"], [result], root)
                    self.assertEqual(code, 1)
                    self.assertIn(reason, error.getvalue())
                    self.assertEqual(list((root / "private/workbenches/dev/hero/bot/queue").glob("slot*.cmd")), [])

    def test_ready_treats_replacement_running_bot_as_session_mismatch(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_bot_state(root)
            status = native_status(status="cancelled", reason="stop_requested")
            replacement = native_status(session=OTHER_SESSION)["script"]
            status["command_session_id"] = OTHER_SESSION
            status["script"] = replacement
            status["scripts"].append(replacement)
            output = io.StringIO()
            with (
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                contextlib.redirect_stdout(output),
            ):
                code, _ = self.run_botctl(["ready", "dev/hero"], [Result(stdout=response(status))], root)
            self.assertEqual(code, 0)
            self.assertEqual(
                json.loads(output.getvalue()),
                {"ready": False, "can_receive": True, "reason": "session_mismatch"},
            )

    def test_active_manager_does_not_hide_a_conflicting_or_unreleased_session(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_bot_state(root)
            state_path = root / "private/workbenches/dev/hero/bot/state.json"
            other = native_status(session=OTHER_SESSION)["script"]
            for script, reason in (
                (other, "native_script_ambiguous"),
                ({**other, "module_root": "/work/scripts/probe"}, "unknown_script_running"),
                ({**other, "status": "failed", "control_released": False}, "unknown_script_running"),
            ):
                with self.subTest(script=script):
                    current = native_status()
                    current["scripts"].append(script)
                    self.assertEqual(botctl.bot_readiness(current, state_path, NOW_MS), (False, reason, False))

    def test_ready_requires_an_agent_heartbeat(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_bot_state(root, mode="other")
            output = io.StringIO()
            with (
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                contextlib.redirect_stdout(output),
            ):
                code, _ = self.run_botctl(["ready", "dev/hero"], [Result(stdout=response(native_status()))], root)
            self.assertEqual(code, 0)
            self.assertEqual(
                json.loads(output.getvalue()),
                {"ready": False, "can_receive": True, "reason": "state_invalid"},
            )

    def test_ready_reports_unpublished_state(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            install_mailbox(root)
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                code, _ = self.run_botctl(["ready", "dev/hero"], [Result(stdout=response(native_status()))], root)
            self.assertEqual(code, 0)
            self.assertEqual(
                json.loads(output.getvalue()),
                {"ready": False, "can_receive": True, "reason": "state_not_published"},
            )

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
            self.assertEqual(
                json.loads(output.getvalue()),
                {"ready": False, "can_receive": True, "reason": "state_unavailable"},
            )

    def test_ready_reports_missing_mailbox(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            bot = root / "private/workbenches/dev/hero/bot"
            bot.mkdir(parents=True)
            (bot / "state.json").write_text(json.dumps({"session_id": SESSION, "ts_ms": NOW_MS, "mode": "agent"}))
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                code, _ = self.run_botctl(["ready", "dev/hero"], [Result(stdout=response(native_status()))], root)
            self.assertEqual(code, 0)
            self.assertEqual(
                json.loads(output.getvalue()),
                {"ready": False, "can_receive": False, "reason": "mailbox_missing"},
            )

    def test_ready_reports_workbench_status_failure_as_not_ready(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code, _ = self.run_botctl(["ready", "dev/hero"], [Result(returncode=1, stderr="offline")], Path("/repo"))
        self.assertEqual(code, 0)
        self.assertEqual(
            json.loads(output.getvalue()),
            {"ready": False, "can_receive": False, "reason": "workbench_status_failed"},
        )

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
                    self.assertEqual(
                        json.loads(output.getvalue()),
                        {"ready": False, "can_receive": False, "reason": reason},
                    )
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
                self.assertEqual((fields["session_id"], fields["character_id"]), (SESSION, "7"))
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

    def test_map_transition_allows_follow_and_stop_but_not_hunt(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_bot_state(root)
            state = dict(native_status(), ready=False, map_id=None)
            result = Result(stdout=response(state))
            with contextlib.redirect_stdout(io.StringIO()) as output:
                self.run_botctl(["ready", "dev/hero"], [result], root)
            self.assertEqual(
                json.loads(output.getvalue()), {"ready": False, "can_receive": True, "reason": "map_unavailable"}
            )
            for kind in ("follow", "stop", "hunt", "kpq"):
                with contextlib.redirect_stdout(io.StringIO()) as output, contextlib.redirect_stderr(io.StringIO()):
                    args = ["send", "dev/hero", "--kind", kind]
                    if kind == "follow":
                        args.extend(["--target", "Alice"])
                    code, _ = self.run_botctl(args, [result], root)
                if kind in ("follow", "stop"):
                    self.assertEqual(code, 0)
                    self.assertEqual(json.loads(output.getvalue())["status"], "queued")
                else:
                    self.assertEqual(code, 1)
            self.assertEqual(len(list(install_mailbox(root).glob("*.cmd"))), 2)

    def test_potion_script_is_not_the_command_receiver(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            queue = install_mailbox(root)
            state = native_status(status="completed", reason="script_returned")
            state["command_session_id"] = SESSION
            state["script"].update(
                return_reason="agent_handoff",
                return_value={
                    "done": True,
                    "command_handoff": True,
                    "character_id": 7,
                    "operation": {"kind": "pet_mp"},
                    "resume": {"kind": "potion"},
                },
            )
            state["script"] = {"status": "running", "id": OTHER_SESSION}
            state["scripts"].append(state["script"])
            with contextlib.redirect_stdout(io.StringIO()) as output:
                code, _ = self.run_botctl(
                    ["send", "dev/hero", "--kind", "stop"], [Result(stdout=response(state))], root
                )
            self.assertEqual(code, 0)
            self.assertEqual(json.loads(output.getvalue())["status"], "queued")
            self.assertIn(f"session_id={SESSION}\n", (queue / "slot1.cmd").read_text())

    def test_potion_handoff_accepts_stop_and_follow_for_previous_manager(self):
        for kind in ("stop", "follow"):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                queue = install_mailbox(root)
                state = native_status(status="completed", reason="script_returned")
                state["command_session_id"] = SESSION
                state["script"].update(
                    return_reason="agent_handoff",
                    return_value={
                        "done": True,
                        "command_handoff": True,
                        "character_id": 7,
                        "operation": {"kind": "pet_hp"},
                        "resume": {"kind": "potion"},
                    },
                )
                state["script"] = {"status": "running", "id": OTHER_SESSION}
                state["scripts"].append(state["script"])
                args = ["send", "dev/hero", "--kind", kind]
                if kind == "follow":
                    args.extend(["--target", "Alice"])
                with contextlib.redirect_stdout(io.StringIO()) as output:
                    code, _ = self.run_botctl(args, [Result(stdout=response(state))], root)
                self.assertEqual(code, 0)
                self.assertEqual(json.loads(output.getvalue())["status"], "queued")
                fields = dict(line.split("=", 1) for line in (queue / "slot1.cmd").read_text().splitlines())
                self.assertEqual(
                    (fields["kind"], fields["session_id"], fields.get("target")),
                    (kind, SESSION, "Alice" if kind == "follow" else None),
                )

    def test_can_queue_during_handoff_or_before_first_heartbeat(self):
        for reason in ("agent_handoff", "advance_handoff", "reward_handoff", None):
            with self.subTest(reason=reason), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                queue = install_mailbox(root)
                state = native_status()
                if reason:
                    state["script"].update(
                        status="completed",
                        reason="script_returned",
                        control_released=True,
                        return_reason=reason,
                        return_value={"done": True, "command_handoff": True, "character_id": 7, "session": SESSION},
                    )
                result = Result(stdout=response(state))
                with contextlib.redirect_stdout(io.StringIO()) as output:
                    code, _ = self.run_botctl(["ready", "dev/hero"], [result], root)
                self.assertEqual(code, 0)
                ready = json.loads(output.getvalue())
                self.assertTrue(ready["can_receive"])
                self.assertFalse(ready["ready"])
                for index, kind in enumerate(("hunt", "follow", "stay", "stop"), 1):
                    args = ["send", "dev/hero", "--kind", kind]
                    if kind == "follow":
                        args.extend(["--target", "Alice", "--ttl", "80"])
                    with contextlib.redirect_stdout(io.StringIO()) as output:
                        code, calls = self.run_botctl(args, [result], root)
                    self.assertEqual((code, len(calls)), (0, 1))
                    queued = json.loads(output.getvalue())
                    self.assertEqual(queued["status"], "queued")
                    command = (queue / f"slot{index}.cmd").read_text().splitlines()
                    fields = dict(line.split("=", 1) for line in command)
                    self.assertEqual(fields["id"], queued["request_id"])
                    self.assertEqual(fields["session_id"], SESSION)
                    self.assertEqual(fields["character_id"], "7")
                    self.assertEqual(fields["ttl"], "80" if kind == "follow" else "300")
                    if kind == "hunt":
                        self.assertEqual((fields["map_id"], fields["scene_generation"]), ("100", "3"))
                    else:
                        self.assertNotIn("scene_generation", fields)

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
                patch.object(botctl.time, "sleep"),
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
            output = io.StringIO()
            with (
                patch.object(botctl, "ROOT", root),
                patch.object(botctl.subprocess, "run", return_value=Result(stdout=response(native_status()))),
                patch.object(botctl.time, "time_ns", return_value=NOW_MS * 1_000_000),
                patch.object(botctl.time, "monotonic", side_effect=[0, 4]),
                contextlib.redirect_stdout(output),
            ):
                self.assertEqual(botctl.main(["send", "dev/hero", "--kind", "stop"]), 0)
            self.assertEqual(json.loads(output.getvalue())["status"], "queued")
            self.assertEqual(len(list(queue.glob("slot*.cmd"))), 1)

    def test_send_refuses_failed_or_unverified_receiver_without_publishing(self):
        cases = (
            (native_status(status="failed", reason="script_error", error="trace"), SESSION, NOW_MS, "script_error"),
            (dict(native_status(), character_id=None), SESSION, NOW_MS, "command_receiver_unavailable"),
            (dict(native_status(), command_session_id=None), SESSION, NOW_MS, "command_receiver_unavailable"),
            (dict(native_status(), command_session_id=OTHER_SESSION), SESSION, NOW_MS, "session_mismatch"),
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

    def stop_group(self, sessions, *, final_changes=None):
        running = {"scripts": sessions, "instance_id": "native", "run_id": "run"}
        stopped = {
            **running,
            "scripts": [{**s, "status": "cancelled", "control_released": True} for s in sessions],
            "held_keys": [],
            **(final_changes or {}),
        }
        with contextlib.redirect_stdout(io.StringIO()):
            return self.run_botctl(
                ["stop", "dev/hero"],
                [
                    Result(stdout=response(running)),
                    *[Result(stdout=response({})) for _ in sessions],
                    Result(stdout=response(stopped)),
                ],
                Path("/repo"),
            )

    def test_stop_cancels_manager_before_all_executors(self):
        sessions = [
            {"id": name, "status": "running", "module_root": "/opt/beidou-pilot/bot", "modules": [{"name": name}]}
            for name in (
                "lib.agent.manager",
                "lib.agent.scheduler",
                "lib.movement.executor",
                "lib.combat.executor",
                "lib.kpq.run",
            )
        ]
        sessions[0]["modules"].append({"name": "lib.agent.scheduler"})
        sessions[0]["module_root"] = r"Z:\opt\beidou-pilot\bot"
        code, calls = self.stop_group([*sessions[1:], sessions[0]])
        self.assertEqual(code, 0)
        self.assertEqual([call[-1] for call in calls[1:-1]], [s["id"] for s in sessions])

    def test_stop_never_cancels_an_unrelated_or_ambiguous_session(self):
        manager = native_status()["script"]
        probe = native_status(session=OTHER_SESSION, module_root="/work/scripts/probe")["script"]
        worker = {**manager, "modules": [{"name": "lib.movement.executor"}]}
        for scripts in (
            [probe],
            [manager, probe],
            [worker, worker],
            [manager, {**manager, "id": OTHER_SESSION}],
            [manager, {**manager, "id": OTHER_SESSION, "modules": [{"name": "lib.world"}]}],
            [{**manager, "modules": []}],
            [{**manager, "id": None}],
        ):
            with self.subTest(scripts=scripts), contextlib.redirect_stderr(io.StringIO()):
                code, calls = self.stop_group(scripts)
                self.assertEqual(code, 1)
                self.assertEqual(len(calls), 1)

    def test_stop_requires_original_run_terminal_session_and_released_keys(self):
        manager = native_status()["script"]
        final = {**manager, "control_released": True, "status": "cancelled"}
        for changes in (
            {"run_id": "replacement"},
            {"instance_id": "replacement"},
            {"scripts": []},
            {"scripts": [{**final, "control_released": False}]},
            {"scripts": [{**final, "status": "unknown"}]},
            {"scripts": [final, {**manager, "id": OTHER_SESSION}]},
            {"held_keys": ["left"]},
            {"held_keys": None},
        ):
            with self.subTest(changes=changes), contextlib.redirect_stderr(io.StringIO()):
                code, calls = self.stop_group([manager], final_changes=changes)
                self.assertEqual(code, 1)
                self.assertEqual(len(calls), 3)

    def test_stop_refuses_without_unique_session(self):
        idle = native_status(status="completed")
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
