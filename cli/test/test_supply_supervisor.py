"""游戏内远程补给编排器离线合同。"""

import json
import os
from pathlib import Path
import runpy
import sys
from types import SimpleNamespace
import tempfile
import time
import unittest
from unittest.mock import patch

from beidou_pilot.control_lease import TOKEN_ENV, hold_workflow_lock
from beidou_pilot.supply_supervisor import SupplyRequest, SupplySupervisor, SupplySupervisorError, parse_request


def response(data: dict[str, object]) -> dict[str, object]:
    return {"ok": True, "command": "script", "backend": "beidou", "instance": "default", "data": data}


def request_text(request_id: str, *, run_id: str = "run-1", instance_id: str = "native-1") -> str:
    return (
        f"id={request_id}\nsender=Owner\ncreated_ms={int(time.time() * 1000)}\n"
        f"run_id={run_id}\ninstance_id={instance_id}\n"
    )


class SupplySupervisorContract(unittest.TestCase):
    def test_gui_image_installs_and_monitors_supply_supervisor(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        dockerfile = (repo / "docker/gui/Dockerfile").read_text(encoding="utf-8")
        dockerignore = (repo / ".dockerignore").read_text(encoding="utf-8")
        bootstrap = (repo / "docker/gui/bootstrap.sh").read_text(encoding="utf-8")
        entrypoint = (repo / "docker/gui/entrypoint.sh").read_text(encoding="utf-8")
        self.assertIn("tools/bot_supply.py /opt/beidou-pilot/tools/bot_supply.py", dockerfile)
        self.assertIn("!tools/", dockerignore)
        self.assertIn("!tools/bot_supply.py", dockerignore)
        for name in ("shop_index.py", "shop_selection.py"):
            self.assertIn(f"!tools/{name}", dockerignore)
            self.assertIn(f"tools/{name}", dockerfile)
        self.assertNotIn("!private/", dockerignore)
        self.assertIn("BEIDOU_SUPPLY_ROOT=/work/bot/supply", dockerfile)
        self.assertIn('BEIDOU_SUPPLY_ROOT="$BEIDOU_SUPPLY_ROOT"', entrypoint)
        self.assertIn("python3 -m beidou_pilot.supply_supervisor", bootstrap)
        self.assertIn('kill -0 "$xvfb_pid" "$wm_pid" "$quest_supervisor_pid" "$supply_supervisor_pid"', bootstrap)

    def test_container_supply_adapter_calls_local_cli_and_local_bot_directory(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as temporary:
            client_root = Path(temporary)
            script_dir = repo / "tools"
            with (
                patch.dict(os.environ, {"BOT_SUPPLY_CLIENT_ROOT": str(client_root)}),
                patch.object(sys, "path", [str(script_dir), *sys.path]),
            ):
                module = runpy.run_path(str(script_dir / "bot_supply.py"))
            with patch("subprocess.run", return_value=SimpleNamespace(returncode=0, stdout="{}", stderr="")) as run:
                module["workbench"]("container", "inspect", "character")
            self.assertEqual(module["bot_directory"]("container"), client_root / "bot")
            self.assertEqual(
                run.call_args.args[0],
                ["/usr/local/bin/beidou-pilot", "--json", "inspect", "character"],
            )

    def test_explicit_supply_command_keeps_request_identity_before_idle_guard(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        main = (repo / "bot/legacy/main.lua").read_text(encoding="utf-8")
        state = (repo / "bot/legacy/lib/state.lua").read_text(encoding="utf-8")
        self.assertLess(main.index("if bot.supply_requested then"), main.index("local supply_blocked"))
        self.assertIn("local request_id = bot.supply_requested", main)
        self.assertIn("state.supply_requested = command.id", state)
        self.assertIn("request_id = request_id", main)

    def test_native_chat_publishes_bound_request_and_polls_final_reply(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        source = (repo / "beidou-ijl15/ezorsia/NativeChatReply.cpp").read_text(encoding="utf-8-sig")
        self.assertIn("bool WriteSupplyRequest", source)
        self.assertIn('ReadJsonString(bridge + "\\\\state.json", "instance_id")', source)
        self.assertIn('base + ".processing"', source)
        self.assertIn('base + ".reply"', source)
        self.assertIn('WriteBotCommand("supply", {}, requestId)', source)
        self.assertIn("InterlockedIncrement", source)
        self.assertIn("CREATE_NEW", source)
        command_writer = source[
            source.index("bool WriteBotCommand") : source.index("const MapleControl::Value* Member")
        ]
        self.assertNotIn("MOVEFILE_REPLACE_EXISTING", command_writer)
        self.assertIn('base + ".processing"', source)
        self.assertIn("request_created_ms", source)
        self.assertIn("reply_created_ms", source)
        self.assertIn("ValidateSupplyBinding(pending)", source)
        self.assertIn("void PollSupplyReply()", source)
        self.assertIn("PollSupplyReply();", source)

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        (self.root / "runtime/bridge").mkdir(parents=True)
        (self.root / "state").mkdir()
        (self.root / "bot/supply").mkdir(parents=True)
        (self.root / "bot/queue/done").mkdir(parents=True)
        (self.root / "bot/queue/rejected").mkdir(parents=True)
        (self.root / "runtime/bridge/state.json").write_text(
            json.dumps({"run_id": "run-1", "instance_id": "native-1"}), encoding="utf-8"
        )
        self.cli_calls: list[list[str]] = []
        self.preflight_calls: list[str] = []
        self.cycle_calls: list[str] = []

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def runner(self, arguments: list[str], _timeout: float) -> dict[str, object]:
        self.cli_calls.append(arguments)
        return response(
            {
                "script": {"id": "session-1", "status": "completed", "control_released": True},
                "scripts": [{"id": "session-1", "status": "completed", "control_released": True}],
                "held_keys": [],
            }
        )

    def preflight(self, session_id: str) -> dict[str, object]:
        self.preflight_calls.append(session_id)
        return {"dry_run": True}

    def cycle(self, session_id: str) -> dict[str, object]:
        self.cycle_calls.append(session_id)
        return {"status": "resume_requested"}

    def supervisor(self, cycle=None) -> SupplySupervisor:
        supervisor = SupplySupervisor(
            self.root,
            runner=self.runner,
            preflight_runner=self.preflight,
            cycle_runner=cycle or self.cycle,
            supply_root=self.root / "bot/supply",
            sleep=lambda _: None,
        )
        self.addCleanup(supervisor.lock_file.close)
        return supervisor

    def quick_handoff(self, kind, **target):
        session = "c" * 32
        path = self.root / f"bot/{kind}.request"
        action = {
            "session": session,
            "character_id": 7,
            "map_id": 104000000,
            "scene_generation": 4,
            "before": 100,
            **target,
            "done": True,
            "created_ms": 99000,
            "deadline_ms": 107000,
        }
        controller = {
            "id": session,
            "status": "completed",
            "reason": "script_returned",
            "control_released": True,
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.agent.manager"}],
            "return_reason": f"{kind}_handoff",
            "return_value": action,
        }
        state = {
            "instance_id": "native-1",
            "run_id": "run-1",
            "ready": True,
            "map_id": 104000000,
            "scene_generation": 4,
            "character": {"id": 7, "job": 100},
            "command": {"status": "completed", "reason": "script_returned"},
            "script": controller,
            "scripts": [controller],
            "held_keys": [],
        }
        return path, session, state, controller, action

    def test_advance_requires_a_released_bundled_manager_and_resumes_once(self) -> None:
        path, session, state, controller, action = self.quick_handoff("advance", job=110)
        writes = []

        def run(args, timeout):
            if args in (["bridge", "status"], ["script", "status"]):
                return response(state)
            self.assertTrue(os.environ[TOKEN_ENV])
            writes.append(args)
            if args[0] == "quick":
                return response(
                    {
                        "request_id": session,
                        "character_id": 7,
                        "before": 100,
                        "target": 110,
                        "after": 110,
                        "status": "changed",
                    }
                )
            self.assertEqual(json.loads(os.environ["BEIDOU_ADVANCE_RESUME"])["status"], "changed")
            return response({"status": "running"})

        supervisor = self.supervisor()
        supervisor.runner = run
        supervisor.now_ms = lambda: 100000
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            for obj, key, bad in (
                (controller, "control_released", False),
                (controller, "module_root", "/work/scripts"),
                (controller, "return_reason", "cancelled"),
                (action, "created_ms", 1),
                (action, "character_id", 19),
                (action, "scene_generation", 3),
                (action, "before", 200),
                (state, "command", {"status": "completed", "reason": "stopped"}),
                (state, "held_keys", ["left"]),
            ):
                path.write_text(session + "\n")
                with self.subTest(key=key), patch.dict(obj, {key: bad}), self.assertRaises(SupplySupervisorError):
                    supervisor._poll_quick("advance")
            self.assertFalse(writes)
            path.write_text(session + "\n")
            with patch.dict(controller, {"status": "running"}):
                self.assertFalse(supervisor._poll_quick("advance"))
                self.assertTrue(path.exists())
            with hold_workflow_lock(supervisor.workflow_lock_path), self.assertRaises(SupplySupervisorError):
                supervisor._poll_quick("advance")
            self.assertTrue(path.exists())
            self.assertFalse(writes)
            self.assertTrue(supervisor.poll_once())
            self.assertFalse(supervisor._poll_quick("advance"))
            self.assertNotIn("BEIDOU_ADVANCE_RESUME", os.environ)
        self.assertEqual(
            writes,
            [["quick", "advance", "--job", "110", "--request-id", session], ["script", "start", "--seconds", "7.0"]],
        )
        self.assertFalse(supervisor.control_lease_path.exists())

    def test_reward_uses_only_a_released_manager_and_one_exact_tier(self):
        path, session, state, controller, action = self.quick_handoff("reward", reward="daily")
        supervisor = self.supervisor()
        supervisor.now_ms = lambda: 100000
        writes, resumes = [], []
        receipt = {"request_id": session, "character_id": 7, "reward": "daily", "status": "claimed"}

        def run(args, timeout):
            if args in (["bridge", "status"], ["script", "status"]):
                return response(state)
            self.assertTrue(os.environ[TOKEN_ENV])
            if args[0] == "quick":
                writes.append(args)
                if receipt.get("status") == "timeout":
                    raise SupplySupervisorError("客户端命令结果未知。", uncertain=True)
                return response(receipt)
            self.assertEqual(args, ["script", "start", "--seconds", "7.0"])
            resumes.append(json.loads(os.environ["BEIDOU_REWARD_RESUME"]))
            return response({"status": "running"})

        supervisor.runner = run
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            for obj, bad in (
                (controller, {"return_reason": "advance_handoff"}),
                (state, {"held_keys": ["left"]}),
                (action, {"character_id": 8}),
                (action, {"reward": "newbie"}),
                (action, {"tier": 10}),
                (action, {"reward": "online"}),
                (action, {"reward": "online", "tier": 11}),
            ):
                path.write_text(session + "\n")
                with patch.dict(obj, bad), self.assertRaises(SupplySupervisorError):
                    supervisor._poll_quick("reward")
            self.assertFalse(writes)
            path.write_text(session + "\n")
            self.assertTrue(supervisor.poll_once())
            self.assertEqual(writes, [["quick", "claim", "daily", "--request-id", session]])
            self.assertEqual(resumes[-1]["status"], "claimed")
            action.update(reward="online", tier=60)
            receipt.update(reward="online", tier=60, online_minutes=63, claimed_tiers=[10, 60], close_attempts=2)
            # 主控之后接纳的短脚本结束了，顶层 script 仍是它；它不是交接发起者。
            probe = {"id": "d" * 32, "status": "completed", "control_released": True, "reason": "script_returned"}
            state.update(script=probe, scripts=[controller, probe])
            with patch.dict(state, {"scripts": [controller, {**controller, "id": "f" * 32}]}):
                path.write_text(session + "\n")
                with self.assertRaises(SupplySupervisorError):
                    supervisor._poll_quick("reward")
            path.write_text(session + "\n")
            self.assertTrue(supervisor.poll_once())
            self.assertEqual(writes[-1], ["quick", "claim", "online", "--request-id", session, "--tier", "60"])
            self.assertEqual(resumes[-1]["claimed_tiers"], [10, 60])
            self.assertEqual(resumes[-1]["online_minutes"], 63)
            self.assertEqual(resumes[-1]["close_attempts"], 2)
            for changes in ({"tier": 30}, {"character_id": 8}, {"status": "duplicate"}, {"status": "timeout"}):
                path.write_text(session + "\n")
                with patch.dict(receipt, changes):
                    self.assertTrue(supervisor.poll_once())
                    self.assertEqual(resumes[-1]["status"], "unknown")
                    self.assertFalse(path.exists())
                    self.assertFalse(supervisor._poll_quick("reward"))
                    self.assertNotIn("BEIDOU_REWARD_RESUME", os.environ)
        self.assertEqual(len(writes), 6)
        self.assertFalse(supervisor.control_lease_path.exists())

    def reward_case(self, supervisor, *, starts=(), samples=(), receipt=None):
        path, session, state, _, _ = self.quick_handoff("reward", reward="online", tier=240)
        path.write_text(session + "\n")
        state["command"]["id"] = "original"
        case = SimpleNamespace(session=session, claims=0, starts=[], checks=0, now=100000)
        supervisor.now_ms = lambda: case.now
        supervisor.sleep = lambda seconds: setattr(case, "now", case.now + round(seconds * 1000))
        outcomes, rechecks = iter(starts), iter(samples)

        def run(args, timeout):
            if args in (["script", "status"], ["bridge", "status"]):
                if case.claims or case.starts:
                    case.checks += 1
                    sample = next(rechecks, None)
                    if sample is not None:
                        return sample(state)
                return response(state)
            self.assertFalse(path.exists())
            self.assertEqual(json.loads(supervisor.control_lease_path.read_text())["token"], os.environ[TOKEN_ENV])
            if args[0] == "quick":
                self.assertEqual(args, ["quick", "claim", "online", "--request-id", session, "--tier", "240"])
                case.claims += 1
                return response(
                    {
                        "request_id": session,
                        "character_id": 7,
                        "reward": "online",
                        "tier": 240,
                        "status": "claimed",
                        "close_attempts": 2,
                    }
                    | (receipt or {})
                )
            self.assertEqual(args[:2], ["script", "start"])
            case.starts.append((args, json.loads(os.environ["BEIDOU_REWARD_RESUME"])))
            result = next(outcomes, response({"status": "running"}))
            if isinstance(result, Exception):
                raise result
            return result

        supervisor.runner = run
        return case

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_reward_rechecks_before_each_unsubmitted_retry_without_reclaiming(self):
        supervisor = self.supervisor()
        stale = {"ok": False, "error": {"code": "stale_bridge_state"}}
        failed = {"ok": False, "error": {"code": "stale_bridge_state", "details": {"script_submitted": False}}}
        case = self.reward_case(
            supervisor,
            starts=[failed],
            samples=[lambda _: stale, lambda s: response(s | {"ready": False, "map_id": None, "character": None})],
        )
        self.assertTrue(supervisor._poll_quick("reward"))
        self.assertEqual((case.claims, case.checks, len(case.starts)), (1, 4, 2))
        self.assertEqual([args[-1] for args, _ in case.starts], ["6.7", "6.55"])
        self.assertEqual(case.starts[0][1], case.starts[1][1])
        self.assertEqual(case.starts[1][1]["close_attempts"], 2)
        self.assertFalse(supervisor._poll_quick("reward"))
        self.assertNotIn("BEIDOU_REWARD_RESUME", os.environ)
        self.assertFalse(supervisor.control_lease_path.exists())

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_reward_stop_is_consumed_only_for_the_same_handoff(self):
        supervisor = self.supervisor()
        stop = supervisor.bot_root / "reward.stop"
        for matched in (False, True):
            case = self.reward_case(supervisor)
            stop.write_text((case.session if matched else "f" * 32) + "\n")
            self.assertTrue(supervisor._poll_quick("reward"))
            self.assertEqual(stop.exists(), not matched)
            self.assertEqual((case.claims, len(case.starts)), (0 if matched else 1, 1))
            if matched:
                self.assertEqual(
                    case.starts[0][1],
                    {"session": case.session, "reason": "cancelled", "status": "rejected", "reward_submitted": False},
                )

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_reward_never_replays_ambiguous_or_published_starts(self):
        supervisor = self.supervisor()
        for code, details, marker in (
            ("stale_bridge_state", {"script_submitted": True}, "true"),
            ("stale_bridge_state", {}, "unknown"),
            ("bridge_timeout", {"script_id": "a" * 32}, "unknown"),
            ("input_busy", {"script_submitted": False}, "false"),
        ):
            with self.subTest(code=code, details=details):
                case = self.reward_case(supervisor, starts=[{"ok": False, "error": {"code": code, "details": details}}])
                with self.assertRaisesRegex(
                    SupplySupervisorError,
                    f"stage=reward.start code={code} script_submitted={marker} reward_status=claimed reward_submitted=true",
                ):
                    supervisor._poll_quick("reward")
                self.assertEqual((case.claims, len(case.starts)), (1, 1))
                self.assertFalse(supervisor._poll_quick("reward"))
                self.assertFalse(supervisor.control_lease_path.exists())
                self.assertNotIn("BEIDOU_REWARD_RESUME", os.environ)
        case = self.reward_case(supervisor, starts=[SupplySupervisorError("timeout", uncertain=True)])
        with self.assertRaisesRegex(SupplySupervisorError, "stage=reward.start code=command_unconfirmed"):
            supervisor._poll_quick("reward")
        self.assertEqual((case.claims, len(case.starts)), (1, 1))

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_reward_start_failure_keeps_the_original_reward_submission_evidence(self):
        supervisor = self.supervisor()
        for receipt, marker in (
            ({"status": "rejected", "reason": "dialog_changed", "reward_submitted": False}, "false"),
            ({"status": "unknown", "reason": "reward_receipt_unconfirmed"}, "unknown"),
        ):
            with self.subTest(receipt=receipt):
                case = self.reward_case(
                    supervisor, starts=[{"ok": False, "error": {"code": "bridge_timeout"}}], receipt=receipt
                )
                with self.assertRaisesRegex(
                    SupplySupervisorError, f"reward_status={receipt['status']} reward_submitted={marker}"
                ):
                    supervisor._poll_quick("reward")
                self.assertEqual((case.claims, len(case.starts)), (1, 1))

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_reward_rechecks_scene_controller_lease_and_deadline_after_claim(self):
        supervisor = self.supervisor()
        failed = {"ok": False, "error": {"code": "bridge_not_ready", "details": {"script_submitted": False}}}
        for changes in (
            {"run_id": "another"},
            {"instance_id": "another"},
            {"scene_generation": 5},
            {"map_id": 42},
            {"character": {"id": 8, "job": 100}},
            {"character": {"id": 7, "job": 110}},
            {"command": {"id": "other", "status": "completed", "reason": "script_returned"}},
            {"held_keys": [37]},
            {"scripts": []},
        ):
            with self.subTest(changes=changes):
                case = self.reward_case(supervisor, starts=[failed], samples=[None, lambda s: response(s | changes)])
                with self.assertRaisesRegex(SupplySupervisorError, "stage=reward.recheck code=handoff_changed"):
                    supervisor._poll_quick("reward")
                self.assertEqual((case.claims, len(case.starts)), (1, 1))

        def taken_over(state):
            new = {**state["scripts"][0], "id": "e" * 32}
            return response(state | {"scripts": [*state["scripts"], new]})

        case = self.reward_case(supervisor, samples=[taken_over])
        with self.assertRaisesRegex(SupplySupervisorError, "handoff_changed"):
            supervisor._poll_quick("reward")
        self.assertEqual((case.claims, len(case.starts)), (1, 0))
        case = self.reward_case(supervisor, starts=[failed] * 5)
        with self.assertRaisesRegex(SupplySupervisorError, "reward.start code=bridge_not_ready"):
            supervisor._poll_quick("reward")
        self.assertEqual((case.claims, len(case.starts)), (1, 3))
        case = self.reward_case(supervisor, starts=[failed])
        case.now = 106999
        self.assertTrue(supervisor._poll_quick("reward"))
        self.assertEqual((case.claims, len(case.starts)), (1, 1))

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_reward_stale_budget_and_lost_lease_prevent_submission(self):
        supervisor = self.supervisor()
        stale = {"ok": False, "error": {"code": "stale_bridge_state"}}
        case = self.reward_case(supervisor, samples=[lambda _: stale] * 5)
        with self.assertRaisesRegex(
            SupplySupervisorError, "stage=reward.recheck code=stale_bridge_state script_submitted=false"
        ):
            supervisor._poll_quick("reward")
        self.assertEqual((case.claims, case.checks, len(case.starts)), (1, 5, 0))

        def replace_lease(state):
            supervisor.control_lease_path.write_text(json.dumps({"token": "other"}))
            return response(state)

        case = self.reward_case(supervisor, samples=[replace_lease])
        with self.assertRaisesRegex(SupplySupervisorError, "stage=reward.recheck code=lease_changed"):
            supervisor._poll_quick("reward")
        self.assertEqual((case.claims, len(case.starts)), (1, 0))
        self.assertEqual(json.loads(supervisor.control_lease_path.read_text()), {"token": "other"})

    def test_scoped_supply_reuses_controller_and_freezes_only_unknown_handoff(self) -> None:
        controller, survival = "c" * 32, "d" * 32
        marker = self.root / "bot/workflow-input.conf"
        snapshot = self.root / "bot/state.json"
        handoff = controller + "-42"
        seen: list[str] = []
        fail = False

        def status(args, timeout):
            scoped = marker.exists()
            token = os.environ[TOKEN_ENV] if scoped else None
            lead = {"id": controller, "status": "running", "control_released": True}
            return response(
                {
                    "instance_id": "native-1",
                    "run_id": "run-1",
                    "script": lead,
                    "held_keys": [],
                    "scripts": [lead, {"id": survival, "status": "running", "control_released": True}],
                    "observers": [
                        {
                            "id": "resident-primary-goal",
                            "status": "running",
                            "return_value": {
                                "kind": "supply",
                                "controller_session_id": controller,
                                "executor_session_id": controller,
                                "scene_generation": 17,
                                "character_id": 7,
                                "status": "ready",
                                "request_id": token,
                                "workflow_members": {"controller": controller, "survival": survival},
                            },
                        }
                    ],
                }
            )

        def cycle(session_id):
            self.assertEqual(session_id, controller)
            self.assertTrue(marker.exists())
            self.assertEqual(os.environ["BEIDOU_SCOPED_SUPPLY"], "1")
            seen.append(os.environ["BEIDOU_SCOPED_SUPPLY_HANDOFF_ID"])
            if fail:
                raise SupplySupervisorError("未确认交易", uncertain=True)
            return {"status": "resume_requested"}

        def arrived(current):
            snapshot.write_text(
                json.dumps(
                    {
                        "session_id": controller,
                        "mode": "supply_hold",
                        "scene_generation": 17,
                        "map_id": 100000000,
                        "supply_retreat": {"status": "arrived", "handoff_id": current},
                    }
                ),
                encoding="utf-8",
            )
            return {
                "handoff_mode": "scoped",
                "handoff_id": current,
                "character_id": 7,
                "scene_generation": 17,
                "goal": 100000000,
            }

        supervisor = SupplySupervisor(self.root, runner=status, consume_slots=False, sleep=lambda _: None)
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            request = SupplyRequest("first", "Owner", 1, "run-1", "native-1", 7)
            arrival = arrived(handoff)
            with supervisor._workflow_control(request, controller, arrival):
                cycle(controller)
            self.assertFalse(marker.exists())
            self.assertFalse(supervisor.control_lease_path.exists())
            fail = True
            successor = SupplyRequest("second", "Owner", 2, "run-1", "native-1", 7)
            newer = arrived(controller + "-43")
            with self.assertRaisesRegex(SupplySupervisorError, "到达交接发生变化"):
                with supervisor._workflow_control(successor, controller, arrival):
                    self.fail("old arrival cannot be reused by the same controller")
            with self.assertRaisesRegex(SupplySupervisorError, "未确认交易"):
                with supervisor._workflow_control(successor, controller, newer):
                    cycle(controller)
            self.assertTrue(marker.exists())
            self.assertTrue(supervisor.control_lease_path.exists())
            with self.assertRaisesRegex(SupplySupervisorError, "已有控制租约"):
                with supervisor._workflow_control(successor, controller, newer):
                    self.fail("unconfirmed transaction must be retained")
        self.assertEqual([controller + "-42", controller + "-43"], seen)

    def test_resident_arrival_is_dispatched_once_without_a_manual_slot(self) -> None:
        controller, handoff = "c" * 32, "c" * 32 + "-71"
        retreat = {"status": "arrived", "trigger": "low", "handoff_id": handoff, "resume_kind": "hunt"}
        state = {
            "supply_retreat": retreat,
            "session_id": controller,
            "mode": "supply_hold",
            "map_id": 1,
            "scene_generation": 17,
        }
        (self.root / "bot/state.json").write_text(json.dumps(state), encoding="utf-8")
        arrival = {
            "version": 2,
            "automatic": True,
            "result": "arrived",
            "handoff_mode": "scoped",
            "session_id": controller,
            "handoff_id": handoff,
            "reason": "low",
            "resume_kind": "hunt",
            "goal": 1,
            "character_id": 7,
            "scene_generation": 17,
        }
        events_path = self.root / "bot/events.jsonl"
        created = int(time.time() * 1000)

        def event(kind, data):
            events_path.write_text(json.dumps({"type": kind, "ts_ms": created, "data": data}) + "\n", encoding="utf-8")

        def status(args, _timeout):
            self.assertEqual(["script", "status", "--session", controller], args)
            return response(
                {
                    "instance_id": "native-1",
                    "run_id": "run-1",
                    "held_keys": [],
                    "script": {"status": "running", "id": controller, "control_released": True},
                }
            )

        supervisor = SupplySupervisor(self.root, runner=status, consume_slots=False)

        def processed(slot, processing, request, *, arrived_session, expected_handoff):
            self.assertIsNone(slot)
            self.assertIsNone(processing)
            self.assertEqual(controller, arrived_session)
            self.assertEqual(handoff, expected_handoff)
            self.assertEqual("auto-" + handoff, request.request_id)
            supervisor._write_fence(request, "unknown", "interrupted", "no replay")

        with (
            patch.dict(os.environ, {"RUN_ID": "run-1"}),
            patch.object(supervisor, "_process", side_effect=processed) as run,
        ):
            event("supply/low", arrival)
            self.assertFalse(supervisor.poll_once(), "low observation alone cannot start a transaction")
            event("supply/retreat", {**arrival, "handoff_id": controller + "-70"})
            self.assertFalse(supervisor.poll_once(), "old arrival cannot use the current controller")
            event("supply/retreat", arrival)
            self.assertTrue(supervisor.poll_once())
            self.assertFalse(supervisor.poll_once(), "the same parked goal must not dispatch twice")
            restarted = SupplySupervisor(self.root, runner=status, consume_slots=False)
            with patch.object(restarted, "_process") as replay:
                self.assertFalse(restarted.poll_once(), "the durable unknown receipt survives restart")
                replay.assert_not_called()
            run.assert_called_once()

    def write_events(self, request_id: str, *, result: str = "retreat") -> None:
        events = [
            {
                "type": "supply/command",
                "data": {"request_id": request_id, "session_id": "session-1", "result": result},
            }
        ]
        if result == "retreat":
            events.append(
                {
                    "type": "supply/retreat",
                    "data": {
                        "request_id": request_id,
                        "session_id": "session-1",
                        "result": "arrived",
                        "map_id": 1,
                        "goal": 1,
                    },
                }
            )
        (self.root / "bot/events.jsonl").write_text(
            "".join(json.dumps(event) + "\n" for event in events), encoding="utf-8"
        )

    def test_request_retreat_exclusive_cycle_and_reply_are_single_consume(self) -> None:
        request_id = "supply_1_1"
        (self.root / "bot/supply/slot1.request").write_text(request_text(request_id), encoding="utf-8")
        self.write_events(request_id)
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            supervisor = self.supervisor()
            self.assertTrue(supervisor.poll_once())
        self.assertEqual(self.cycle_calls, ["session-1"])
        self.assertTrue((self.root / "bot/supply/slot1.processing").exists())
        replies = (self.root / "bot/supply/slot1.reply").read_text(encoding="utf-8")
        self.assertIn("request_created_ms=", replies)
        self.assertIn("reply_created_ms=", replies)
        self.assertIn(f"request_id={request_id}", replies)
        self.assertIn("message=补给完成，已请求恢复打猎。", replies)
        fences = list((self.root / "bot/supply/fences").glob("*.json"))
        self.assertEqual(len(fences), 1)
        self.assertEqual(json.loads(fences[0].read_text(encoding="utf-8"))["status"], "completed")
        self.assertFalse((self.root / "state/maple-input.lease").exists())
        (self.root / "bot/supply/slot1.reply").unlink()
        (self.root / "bot/supply/slot1.processing").unlink()
        (self.root / "bot/supply/slot1.request").write_text(request_text(request_id), encoding="utf-8")
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            self.assertTrue(supervisor.poll_once())
        self.assertEqual(self.cycle_calls, ["session-1"], "completed requests must only replay the durable reply")

    def test_already_full_never_dispatches_cycle(self) -> None:
        request_id = "supply_2_1"
        (self.root / "bot/supply/slot2.request").write_text(request_text(request_id), encoding="utf-8")
        self.write_events(request_id, result="already_full")
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            self.assertTrue(self.supervisor().poll_once())
        self.assertEqual(self.cycle_calls, [])
        self.assertIn("无需购买", (self.root / "bot/supply/slot2.reply").read_text(encoding="utf-8"))

    def test_interrupted_processing_becomes_unknown_without_replay(self) -> None:
        request_id = "supply_3_1"
        processing = self.root / "bot/supply/slot3.processing"
        processing.write_text(request_text(request_id), encoding="utf-8")
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            self.assertTrue(self.supervisor().poll_once())
        self.assertEqual(self.cycle_calls, [])
        self.assertIn("结果未知", (self.root / "bot/supply/slot3.reply").read_text(encoding="utf-8"))
        fence = json.loads(next((self.root / "bot/supply/fences").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(fence["status"], "unknown")

    def test_stale_run_and_instance_are_rejected_before_actions(self) -> None:
        (self.root / "bot/supply/slot4.request").write_text(
            request_text("supply_4_1", run_id="old-run"), encoding="utf-8"
        )
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            supervisor = self.supervisor()
            self.assertTrue(supervisor.poll_once())
        self.assertEqual(self.cli_calls, [])
        self.assertEqual(self.cycle_calls, [])
        (self.root / "bot/supply/slot5.request").write_text(
            request_text("supply_5_1", instance_id="old-instance"), encoding="utf-8"
        )
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            self.assertTrue(supervisor.poll_once())
        self.assertEqual(self.cli_calls, [])
        self.assertEqual(self.cycle_calls, [])

    def test_unknown_cycle_retains_lease_and_never_replays(self) -> None:
        request_id = "supply_6_1"
        (self.root / "bot/supply/slot6.request").write_text(request_text(request_id), encoding="utf-8")
        self.write_events(request_id)

        def uncertain(_session_id: str) -> dict[str, object]:
            self.cycle_calls.append("session-1")
            raise SupplySupervisorError("shop result unknown", uncertain=True, retain_lease=True)

        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            supervisor = self.supervisor(uncertain)
            self.assertTrue(supervisor.poll_once())
        self.assertEqual(self.cycle_calls, ["session-1"])
        self.assertTrue((self.root / "state/maple-input.lease").exists())
        fence = json.loads(next((self.root / "bot/supply/fences").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(fence["status"], "unknown")
        (self.root / "bot/supply/slot6.reply").unlink()
        (self.root / "bot/supply/slot6.processing").unlink()
        (self.root / "bot/supply/slot6.request").write_text(request_text(request_id), encoding="utf-8")
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            self.assertTrue(supervisor.poll_once())
        self.assertEqual(self.cycle_calls, ["session-1"])

    def test_all_scripts_must_be_terminal_and_released(self) -> None:
        report = {
            "script": {"id": "session-1", "status": "completed", "control_released": True},
            "scripts": [
                {"id": "session-1", "status": "completed", "control_released": True},
                {"id": "other", "status": "cancelled", "control_released": False},
            ],
            "held_keys": [],
        }
        self.assertFalse(SupplySupervisor._released(report, "session-1"))
        report["scripts"][1]["control_released"] = True
        report["scripts"][1]["status"] = "rejected"
        self.assertTrue(SupplySupervisor._released(report, "session-1"))

    def test_preflight_failure_never_creates_control_lease(self) -> None:
        request_id = "supply_preflight_1"
        (self.root / "bot/supply/slot7.request").write_text(request_text(request_id), encoding="utf-8")
        self.write_events(request_id)

        def failed_preflight(_session_id: str) -> dict[str, object]:
            raise SupplySupervisorError("missing config")

        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            supervisor = SupplySupervisor(
                self.root,
                runner=self.runner,
                preflight_runner=failed_preflight,
                cycle_runner=self.cycle,
                supply_root=self.root / "bot/supply",
                sleep=lambda _: None,
            )
            self.addCleanup(supervisor.lock_file.close)
            self.assertTrue(supervisor.poll_once())
        self.assertEqual(self.cycle_calls, [])
        self.assertFalse((self.root / "state/maple-input.lease").exists())
        self.assertIn("missing config", (self.root / "bot/supply/slot7.reply").read_text(encoding="utf-8"))

    def test_long_cycle_only_revalidates_identity_not_request_ttl(self) -> None:
        request_id = "supply_long_1"
        (self.root / "bot/supply/slot8.request").write_text(request_text(request_id), encoding="utf-8")
        self.write_events(request_id)
        clock = [int(time.time() * 1000)]

        def long_cycle(session_id: str) -> dict[str, object]:
            self.cycle_calls.append(session_id)
            clock[0] += 60 * 60 * 1000
            return {"status": "resume_requested"}

        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            supervisor = SupplySupervisor(
                self.root,
                runner=self.runner,
                preflight_runner=self.preflight,
                cycle_runner=long_cycle,
                supply_root=self.root / "bot/supply",
                sleep=lambda _: None,
                now_ms=lambda: clock[0],
            )
            self.addCleanup(supervisor.lock_file.close)
            self.assertTrue(supervisor.poll_once())
        self.assertEqual(self.cycle_calls, ["session-1"])
        self.assertIn("补给完成", (self.root / "bot/supply/slot8.reply").read_text(encoding="utf-8"))

    def test_completed_supply_lease_is_recovered_but_unknown_is_preserved(self) -> None:
        request = request_text("supply_recover_1")
        request_path = self.root / "bot/supply/slot1.processing"
        request_path.write_text(request, encoding="utf-8")
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            first = self.supervisor()
            parsed = parse_request(request_path)
            first._write_fence(parsed, "completed", "cycle:resume_requested", "done", "session-1")
            (self.root / "state/maple-input.lease").write_text(
                json.dumps(
                    {
                        "token": "old",
                        "owner": "supply",
                        "run_id": "run-1",
                        "instance_id": "native-1",
                        "request_id": parsed.request_id,
                        "sender": parsed.sender,
                        "request_created_ms": parsed.created_ms,
                        "session_id": "session-1",
                        "pid": 1,
                        "created_ms": parsed.created_ms,
                    }
                ),
                encoding="utf-8",
            )
            first.lock_file.close()
            recovered = self.supervisor()
            self.assertFalse((self.root / "state/maple-input.lease").exists())
            recovered.lock_file.close()
            first._write_fence(parsed, "unknown", "stopped", "unknown", "session-1")
            (self.root / "state/maple-input.lease").write_text(
                json.dumps(
                    {
                        "token": "unknown",
                        "owner": "supply",
                        "run_id": "run-1",
                        "instance_id": "native-1",
                        "request_id": parsed.request_id,
                        "sender": parsed.sender,
                        "request_created_ms": parsed.created_ms,
                        "session_id": "session-1",
                        "pid": 1,
                        "created_ms": parsed.created_ms,
                    }
                ),
                encoding="utf-8",
            )
            preserved = self.supervisor()
            self.assertTrue((self.root / "state/maple-input.lease").exists())
            preserved.lock_file.close()

    def test_second_supply_supervisor_is_rejected(self) -> None:
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            first = self.supervisor()
            with self.assertRaisesRegex(SupplySupervisorError, "已有补给编排器"):
                self.supervisor()
        self.assertFalse(first.lock_file.closed)


if __name__ == "__main__":
    unittest.main()
