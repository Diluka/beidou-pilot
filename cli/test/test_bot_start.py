"""公共主控启动、复用与交接的离线桥接合同。"""

import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot.backend import Backend
from beidou_pilot.bot_start import autostart_manager, start_manager
from beidou_pilot.bridge import BridgeClient
from beidou_pilot.control import control
from beidou_pilot.errors import ClientError
from .test_bridge import (
    BridgeFiles,
    bot_controller_script,
    bot_session_script,
    bot_session_scripts,
    write_agent_package,
)


class BotStartContract(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.files = BridgeFiles(Path(temporary.name))
        self.enterContext(patch.dict(os.environ, self.files.environment))
        self.client = BridgeClient(self.files.root)
        self.backend = Backend(self.files.root)

    def test_start_checks_lock_and_character_before_reuse_or_publication(self):
        bot = self.files.root / "image/bot"
        write_agent_package(bot)
        with (
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch.object(BridgeClient, "run_script") as launch,
        ):
            with control(self.backend, "other"), self.assertRaises(ClientError) as error:
                start_manager(self.backend)
            self.assertEqual(error.exception.code, "input_busy")
            self.files.state["character"]["id"] += 1
            for scripts in ([], [bot_controller_script("a" * 32, str(bot))]):
                self.files.state["scripts"] = scripts
                self.files.publish()
                with self.subTest(scripts=scripts), self.assertRaises(ClientError) as error:
                    start_manager(self.backend)
                self.assertEqual(error.exception.code, "character_changed")
                self.assertFalse(error.exception.details["script_submitted"])
            launch.assert_not_called()

    def test_start_does_not_take_over_unclaimed_handoff(self):
        bot = self.files.root / "image/bot"
        write_agent_package(bot)
        mailbox = self.files.root / "bot"
        mailbox.mkdir()
        manager = bot_controller_script("a" * 32, str(bot))
        manager.update(status="completed", control_released=True, reason="script_returned")
        self.files.state["scripts"] = [manager]
        with (
            patch.dict(os.environ, BEIDOU_BOT_ROOT=str(mailbox)),
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch.object(BridgeClient, "run_script", return_value={"status": "completed"}) as launch,
        ):
            for kind in ("agent-operation", "reward", "advance"):
                manager["return_reason"] = kind.split("-")[0] + "_handoff"
                self.files.publish()
                wake = mailbox / f"{kind}.request"
                wake.write_text(manager["id"] + "\n")
                with self.subTest(kind=kind), self.assertRaises(ClientError) as error:
                    start_manager(self.backend)
                self.assertEqual(error.exception.code, "input_busy")
                self.assertEqual(wake.read_text(), manager["id"] + "\n")
                launch.assert_not_called()
            wake.write_text("b" * 32 + "\n")
            start_manager(self.backend)
            launch.assert_called_once()

    def test_autostart_distinguishes_released_handoffs_from_script_exit(self) -> None:
        bot = self.files.root / "image/bot"
        write_agent_package(bot)
        self.enterContext(patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot))
        for reason, released in (
            (None, True),
            ("advance_handoff", False),
            ("advance_handoff", True),
            ("reward_handoff", True),
            ("reward_handoff", False),
        ):
            with (
                self.subTest(reason=reason, released=released),
                patch(
                    "beidou_pilot.bot_start.launch_script",
                    return_value={
                        "status": "completed",
                        "script": {"return_reason": reason, "control_released": released},
                    },
                ),
            ):
                (self.backend.runtime.run_dir / "bot-autostart.attempt").unlink(missing_ok=True)
                if reason and released:
                    result = autostart_manager(self.backend)
                    self.assertEqual(result["handoff"], reason.removesuffix("_handoff"))
                else:
                    with self.assertRaises(ClientError) as raised:
                        autostart_manager(self.backend)
                    self.assertEqual(raised.exception.code, "bot_autostart_not_running")

    def test_start_exposes_snapshot_failure_before_and_after_publication(self):
        bot = self.files.root / "image/bot"
        write_agent_package(bot)
        self.enterContext(patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot))
        self.enterContext(patch("beidou_pilot.bot_start.maintenance_supported", return_value=False))
        # 主控发现、场景准备和锁内检查均在发布之前，第四次快照已经在等待命令回执。
        for index in range(4):
            failure = ClientError("stale_bridge_state", "过期", {"age_seconds": 2})
            with (
                self.subTest(index=index),
                patch.object(BridgeClient, "snapshot", side_effect=[self.files.state] * index + [failure]),
            ):
                with self.assertRaises(ClientError) as raised:
                    start_manager(self.backend)
                error = raised.exception
                self.assertEqual(error.code, "stale_bridge_state")
                self.assertEqual(error.details["age_seconds"], 2)
                self.assertIs(error.details["script_submitted"], index == 3)
                self.assertEqual((self.files.directory / "command.txt").exists(), index == 3)
                if index == 3:
                    self.assertEqual(self.files.command()[6], error.details["script_id"])

    def test_reward_window_wait_is_not_a_missing_executor(self):
        from beidou_pilot.bot_start import _await_agent_sessions

        report = {"status": "waiting", "reason": "window_blocked"}
        controller = {"id": "manager", "status": "running", "return_value": {"rewards": report}}
        with patch.object(self.client, "snapshot", side_effect=AssertionError("不等待被窗口阻止的执行体")):
            result = _await_agent_sessions(self.client, [controller], controller_id="manager")
        self.assertEqual(result, {"agent_sessions": {}, "rewards": report})

    def test_controller_discovery_failure_does_not_allow_start_replay(self):
        bot = self.files.root / "image/bot"
        write_agent_package(bot)
        with (
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch("beidou_pilot.bot_start.maintenance_supported", return_value=False),
            patch("beidou_pilot.bot_start.launch_script", return_value={"status": "running", "script_id": "accepted"}),
            patch(
                "beidou_pilot.bot_start._await_agent_sessions", side_effect=ClientError("stale_bridge_state", "过期")
            ),
        ):
            with self.assertRaises(ClientError) as raised:
                start_manager(self.backend)
            self.assertEqual(raised.exception.details, {"script_submitted": True, "script_id": "accepted"})

    def test_partial_agent_session_discovery_preserves_original_submission(self):
        bot = self.files.root / "image/bot"
        write_agent_package(bot)
        with (
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch("beidou_pilot.bot_start.AGENT_SESSION_WAIT_SECONDS", 0),
            patch(
                "beidou_pilot.bot_start.launch_script", return_value={"status": "running", "script_id": "accepted"}
            ) as launch,
        ):
            with self.assertRaises(ClientError) as raised:
                start_manager(self.backend)
        launch.assert_called_once()
        self.assertEqual(raised.exception.code, "bot_sessions_unconfirmed")
        details = raised.exception.details
        self.assertTrue(details["script_submitted"])
        self.assertEqual(details["script_id"], "accepted")
        self.assertEqual(details["missing"], ["combat", "movement", "scheduler"])

    def test_only_known_unbounded_default_manager_can_handoff(self):
        bot = self.files.root / "image/bot"
        write_agent_package(bot)
        self.files.state["character"].update(
            job=400, attack_profile={"weapon_id": 1472061, "family": "swordOL", "action_set": 7, "move_action": 6}
        )
        self.files.publish()
        with (
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch("beidou_pilot.supply_catalog.prepare", return_value=None) as prepare,
            patch("beidou_pilot.condition_catalog.prepare") as condition,
            patch("beidou_pilot.bot_start.launch_script", return_value={"status": "completed"}) as launch,
        ):
            for env, seconds, enabled in (
                (None, None, False),
                ("unknown", None, False),
                ("live", 5, False),
                ("dev", None, True),
                ("live", None, True),
            ):
                with self.subTest(env=env, seconds=seconds):
                    if env is None:
                        os.environ.pop("BEIDOU_WORKBENCH_ENV", None)
                    else:
                        os.environ["BEIDOU_WORKBENCH_ENV"] = env
                    condition.side_effect = (
                        ClientError("condition_catalog_unavailable", "无技能资料") if seconds else None
                    )
                    start_manager(self.backend, seconds)
                    context = launch.call_args.kwargs["extra_context"]
                    self.assertEqual(context.get("agent_maintenance", False), enabled)
                    if env in ("dev", "live"):
                        self.assertEqual(
                            prepare.call_args.kwargs, {"job": 400, "weapon_id": 1472061, "maintenance": enabled}
                        )
                    if env in (None, "unknown"):
                        prepare.assert_not_called()
                        self.assertNotIn("supply_catalog", context)
                        condition.assert_not_called()
                        self.assertNotIn("condition_catalog", context)
                    elif seconds:
                        self.assertEqual(context["condition_error"], "condition_catalog_unavailable")
                        self.assertNotIn("condition_catalog", context)
                        self.assertIn("supply_catalog", context)
                    else:
                        expected = Path(context["supply_catalog"]).with_name("agent-condition.tsv")
                        self.assertEqual(context["condition_catalog"], str(expected))
                        self.assertEqual(condition.call_args.args[1], expected)

    def test_scheduler_session_is_not_the_manager_that_imports_it(self):
        from beidou_pilot.bot_package import is_agent_executor, is_agent_manager
        from beidou_pilot.bot_start import _agent_session_ids

        root = Path("/opt/beidou-pilot/bot")
        manager = {
            "status": "running",
            "module_root": str(root),
            "id": "manager",
            "modules": [{"name": "lib.agent.manager"}, {"name": "lib.agent.scheduler"}],
        }
        scheduler = dict(manager, id="worker", modules=[{"name": "lib.agent.scheduler"}])
        self.assertTrue(is_agent_manager(manager))
        self.assertFalse(is_agent_executor(manager))
        self.assertTrue(is_agent_executor(scheduler))
        self.assertEqual(_agent_session_ids([manager], root), {})
        self.assertEqual(_agent_session_ids([manager, scheduler], root), {"scheduler": "worker"})

    def test_agent_start_during_revive_only_rereads_stale_state(self):
        from beidou_pilot.bot_start import _await_agent_sessions

        root = Path("/opt/beidou-pilot/bot")
        workers = [
            {"status": "running", "module_root": str(root), "modules": [{"name": name}], "id": name}
            for name in ("lib.agent.scheduler", "lib.combat.executor", "lib.movement.executor")
        ]
        workers.append(bot_controller_script("manager", str(root)))
        with (
            patch.object(
                self.client, "snapshot", side_effect=[ClientError("stale_bridge_state", "换图"), {"scripts": workers}]
            ),
            patch("beidou_pilot.bot_start.time.sleep"),
        ):
            result = _await_agent_sessions(self.client, [], controller_id="manager", package_root=root)
            self.assertEqual(set(result["agent_sessions"]), {"scheduler", "combat", "movement"})
        with (
            patch.object(self.client, "snapshot", side_effect=ClientError("bridge_session_mismatch", "换角色")),
            patch("beidou_pilot.bot_start.time.sleep"),
            self.assertRaises(ClientError) as error,
        ):
            _await_agent_sessions(self.client, [], controller_id="manager", package_root=root)
        self.assertEqual(error.exception.code, "bridge_session_mismatch")

    def test_agent_discovery_checks_controller_even_with_all_workers(self):
        from beidou_pilot.bot_start import _await_agent_sessions

        root = "/opt/beidou-pilot/bot"
        _, workers = bot_session_scripts(root)
        manager = bot_controller_script("manager", root)
        for status in ("failed", "cancelled"):
            failed = dict(manager, status=status, control_released=True, return_reason="reward_handoff")
            with self.subTest(status=status), self.assertRaises(ClientError) as error:
                _await_agent_sessions(self.client, [failed, *workers], controller_id="manager")
            self.assertEqual(error.exception.code, "bot_start_failed")

    def test_bounded_manager_keeps_deadline_for_handoffs(self):
        bot = self.files.root / "image" / "bot"
        write_agent_package(bot)
        with (
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch("beidou_pilot.bot_start.time.time", return_value=1234),
            patch.object(BridgeClient, "snapshot", return_value=self.files.state),
            patch("beidou_pilot.bot_start.launch_script", return_value={"status": "completed"}) as launch,
        ):
            start_manager(self.backend, 10)
            context = launch.call_args.kwargs["extra_context"]
            self.assertEqual(context["bot_deadline_ms"], 1244000)
            self.assertEqual(context["plugin_root"], str(bot))
            self.assertEqual(context["plugin_package_root"], "Z:" + str(bot).replace("/", "\\"))
            start_manager(self.backend)
            self.assertNotIn("bot_deadline_ms", launch.call_args.kwargs["extra_context"])

    def test_default_bot_launches_and_reuses_only_the_agent(self) -> None:
        bot = self.files.root / "image" / "bot"
        write_agent_package(bot)
        root = "Z:" + str(bot).replace("/", "\\")
        controller_id = "c" * 32
        sessions, workers = bot_session_scripts(root)

        def launch(bridge, entry, source, options, **kwargs):
            self.files.state["scripts"] = [bot_controller_script(controller_id, root), *workers]
            self.files.publish()
            return {"status": "running", "script_id": controller_id, "instance_id": "i", "run_id": "r"}

        with (
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch("beidou_pilot.bot_start.launch_script", side_effect=launch) as start,
        ):
            for reused in (False, True):
                result = start_manager(self.backend)
                self.assertEqual(result.get("reused", False), reused)
                self.assertEqual(controller_id, result["script_id"])
                self.assertEqual(sessions, result["agent_sessions"])
        start.assert_called_once()
        self.assertEqual(bot / "agent_main.lua", start.call_args.args[1])
        self.assertEqual(start.call_args.kwargs["extra_context"]["plugin_package_root"], root)

    def test_default_bot_requires_entry_and_executors_before_admission(self) -> None:
        bot = self.files.root / "image" / "bot"
        with (
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch("beidou_pilot.bot_start.launch_script") as launch,
        ):
            for missing in (bot / "agent_main.lua", bot / "agent_scheduler.lua"):
                write_agent_package(bot)
                missing.unlink()
                with self.subTest(missing=missing), self.assertRaises(ClientError) as raised:
                    start_manager(self.backend)
                self.assertEqual(raised.exception.code, "image_bot_package_missing")
                self.assertEqual(raised.exception.details["path"], str(missing))
                self.assertFalse(raised.exception.details["script_submitted"])
        launch.assert_not_called()

    def test_conflicting_or_unreleased_sessions_block_agent_start(self) -> None:
        bot = self.files.root / "image" / "bot"
        write_agent_package(bot)
        root = str(bot)
        manager = bot_controller_script("a" * 32, root)
        unknown = bot_session_script("b" * 32, root, ["lib.unrecognized"])
        with (
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch("beidou_pilot.bot_start.launch_script") as start,
        ):
            for scripts in (
                [unknown],
                [manager, unknown],
                [manager, dict(manager, id="d" * 32)],
                [dict(manager, module_root="/work/scripts")],
                [dict(unknown, status="completed", control_released=False)],
                [bot_session_script("c" * 32, root, ["lib.movement.executor"])],
            ):
                with self.subTest(scripts=scripts):
                    self.files.state["scripts"] = scripts
                    self.files.publish()
                    with self.assertRaises(ClientError) as raised:
                        start_manager(self.backend)
                    self.assertIn(raised.exception.code, ("input_busy", "bot_orphan_sessions"))
            start.assert_not_called()

    def test_automatic_start_is_not_replayed_after_attempt(self) -> None:
        (self.backend.runtime.run_dir / "bot-autostart.attempt").touch()
        bot = self.files.root / "image" / "bot"
        write_agent_package(bot)
        with (
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch("beidou_pilot.bot_start.launch_script") as start,
        ):
            with self.assertRaises(ClientError) as raised:
                autostart_manager(self.backend)
        self.assertEqual("bot_autostart_already_attempted", raised.exception.code)
        start.assert_not_called()

    def test_unknown_owner_or_held_input_prevents_start(self):
        bot = self.files.root / "image/bot"
        write_agent_package(bot)
        with (
            patch("beidou_pilot.bot_start.IMAGE_BOT_ROOT", bot),
            patch("beidou_pilot.bot_start.launch_script") as launch,
        ):
            for changes in (
                {"script": bot_session_script("e" * 32, "/work/scripts", [])},
                {"held_keys": [39]},
                {"command": {"status": "running"}},
            ):
                with self.subTest(changes=changes), patch.dict(self.files.state, changes):
                    self.files.publish()
                    with self.assertRaises(ClientError) as raised:
                        start_manager(self.backend)
                    self.assertEqual(raised.exception.code, "input_busy")
            launch.assert_not_called()
