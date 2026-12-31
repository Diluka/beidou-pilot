"""离线验证统一账号配置与 GUI 选角；不替代真实客户端入图。"""

from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

from beidou_pilot.backend import Backend
from beidou_pilot.bridge import BridgeClient
from beidou_pilot.cli import main
from beidou_pilot.errors import ClientError, JsonObject
from beidou_pilot.profile import (
    CharacterCreation,
    LoginRequest,
    load_account_profile,
    load_profile,
    validate_character_creation,
    validate_login_request,
)
from beidou_pilot.session import open_game
from .test_bridge import BridgeFiles, bot_controller_script, bot_session_scripts, write_agent_package


def character_windows():
    return [{"vtables": ["0xaf6e3c"]}, {"address": "0x12340000", "vtables": ["0xaf6d90"],
                                        "buttons": [{"control_id": 1000, "enabled": True}]}]


class LoginProfileContract(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.files = BridgeFiles(self.root)
        self.files.runtime.update(character_id=7, channel=1)
        (self.root / "state/container.json").write_text(json.dumps(self.files.runtime))
        self.enterContext(patch.dict(os.environ, self.files.environment))
        self.server = self.root / "server.json"
        self.server.write_text(
            json.dumps({key: value for key, value in self.files.runtime["target"].items() if key != "network"})
        )
        self.account = self.root / "account.json"
        self.account.write_text(
            '{"username":"fixture-user","password":"fixture-password","character_id":7,"channel":1}'
        )
        self.account.chmod(0o600)

    def stage_reads(self, *reports: JsonObject):
        stages = iter(reports)

        def read(name: str, *arguments: str) -> JsonObject:
            self.assertEqual("stage", name)
            return next(stages)

        return patch.object(Backend, "read", side_effect=read)

    def test_account_identity_does_not_change_existing_cid_contract(self) -> None:
        self.account.write_text('{"username":"fixture","password":"secret"}')
        account = load_account_profile(self.account)
        self.assertEqual("fixture", account.username)
        self.assertNotIn("secret", repr(account))
        with self.assertRaises(ClientError):
            load_profile(self.account)
        self.account.chmod(0o644)
        with self.assertRaises(ClientError) as error:
            load_account_profile(self.account)
        self.assertEqual("private_file_permissions", error.exception.code)

    def test_account_world_and_channel_match_existing_profile_contract(self) -> None:
        self.account.write_text('{"username":"fixture","password":"secret"}')
        account = load_account_profile(self.account)
        self.assertEqual((0, 0), (account.world, account.channel))
        for field in ("world", "channel"):
            for value in (0, 255):
                with self.subTest(field=field, value=value):
                    self.account.write_text(json.dumps({"username": "fixture", "password": "secret", field: value}))
                    self.assertEqual(value, getattr(load_account_profile(self.account), field))
            for value in (-1, 256, True, None, "1"):
                with self.subTest(field=field, value=value), self.assertRaises(ClientError):
                    self.account.write_text(json.dumps({"username": "fixture", "password": "secret", field: value}))
                    load_account_profile(self.account)

    def test_profile_module_account_mode_and_default(self) -> None:
        command = [sys.executable, "-m", "beidou_pilot.profile"]
        result = subprocess.run([*command, str(self.account)], capture_output=True, text=True, check=True)
        self.assertEqual({"character_id": 7, "world": 0, "channel": 1}, json.loads(result.stdout))
        self.account.write_text('{"username":"fixture-user","password":"fixture-password","channel":1}')
        result = subprocess.run(
            [*command, "--mode", "account", str(self.account)], capture_output=True, text=True, check=True
        )
        self.assertEqual({"mode": "account", "world": 0, "channel": 1}, json.loads(result.stdout))
        self.assertNotIn("fixture", result.stdout + result.stderr)
        result = subprocess.run([*command, str(self.account)], capture_output=True, text=True)
        self.assertNotEqual(0, result.returncode)
        self.assertNotIn("fixture", result.stdout + result.stderr)

    def test_login_modes_and_creation_are_separate(self) -> None:
        validate_login_request(LoginRequest("account", accept_terms=True, female=False))
        validate_login_request(LoginRequest("character", character_id=7))
        for request in (
            LoginRequest("account", character_id=7),
            LoginRequest("character"),
            LoginRequest("unknown"),
            LoginRequest("account", accept_terms=1),
            LoginRequest("account", female=0),
        ):
            with self.subTest(request=request), self.assertRaises(ClientError):
                validate_login_request(request)
        creation = CharacterCreation("name", 0, 1, 2, 3, 4, 5, 6, 7, 8, False)
        validate_character_creation(creation)
        with self.assertRaises(ClientError):
            validate_character_creation(CharacterCreation("", 0, 1, 2, 3, 4, 5, 6, 7, 8, False))
        with self.assertRaises(ClientError):
            validate_character_creation(CharacterCreation("name", True, 1, 2, 3, 4, 5, 6, 7, 8, False))

    def test_creation_int32_protocol_boundaries(self) -> None:
        from dataclasses import replace

        creation = CharacterCreation("name", 0, 1, 2, 3, 4, 5, 6, 7, 8, False)
        for field_name in ("job", "face", "hair", "hair_color", "skin", "top", "bottom", "shoes", "weapon"):
            for value in (-(2**31), 2**31 - 1):
                with self.subTest(field=field_name, value=value):
                    validate_character_creation(replace(creation, **{field_name: value}))
            for value in (-(2**31) - 1, 2**31):
                with self.subTest(field=field_name, value=value), self.assertRaises(ClientError):
                    validate_character_creation(replace(creation, **{field_name: value}))

    def test_open_requires_account_and_rejects_retired_login_options(self) -> None:
        for options in (
            [],
            ["--account", str(self.account), "--character", "First", "--character-index", "0", "--channel", "1"],
            ["--account", str(self.account), "--profile", str(self.account), "--target", str(self.server)],
        ):
            with self.subTest(options=options), patch("beidou_pilot.cli.dispatch") as dispatch:
                output = io.StringIO()
                with redirect_stdout(output):
                    code = main(["--root", str(self.root), "--json", "open", *options])
                self.assertEqual(2, code)
                self.assertEqual("usage", json.loads(output.getvalue())["error"]["code"])
                dispatch.assert_not_called()

    def test_open_rejects_unsupported_world_before_login_input(self) -> None:
        self.account.write_text('{"username":"fixture","password":"secret","character_id":7,"world":1}')
        profile = load_profile(self.account)
        with (
            patch.object(BridgeClient, "login_action") as login_action,
            patch.object(Backend, "desktop") as desktop,
            self.assertRaises(ClientError) as error,
        ):
            open_game(Backend(self.root), profile=profile, server=self.server, timeout=5)
        self.assertEqual(error.exception.code, "unsupported_world")
        login_action.assert_not_called()
        desktop.assert_not_called()

    def test_open_autostarts_only_after_entry_and_reuses_the_same_bot(self) -> None:
        scripts = self.root / "scripts"
        old_bot = scripts / "bot"
        old_bot.mkdir(parents=True)
        old_entry = old_bot / "main.lua"
        old_entry.write_text('local function main(context)\n    return "old bot"\nend\n', encoding="utf-8")
        bot = self.root / "image" / "bot"
        bot_state = self.root / "workbench" / "bot"
        queue = bot_state / "queue"
        state = self.files.state
        state["character"]["id"] = 7
        command = ["--root", str(self.root), "--json", "open", "--account", str(self.account)]
        opened = {"character": {"id": 7, "hp": 20}, "ready": True, "stage": "IN_GAME"}
        with (
            patch("beidou_pilot.bot_start.WORKBENCH_SCRIPTS", scripts),
            patch.dict(os.environ, BEIDOU_BOT_ROOT=str(bot_state)),
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch("beidou_pilot.session.open_game", side_effect=lambda *a, **kw: dict(opened)) as open_game_mock,
            patch.object(BridgeClient, "snapshot", return_value=state),
            patch.object(BridgeClient, "run_script") as launch,
        ):
            self.assertFalse(queue.exists())
            output = io.StringIO()
            with redirect_stdout(output):
                self.assertEqual(2, main(command), output.getvalue())
            error = json.loads(output.getvalue())["error"]
            self.assertEqual("bot_autostart_failed", error["code"])
            self.assertEqual("image_bot_package_missing", error["details"]["cause"])
            self.assertTrue(error["details"]["client_ready"])
            launch.assert_not_called()

            write_agent_package(bot, 'local function main(context)\n    return "image bot"\nend\n')
            module_root = "Z:" + str(bot).replace("/", "\\")
            controller_id = "bot-session"
            hosted, hosted_list = bot_session_scripts(module_root)

            def launch_image_bot(*args: object, **kwargs: object) -> dict:
                state["scripts"] = [bot_controller_script(controller_id, module_root), *hosted_list]
                self.files.publish()
                return {
                    "status": "running",
                    "script_id": controller_id,
                    **{key: state[key] for key in ("instance_id", "run_id")},
                }

            launch.side_effect = launch_image_bot
            output = io.StringIO()
            with redirect_stdout(output):
                self.assertEqual(0, main(command), output.getvalue())
            open_game_mock.assert_called()
            reported = json.loads(output.getvalue())["data"]["bot"]
            for folder in ("done", "rejected", "move-results"):
                self.assertTrue((queue / folder).is_dir())
            self.assertEqual(controller_id, reported["script_id"])
            self.assertEqual(hosted, reported["agent_sessions"])
            self.assertEqual(str(bot / "agent_main.lua"), reported["script_file"])
            self.assertEqual(1, launch.call_count)
            self.assertIn('"plugin_root"', launch.call_args.kwargs["code"])
            self.assertIsNone(launch.call_args.kwargs["seconds"])
            self.assertTrue(launch.call_args.kwargs["wait_for_start"])
            self.assertEqual(str(bot), launch.call_args.kwargs["package_root"])
            self.assertIn('return "image bot"', launch.call_args.kwargs["code"])
            self.assertNotIn('return "old bot"', launch.call_args.kwargs["code"])
            self.assertEqual('local function main(context)\n    return "old bot"\nend\n', old_entry.read_text())

            output = io.StringIO()
            with redirect_stdout(output):
                self.assertEqual(0, main(command), output.getvalue())
            reused = json.loads(output.getvalue())["data"]["bot"]
            self.assertTrue(reused["reused"])
            self.assertEqual(controller_id, reused["script_id"])
            self.assertEqual(hosted, reused["agent_sessions"])
            self.assertEqual(1, launch.call_count)

    def test_live_open_starts_maintenance_and_resumes_without_repeating_login(self) -> None:
        from .img_fixture import write_img

        bot = self.root / "image/bot"
        write_agent_package(bot)
        mailbox = self.root / "bot"
        (mailbox / "queue/done").mkdir(parents=True)
        (mailbox / "queue/rejected").mkdir()
        write_img(self.root / "Data/Item/Consume/0212.img", {"02120000": {"info": {"slotMax": 200}}})
        self.files.state["character"]["id"] = 7
        report = {
            "status": "completed",
            "script_id": "original",
            "script_file": str(bot / "agent_main.lua"),
            "instance_id": self.files.state["instance_id"],
            "run_id": self.files.state["run_id"],
            "script": {"return_reason": "agent_handoff", "control_released": True},
        }
        command = ["--root", str(self.root), "--json"]
        output = io.StringIO()
        with (
            patch.dict(
                os.environ, BEIDOU_WORKBENCH_ENV="live", BEIDOU_SHOP_INDEX=str(self.root / "shop-index-live.json")
            ),
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch.dict(os.environ, BEIDOU_BOT_ROOT=str(mailbox)),
            patch("beidou_pilot.session.open_game", return_value={"character": {"id": 7, "hp": 20}}),
            patch.object(BridgeClient, "snapshot", return_value=self.files.state),
            patch("beidou_pilot.bot_start.launch_script", return_value=report) as launch,
        ):
            os.environ.pop("MAPLE_RESOURCES_CONFIG", None)
            with redirect_stdout(output):
                self.assertEqual(main([*command, "open", "--account", str(self.account)]), 0, output.getvalue())
            self.assertEqual(json.loads(output.getvalue())["data"]["bot"]["handoff"], "agent")
            context = launch.call_args.kwargs["extra_context"]
            self.assertIsNone(launch.call_args.kwargs["seconds"])
            self.assertTrue(context["agent_maintenance"])
            self.assertTrue(context["agent_login"])
            self.assertNotIn("agent_resume", context)
            self.assertEqual(context["supply_error"], "supply_catalog_unavailable")
            self.assertEqual(
                Path(context["supply_catalog"]).read_text(), "2\t2120000\t1\t0\n2120000\t200\t0\t0\t0\t0\t0\n"
            )

            self.assertNotIn("handoff_from", context)
            resume = {"character_id": 7, "previous_session": "original", "result": {"status": "stored"}}
            os.environ["BEIDOU_HANDOFF_FROM"] = "original"
            os.environ.update(BEIDOU_AGENT_RESUME=json.dumps(resume), BEIDOU_CONTROL_LEASE_CHARACTER_ID="7")
            os.environ.pop("BEIDOU_CONTROL_LEASE_TOKEN", None)
            with redirect_stdout(io.StringIO()):
                self.assertEqual(main([*command, "script", "start"]), 2)
                os.environ["BEIDOU_CONTROL_LEASE_TOKEN"] = "fixture"
                lease = {
                    "owner": "supply",
                    "sender": "agent-operation",
                    "token": "fixture",
                    "request_id": "original",
                    "session_id": "original",
                    "run_id": report["run_id"],
                    "instance_id": report["instance_id"],
                }
                self.assertEqual(main([*command, "script", "start"]), 2)
                Backend(self.root).paths.control_lease.write_text(json.dumps(lease))
                self.assertEqual(main([*command, "script", "start", "--seconds", "5"]), 2)
                with patch.dict(os.environ, BEIDOU_CONTROL_LEASE_CHARACTER_ID="8"):
                    self.assertEqual(main([*command, "script", "start"]), 2)
                launch.assert_called_once()
                self.assertEqual(main([*command, "script", "start"]), 0)
            context = launch.call_args.kwargs["extra_context"]
            self.assertTrue(context["agent_maintenance"])
            self.assertFalse(context["agent_login"])
            self.assertEqual(context["agent_resume"], resume)
            self.assertEqual(context["handoff_from"], "original")
            with patch.dict(os.environ, BEIDOU_HANDOFF_IDLE="shop_close"), redirect_stdout(io.StringIO()):
                self.assertEqual(main([*command, "script", "start"]), 2)
            del os.environ["BEIDOU_AGENT_RESUME"]
            with patch.dict(os.environ, BEIDOU_HANDOFF_IDLE="resident"), redirect_stdout(io.StringIO()):
                lease_path = Backend(self.root).paths.control_lease
                for sender in ("reward", "advance", "agent-operation"):
                    lease_path.write_text(json.dumps({**lease, "sender": sender}))
                    self.assertEqual(main([*command, "script", "start"]), 0)
                    context = launch.call_args.kwargs["extra_context"]
                    self.assertEqual(context["handoff_idle"], "resident")
                    self.assertEqual(context["handoff_from"], "original")
                    self.assertFalse(context["agent_login"])
                    self.assertTrue(context.keys().isdisjoint({"agent_resume", "reward_resume", "advance_resume"}))
                with patch.dict(os.environ, BEIDOU_HANDOFF_FROM="other"):
                    self.assertEqual(main([*command, "script", "start"]), 2)
                with patch.dict(os.environ, BEIDOU_REWARD_RESUME="{}"):
                    self.assertEqual(main([*command, "script", "start"]), 2)
                self.assertEqual(main([*command, "script", "start", "--seconds", "5"]), 2)
            with patch.dict(os.environ, BEIDOU_HANDOFF_IDLE="shop_close"), redirect_stdout(io.StringIO()):
                with patch.dict(os.environ, BEIDOU_CONTROL_LEASE_CHARACTER_ID="8"):
                    self.assertEqual(main([*command, "script", "start"]), 2)
                self.assertEqual(main([*command, "script", "start", "--seconds", "5"]), 2)
                self.assertEqual(main([*command, "script", "start"]), 0)
                context = launch.call_args.kwargs["extra_context"]
                self.assertEqual(context["handoff_idle"], "shop_close")
                self.assertEqual(context["handoff_from"], "original")
                self.assertNotIn("agent_resume", context)
                self.assertNotIn("stopped_follow", context)
            with patch.dict(os.environ, BEIDOU_HANDOFF_IDLE="teleport"), redirect_stdout(io.StringIO()):
                self.assertEqual(main([*command, "script", "start"]), 0)
                context = launch.call_args.kwargs["extra_context"]
                self.assertEqual(context["handoff_idle"], "teleport")
                self.assertEqual(context["handoff_from"], "original")
                self.assertNotIn("agent_resume", context)
                self.assertNotIn("stopped_follow", context)
                previous = {"sender": "Alice", "target": "Bob", "kind": "follow", "request_id": "old"}
                self.files.state["script"] = {
                    "id": "original",
                    "status": "completed",
                    "control_released": True,
                    "module_root": str(bot),
                    "modules": [{"name": "lib.agent.manager"}],
                    "return_value": {"resume": {"kind": "follow_travel", "previous": previous}},
                }
                self.files.state["scripts"] = [self.files.state["script"]]
                self.assertEqual(main([*command, "script", "start"]), 0)
                context = launch.call_args.kwargs["extra_context"]
                self.assertEqual(context["stopped_follow"], {"sender": "Alice", "target": "Bob"})
                self.assertNotIn("agent_resume", context)
            with patch.dict(os.environ, BEIDOU_HANDOFF_IDLE="shop_close"), redirect_stdout(io.StringIO()):
                manager = self.files.state["scripts"][0]
                self.files.state["script"] = dict(
                    manager,
                    id="other",
                    return_value={"operation": {"kind": "shop_close"}, "resume": {"pending_id": "unrelated"}},
                )
                for intake in ({"pending_id": "new"}, {"pending_chat": {"id": "chat_2", "kind": "stop"}}):
                    manager["return_value"] = {
                        "operation": {"kind": "shop_close"},
                        "resume": {"kind": "supply", "previous": previous, "last_command_ms": 123, **intake},
                    }
                    self.assertEqual(main([*command, "script", "start"]), 0)
                    context = launch.call_args.kwargs["extra_context"]
                    self.assertEqual(context["handoff_intake"], {"last_command_ms": 123, **intake})
                    self.assertNotIn("agent_resume", context)
                    self.assertNotIn("stopped_follow", context)
                    self.files.state["script"] = None

    def test_script_status_reports_command_owner_during_a_bound_handoff_only(self):
        session = "f" * 32
        script = bot_controller_script(session, "/opt/beidou-pilot/bot")
        script.update(status="completed", control_released=True, reason="script_returned", return_reason="agent_handoff",
                      return_value={"done": True, "kind": "agent_operation", "character_id": 7, "command_handoff": True})
        self.files.state.update(script=script, scripts=[script])
        for actor, ready, receiver in ((7, True, session), (7, False, session), (8, True, None), (None, False, None)):
            self.files.state["ready"] = ready
            if actor is None:
                self.files.state["character"] = None
            else:
                self.files.state["character"]["id"] = actor
            self.files.publish()
            output = io.StringIO()
            with redirect_stdout(output):
                self.assertEqual(main(["--root", str(self.root), "--json", "script", "status"]), 0, output.getvalue())
            data = json.loads(output.getvalue())["data"]
            self.assertEqual(data["map_id"], 100)
            self.assertEqual(data["ready"], ready)
            self.assertEqual(data["character_id"], 7 if actor == 7 else None)
            self.assertEqual(data["command_session_id"], receiver)

    def test_open_recovers_from_unanswered_stage_and_autostarts_without_replaying_selection(self) -> None:
        bot = self.root / "image" / "bot"
        write_agent_package(bot)
        bot_state = self.root / "workbench" / "bot"
        (bot_state / "queue/done").mkdir(parents=True)
        (bot_state / "queue/rejected").mkdir()
        (self.root / "state/agent-bridge-build.json").write_text("{}")
        state = self.files.state
        run = state["run_id"]
        run_dir = Path(self.files.runtime["run_dir"])
        attempt = run_dir / "open-character-attempt.json"
        attempt.write_text(
            json.dumps(
                {
                    "protocol": 1,
                    "operation": "select_character",
                    "run_id": run,
                    "character_id": 7,
                    "request_id": "prior-selection",
                }
            )
        )
        state["ready"] = False
        requests: list[str] = []
        stop = threading.Event()

        def peer() -> None:
            directory = self.files.directory
            request = directory / "observation-request.txt"
            while not stop.wait(0.01):
                self.files.publish()
                try:
                    _, _, request_id, domain = request.read_text().split()
                except FileNotFoundError:
                    continue
                if request_id in requests:
                    continue
                requests.append(request_id)
                if len(requests) == 1:
                    continue  # 原生进程仍运行，阶段响应漏掉一次。
                stage = "CHARACTER_SELECT" if len(requests) == 2 else "IN_GAME"
                if stage == "IN_GAME":
                    state["character"] = {**state["character"], "id": 7}
                    state["ready"] = True
                    self.files.publish()
                temporary = directory / "stage-response.tmp"
                temporary.write_text(
                    json.dumps(
                        {
                            **state,
                            "request_id": request_id,
                            "domain": domain,
                            "status": "ok",
                            "data": {"stage": stage, "unavailable": []},
                        }
                    )
                )
                temporary.replace(directory / "observation.json")

        output = io.StringIO()
        with (
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch.dict(os.environ, BEIDOU_BOT_ROOT=str(bot_state)),
            patch("beidou_pilot.bot_start._await_agent_sessions", return_value={"agent_sessions": {}}),
            patch.object(Backend, "desktop") as desktop,
            patch.object(BridgeClient, "login_action") as select,
            patch.object(
                BridgeClient,
                "run_script",
                return_value={"status": "running", "script_id": "bot-session",
                              "instance_id": state["instance_id"], "run_id": run},
            ) as launch,
            redirect_stdout(output),
        ):
            thread = threading.Thread(target=peer)
            thread.start()
            try:
                self.assertEqual(
                    0,
                    main(
                        [
                            "--root",
                            str(self.root),
                            "--json",
                            "--debug",
                            "open",
                            "--account",
                            str(self.account),
                            "--timeout",
                            "8",
                        ]
                    ),
                    output.getvalue(),
                )
            finally:
                stop.set()
                thread.join()
        result = json.loads(output.getvalue())["data"]
        self.assertEqual(3, len(requests))
        self.assertEqual([], result["actions"])
        self.assertEqual(7, result["character"]["id"])
        self.assertEqual(run, result["state"]["client"]["run_id"])
        self.assertEqual("bot-session", result["bot"]["script_id"])
        self.assertEqual("prior-selection", json.loads(attempt.read_text())["request_id"])
        self.assertTrue((run_dir / "bot-autostart.attempt").is_file())
        desktop.assert_not_called()
        select.assert_not_called()
        self.assertEqual(1, launch.call_count)

    def test_open_with_only_transient_stage_reports_stops_at_deadline(self) -> None:
        backend = Backend(self.root)
        profile = load_profile(self.account)
        run_dir = Path(self.files.runtime["run_dir"])
        report = {"stage": "STARTING", "observation_error": {"code": "native_observation_timeout"}}
        attempt = run_dir / "open-character-attempt.json"
        for with_attempt in (False, True):
            if with_attempt:
                attempt.write_text(
                    json.dumps(
                        {
                            "protocol": 1,
                            "operation": "select_character",
                            "run_id": self.files.runtime["run_id"],
                            "character_id": 7,
                            "request_id": "prior-selection",
                        }
                    )
                )
            now = 100.0

            def sleep(seconds: float) -> None:
                nonlocal now
                now += seconds

            with (
                self.subTest(with_attempt=with_attempt),
                patch("beidou_pilot.session.time.monotonic", side_effect=lambda: now),
                patch("beidou_pilot.session.time.sleep", side_effect=sleep),
                patch.object(backend, "read", return_value=report) as read,
                patch.object(backend, "desktop") as desktop,
                patch.object(BridgeClient, "login_action") as select,
                self.assertRaises(ClientError) as failed,
            ):
                open_game(backend, profile=profile, timeout=5)
            self.assertEqual(105, now)
            self.assertEqual("open_character_result_unknown" if with_attempt else "open_timeout", failed.exception.code)
            self.assertEqual({("stage", "--open-deadline", "105.0")}, {request.args for request in read.call_args_list})
            self.assertGreater(read.call_count, 1)
            self.assertLess(read.call_count, 100)
            diagnostic = json.loads(Path(failed.exception.details["diagnostic"]).read_text())
            self.assertEqual(report, diagnostic["stage"])
            desktop.assert_not_called()
            select.assert_not_called()

    def test_open_does_not_replay_bot_admission_when_result_is_unknown(self) -> None:
        self.files.state["character"]["id"] = 7
        bot = self.root / "image" / "bot"
        write_agent_package(bot)
        bot_state = self.root / "workbench" / "bot"
        (bot_state / "queue/done").mkdir(parents=True)
        (bot_state / "queue/rejected").mkdir()
        command = ["--root", str(self.root), "--json", "open", "--account", str(self.account)]
        with (
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch.dict(os.environ, BEIDOU_BOT_ROOT=str(bot_state)),
            patch("beidou_pilot.session.open_game", return_value={"character": {"hp": 20}}),
            patch.object(BridgeClient, "snapshot", return_value=self.files.state),
            patch.object(BridgeClient, "run_script", side_effect=ClientError("bridge_timeout", "未知")) as launch,
        ):
            for cause in ("bridge_timeout", "bot_autostart_already_attempted"):
                output = io.StringIO()
                with redirect_stdout(output):
                    self.assertEqual(2, main(command))
                error = json.loads(output.getvalue())["error"]
                self.assertEqual("bot_autostart_failed", error["code"])
                self.assertTrue(error["details"]["client_ready"])
                self.assertEqual(cause, error["details"]["cause"])
            launch.assert_called_once()

    def test_first_open_focuses_unselected_character_before_start(self) -> None:
        backend = Backend(self.root)
        profile = load_profile(self.account)
        run = self.files.runtime["run_id"]
        identity = {"instance_id": "client-1", "run_id": run, "pid": 42, "ready": False, "character": None}
        login = {"characters_available": True, "characters": [{"id": 7, "index": 0}], "selected_index": -1,
                 "request_pending": False, "transition_pending": False}
        page = {"stage": "CHARACTER_SELECT", "login": login, "windows": character_windows()[1:]}
        attempt = Path(self.files.runtime["run_dir"]) / "open-character-attempt.json"
        actions = []

        def read(domain, *args):
            if domain == "observe":
                return {"native_values_valid": True, "position": {"x": 1, "y": 2}, "character": {"id": 7}}
            self.assertEqual("stage", domain)
            return {"stage": "IN_GAME"} if identity["ready"] else page

        def dispatch(action, window, index, cid, **kwargs):
            self.assertEqual(("0x12340000", "0", "7"), (window, index, cid))
            self.assertEqual((run, 42), (kwargs["expected_run_id"], kwargs["expected_pid"]))
            actions.append(action)
            if action == "focus_character":
                self.assertFalse(attempt.exists())
                page.update(login={**login, "selected_index": 0}, windows=character_windows())
            else:
                self.assertEqual("select_character", action)
                self.assertEqual(0, page["login"]["selected_index"])
                self.assertTrue(attempt.is_file())
                identity["ready"] = True
            return {"status": "dispatched"}

        with (
            patch.object(backend, "read", side_effect=read),
            patch.object(BridgeClient, "snapshot", return_value=identity),
            patch.object(BridgeClient, "login_action", side_effect=dispatch),
        ):
            result = open_game(backend, profile=profile, timeout=5)
        self.assertEqual(["focus_character", "select_character"], actions)
        self.assertTrue(result["ready"])
        self.assertEqual(7, result["character"]["id"])

    def test_unconfirmed_focus_never_starts_or_repeats_on_reopen(self) -> None:
        backend = Backend(self.root)
        profile = load_profile(self.account)
        login = {"characters_available": True, "characters": [{"id": 7, "index": 0}], "selected_index": -1}
        page = {"stage": "CHARACTER_SELECT", "login": login, "windows": character_windows()[1:]}
        identity = {"instance_id": "client-1", "run_id": self.files.runtime["run_id"], "pid": 42, "ready": False}
        with (
            patch.object(backend, "read", return_value=page),
            patch.object(BridgeClient, "snapshot", return_value=identity),
            patch.object(BridgeClient, "login_action", return_value={"status": "dispatched"}) as action,
        ):
            for code in ("character_selection_unconfirmed", "gui_login_action_unknown"):
                with self.assertRaises(ClientError) as raised:
                    open_game(backend, profile=profile, timeout=5)
                self.assertEqual(code, raised.exception.code)
        action.assert_called_once()
        self.assertEqual("focus_character", action.call_args.args[0])
        self.assertFalse((Path(self.files.runtime["run_dir"]) / "open-character-attempt.json").exists())

    def test_gui_selects_the_account_cid(self) -> None:
        first = {"id": 6, "name": "First", "index": 0}
        desired = {"id": 7, "name": "Desired", "index": 1}
        running = {
            "running": True,
            "renderer": "intel",
            "client": {"container_id": self.files.environment["HOSTNAME"], "run_id": self.files.environment["RUN_ID"]},
            "game_geometry": {"x": 0, "y": 0, "width": 1280, "height": 720},
        }
        roster = {"characters_available": True, "characters": [first, desired]}
        for observed in (desired,):
            with self.subTest(observed=observed["id"]):
                pages = iter(("credentials", "channel"))
                disabled = character_windows()
                disabled[1]["buttons"][0]["enabled"] = False
                selected = {**running, "stage": "CHARACTER_SELECT", "login": {**roster, "selected_index": 1}}
                stages = iter(
                    (
                        {**running, "stage": "LOGIN"},
                        {
                            **running,
                            "stage": "CHANNEL_SELECT",
                            "channel_panel": {
                                "channels": [
                                    {"channel": 1, "root_rect": {"left": 0, "right": 20, "top": 0, "bottom": 20}},
                                    {"channel": 2, "root_rect": {"left": 20, "right": 40, "top": 0, "bottom": 20}},
                                ]
                            },
                        },
                        {**running, "stage": "CHARACTER_SELECT", "login": {**roster, "selected_index": 0},
                         "windows": character_windows()},
                        {**running, "stage": "STARTING", "observation_error": {"code": "native_observation_busy"}},
                        selected,
                        {**selected, "windows": character_windows()[1:]},  # 有列表，但详情窗未就绪。
                        selected,
                        {**selected, "windows": disabled},
                        selected,
                        {**selected, "windows": character_windows()},
                        {**running, "stage": "IN_GAME", "world_id": 0, "channel": 2},
                    )
                )

                def read(name: str, *arguments: str) -> JsonObject:
                    if name == "stage":
                        return next(stages)
                    if name == "observe":
                        return {
                            "native_values_valid": True,
                            "world_id": 0,
                            "position": {"x": 0, "y": 0},
                            "character": {**observed, "hp": 20},
                        }
                    self.fail(f"未预期的引擎调用：{name}")

                output = io.StringIO()
                with (
                    patch.object(Backend, "read", side_effect=read),
                    patch.object(Backend, "_run") as invoke,
                    patch.object(Backend, "desktop") as desktop,
                    patch(
                        "beidou_pilot.gui_login.advance_existing_login",
                        side_effect=lambda *args, **kwargs: next(pages, None),
                    ),
                    patch(
                        "beidou_pilot.bridge.BridgeClient.snapshot",
                        return_value={
                            "instance_id": "client-1",
                            "run_id": self.files.environment["RUN_ID"],
                            "pid": self.files.runtime["pid"] + 1000,
                        },
                    ),
                    patch(
                        "beidou_pilot.bridge.BridgeClient.login_action", return_value={"status": "dispatched"}
                    ) as login_action,
                    patch("beidou_pilot.session.os.fsync", wraps=os.fsync) as file_sync,
                    patch("beidou_pilot.session._fsync_directory") as directory_sync,
                    patch("beidou_pilot.session.time.sleep"),
                    patch("beidou_pilot.bot_start.autostart_manager", return_value={
                        "status": "running", "script_id": "bot", "instance_id": "client-1",
                        "run_id": self.files.environment["RUN_ID"], "script_file": "agent_main.lua",
                    }),
                    redirect_stdout(output),
                ):
                    code = main(
                        [
                            "--root",
                            str(self.root),
                            "--json",
                            "open",
                            "--server",
                            str(self.server),
                            "--account",
                            str(self.account),
                        ]
                    )
                self.assertEqual(0, code, output.getvalue())
                result = json.loads(output.getvalue())
                self.assertEqual(7, result["data"]["character"]["id"])
                self.assertEqual(2, result["data"]["channel"])
                self.assertEqual(str(self.root / "server.json"), result["data"]["server_file"])
                desktop.assert_not_called()
                self.assertEqual(
                    [("focus_character", "0x12340000", "1", "7"), ("select_character", "0x12340000", "1", "7")],
                    [invoked.args for invoked in login_action.call_args_list],
                )
                self.assertEqual(1, file_sync.call_count, "attempt 文件须在发布前 fsync")
                directory_sync.assert_called_once_with(Path(self.files.runtime["run_dir"]))
                self.assertEqual(("select_character", "0x12340000", "1", "7"), login_action.call_args.args)
                self.assertEqual(self.files.environment["RUN_ID"], login_action.call_args.kwargs["expected_run_id"])
                native_pid = self.files.runtime["pid"] + 1000
                self.assertNotEqual(
                    native_pid, self.files.runtime["pid"], "合同必须覆盖容器 PID 与原生 PID 命名空间不同"
                )
                self.assertEqual(native_pid, login_action.call_args.kwargs["expected_pid"])
                attempt = json.loads((Path(self.files.runtime["run_dir"]) / "open-character-attempt.json").read_text())
                self.assertEqual(login_action.call_args.kwargs["request_id"], attempt["request_id"])
                self.assertEqual(native_pid, attempt["pid"])
                self.assertFalse(
                    any(invoked.args[:1] == ("runtime-ui",) for invoked in invoke.call_args_list),
                    "登录页原生动作不再使用运行时 UI 键鼠注入",
                )
                self.assertNotIn("fixture-password", output.getvalue())

    def test_character_submit_rejects_mismatched_bridge_run(self) -> None:
        desired = {"id": 7, "name": "Desired", "index": 1}
        running = {
            "running": True,
            "renderer": "intel",
            "client": {"container_id": self.files.environment["HOSTNAME"], "run_id": self.files.environment["RUN_ID"]},
            "game_geometry": {"x": 0, "y": 0, "width": 1280, "height": 720},
        }
        character = {
            **running,
            "stage": "CHARACTER_SELECT",
            "login": {"characters_available": True, "characters": [desired], "selected_index": 1},
            "windows": character_windows(),
        }
        with (
            self.stage_reads(character, character),
            patch.object(Backend, "desktop") as desktop,
            patch(
                "beidou_pilot.bridge.BridgeClient.snapshot",
                return_value={"instance_id": "client-1", "run_id": "another-run", "pid": 364},
            ),
            patch("beidou_pilot.bridge.BridgeClient.login_action") as login_action,
            self.assertRaises(ClientError) as raised,
        ):
            open_game(Backend(self.root), profile=load_profile(self.account), server=self.server, timeout=5)
        self.assertEqual("bridge_identity_changed", raised.exception.code)
        desktop.assert_not_called()
        login_action.assert_not_called()
        self.assertFalse((Path(self.files.runtime["run_dir"]) / "open-character-attempt.json").exists())

    def test_stalled_selection_requires_the_same_idle_page_after_dispatch(self) -> None:
        backend = Backend(self.root)
        profile = load_profile(self.account)
        run = self.files.runtime["run_id"]
        identity = {"instance_id": "client-1", "run_id": run, "pid": 42}
        login = {"characters_available": True, "characters": [{"id": 7, "index": 0}], "selected_index": 0,
                 "request_pending": False, "transition_pending": False}
        info, window = character_windows()
        page = {"stage": "CHARACTER_SELECT", "running": True, "instance_id": "client-1", "client": {"run_id": run},
                "login": login, "windows": [info, window], "unavailable": []}
        attempt = Path(self.files.runtime["run_dir"]) / "open-character-attempt.json"
        for incident, change in (
            ("idle", {}), ("pending", {"login": {**login, "request_pending": True}}),
            ("changing", {"login": {**login, "transition_pending": True}}),
            ("window", {"windows": [info, {**window, "address": "other"}]}), ("no_info", {"windows": [window]}),
            ("other", {"login": {**login, "characters": [{"id": 9, "index": 0}]}}),
            ("lost", {}), ("gap", {}), ("unconfirmed", {}), ("prior", {}),
        ):
            now = 0.0
            def sleep(seconds):
                nonlocal now
                now += seconds

            def read(*args):
                if now >= 5 or incident == "lost" and now > .6 or incident == "gap" and 1 <= now < 4:
                    return {"stage": "STARTING", "observation_error": {"code": "native_observation_timeout"}}
                return {**page, **change} if 1 <= now < 2 else page

            if incident != "prior":
                attempt.unlink(missing_ok=True)
            with (
                self.subTest(incident=incident), patch.object(backend, "read", side_effect=read),
                patch("beidou_pilot.session.time.monotonic", side_effect=lambda: now),
                patch("beidou_pilot.session.time.sleep", side_effect=sleep),
                patch.object(BridgeClient, "snapshot", return_value=identity),
                patch.object(BridgeClient, "login_action", return_value={"status": "dispatched"}) as action,
                self.assertRaises(ClientError) as failed,
            ):
                if incident == "unconfirmed":
                    action.side_effect = ClientError("gui_native_action_timeout", "timeout")
                open_game(backend, profile=profile, timeout=5)
            self.assertEqual(action.call_count, 0 if incident == "prior" else 1)
            self.assertEqual(failed.exception.code, "open_character_result_unknown")
            report = failed.exception.details["selection"]
            self.assertEqual(report["last_stage"], "CHARACTER_SELECT")
            self.assertEqual(report["stalled"], incident == "idle", incident)
            self.assertEqual(json.loads(Path(failed.exception.details["diagnostic"]).read_text())["selection"], report)

    def test_explicit_unpublished_selection_refreshes_before_one_dispatch(self) -> None:
        backend = Backend(self.root)
        profile = load_profile(self.account)
        page = {"stage": "CHARACTER_SELECT", "login": {"characters_available": True,
                "characters": [{"id": 7, "index": 0}], "selected_index": 0},
                "windows": character_windows()}
        attempt = Path(self.files.runtime["run_dir"]) / "open-character-attempt.json"
        for reason in ("stale_bridge_state", "login_action_expired"):
            attempt.unlink(missing_ok=True)
            error = ClientError(reason, "snapshot") if reason == "stale_bridge_state" else ClientError(
                "gui_native_action_rejected", "expired", {"reason": reason})
            with (
                self.subTest(reason=reason),
                patch.object(backend, "read", side_effect=[page, page, page, page, {"stage": "IN_GAME"},
                    {"native_values_valid": True, "position": {"x": 1, "y": 2}, "character": {"id": 7}}]),
                patch.object(BridgeClient, "snapshot", return_value={"instance_id": "client-1",
                             "run_id": self.files.runtime["run_id"], "pid": 42, "ready": True}),
                patch.object(BridgeClient, "login_action", side_effect=[error, {"status": "dispatched"}]) as action,
                patch("beidou_pilot.session.time.sleep"),
            ):
                result = open_game(backend, profile=profile, timeout=5)
            self.assertEqual(result["actions"], ["character"])
            self.assertEqual(action.call_count, 2)
            self.assertNotEqual(action.call_args_list[0].kwargs["request_id"], action.call_args.kwargs["request_id"])
            self.assertEqual(json.loads(attempt.read_text())["request_id"], action.call_args.kwargs["request_id"])

    def test_character_submit_timeout_is_fenced_across_open_calls(self) -> None:
        desired = {"id": 7, "name": "Desired", "index": 1}
        running = {
            "running": True,
            "renderer": "intel",
            "client": {"container_id": self.files.environment["HOSTNAME"], "run_id": self.files.environment["RUN_ID"]},
            "game_geometry": {"x": 0, "y": 0, "width": 1280, "height": 720},
        }
        character = {
            **running,
            "stage": "CHARACTER_SELECT",
            "login": {"characters_available": True, "characters": [desired], "selected_index": 1},
            "windows": character_windows(),
        }
        backend = Backend(self.root)
        profile = load_profile(self.account)
        with (
            self.stage_reads(character, character, {**running, "stage": "STOPPED"}),
            patch.object(Backend, "desktop") as desktop,
            patch(
                "beidou_pilot.bridge.BridgeClient.snapshot",
                return_value={
                    "instance_id": "client-1",
                    "run_id": self.files.environment["RUN_ID"],
                    "pid": os.getpid(),
                },
            ),
            patch(
                "beidou_pilot.bridge.BridgeClient.login_action",
                side_effect=ClientError("gui_native_action_timeout", "timeout"),
            ) as login_action,
            patch("beidou_pilot.session.time.sleep"),
            self.assertRaises(ClientError) as first,
        ):
            open_game(backend, profile=profile, server=self.server, timeout=5)
        self.assertEqual("open_character_result_unknown", first.exception.code)
        self.assertEqual(1, login_action.call_count)
        desktop.assert_not_called()
        attempt = Path(self.files.runtime["run_dir"]) / "open-character-attempt.json"
        self.assertTrue(attempt.is_file())

        with (
            self.stage_reads(character, {**running, "stage": "STOPPED"}),
            patch.object(Backend, "desktop") as second_desktop,
            patch("beidou_pilot.bridge.BridgeClient.login_action") as second_login_action,
            patch("beidou_pilot.session.time.sleep"),
            self.assertRaises(ClientError) as second,
        ):
            open_game(backend, profile=profile, server=self.server, timeout=5)
        self.assertEqual("open_character_result_unknown", second.exception.code)
        second_login_action.assert_not_called()
        second_desktop.assert_not_called()

    def test_character_submit_directory_sync_failure_never_dispatches(self) -> None:
        desired = {"id": 7, "name": "Desired", "index": 1}
        running = {
            "running": True,
            "renderer": "intel",
            "client": {"container_id": self.files.environment["HOSTNAME"], "run_id": self.files.environment["RUN_ID"]},
            "game_geometry": {"x": 0, "y": 0, "width": 1280, "height": 720},
        }
        character = {
            **running,
            "stage": "CHARACTER_SELECT",
            "login": {"characters_available": True, "characters": [desired], "selected_index": 1},
            "windows": character_windows(),
        }
        with (
            self.stage_reads(character, character),
            patch.object(Backend, "desktop") as desktop,
            patch(
                "beidou_pilot.bridge.BridgeClient.snapshot",
                return_value={
                    "instance_id": "client-1",
                    "run_id": self.files.environment["RUN_ID"],
                    "pid": os.getpid(),
                },
            ),
            patch("beidou_pilot.bridge.BridgeClient.login_action") as login_action,
            patch("beidou_pilot.session._fsync_directory", side_effect=OSError("fsync failed")),
            self.assertRaises(ClientError) as raised,
        ):
            open_game(Backend(self.root), profile=load_profile(self.account), server=self.server, timeout=5)
        self.assertEqual("open_character_attempt_write_failed", raised.exception.code)
        desktop.assert_not_called()
        login_action.assert_not_called()
        self.assertTrue((Path(self.files.runtime["run_dir"]) / "open-character-attempt.json").is_file())

    def test_explicit_native_rejection_clears_fence_for_retry(self) -> None:
        desired = {"id": 7, "name": "Desired", "index": 1}
        running = {
            "running": True,
            "renderer": "intel",
            "client": {"container_id": self.files.environment["HOSTNAME"], "run_id": self.files.environment["RUN_ID"]},
            "game_geometry": {"x": 0, "y": 0, "width": 1280, "height": 720},
        }
        character = {
            **running,
            "stage": "CHARACTER_SELECT",
            "login": {"characters_available": True, "characters": [desired], "selected_index": 1},
            "windows": character_windows(),
        }
        with (
            self.stage_reads(character, character),
            patch(
                "beidou_pilot.bridge.BridgeClient.snapshot",
                return_value={
                    "instance_id": "client-1",
                    "run_id": self.files.environment["RUN_ID"],
                    "pid": os.getpid(),
                },
            ),
            patch(
                "beidou_pilot.bridge.BridgeClient.login_action",
                side_effect=ClientError("gui_native_action_rejected", "not invoked"),
            ),
            self.assertRaises(ClientError) as raised,
        ):
            open_game(Backend(self.root), profile=load_profile(self.account), server=self.server, timeout=5)
        self.assertEqual("gui_native_action_rejected", raised.exception.code)
        self.assertFalse((Path(self.files.runtime["run_dir"]) / "open-character-attempt.json").exists())

    def test_rejection_fence_clear_failures_remain_fail_closed(self) -> None:
        desired = {"id": 7, "name": "Desired", "index": 1}
        running = {
            "running": True,
            "renderer": "intel",
            "client": {"container_id": self.files.environment["HOSTNAME"], "run_id": self.files.environment["RUN_ID"]},
            "game_geometry": {"x": 0, "y": 0, "width": 1280, "height": 720},
        }
        character = {
            **running,
            "stage": "CHARACTER_SELECT",
            "login": {"characters_available": True, "characters": [desired], "selected_index": 1},
            "windows": character_windows(),
        }
        attempt = Path(self.files.runtime["run_dir"]) / "open-character-attempt.json"
        real_unlink = Path.unlink

        for failure in ("unlink", "directory_fsync"):
            with self.subTest(failure=failure):
                if failure == "unlink":
                    clear_failure = patch("pathlib.Path.unlink", side_effect=OSError("unlink failed"))
                else:
                    clear_failure = patch(
                        "beidou_pilot.session._fsync_directory", side_effect=(None, OSError("fsync failed"), None)
                    )
                with (
                    self.stage_reads(character, character),
                    patch(
                        "beidou_pilot.bridge.BridgeClient.snapshot",
                        return_value={
                            "instance_id": "client-1",
                            "run_id": self.files.environment["RUN_ID"],
                            "pid": os.getpid(),
                        },
                    ),
                    patch(
                        "beidou_pilot.bridge.BridgeClient.login_action",
                        side_effect=ClientError("gui_native_action_rejected", "not invoked"),
                    ),
                    clear_failure,
                    self.assertRaises(ClientError) as raised,
                ):
                    open_game(Backend(self.root), profile=load_profile(self.account), server=self.server, timeout=5)
                self.assertEqual("open_character_attempt_clear_failed", raised.exception.code)
                self.assertIs(raised.exception.details["retry_allowed"], False)
                self.assertTrue(attempt.is_file(), "清除未可靠持久化时须恢复或保留 fence")
                with (
                    self.stage_reads(character, {**running, "stage": "STOPPED"}),
                    patch("beidou_pilot.bridge.BridgeClient.login_action") as retry,
                    patch("beidou_pilot.session.time.sleep"),
                    self.assertRaises(ClientError) as blocked,
                ):
                    open_game(Backend(self.root), profile=load_profile(self.account), server=self.server, timeout=5)
                self.assertEqual("open_character_result_unknown", blocked.exception.code)
                retry.assert_not_called()
                real_unlink(attempt)
