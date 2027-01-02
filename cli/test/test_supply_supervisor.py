"""主控交接、补给终态和聊天回执的离线合同。"""

import json
import os
from pathlib import Path
from types import SimpleNamespace
import tempfile
import time
import unittest
from unittest.mock import patch

from beidou_pilot.errors import ClientError
from beidou_pilot.control_lease import TOKEN_ENV, hold_workflow_lock
from beidou_pilot.supply_supervisor import SupplyRequest, SupplySupervisor, SupplySupervisorError, parse_request


def response(data: dict[str, object]) -> dict[str, object]:
    return {"ok": True, "command": "script", "backend": "beidou", "instance": "default", "data": data}


def stale_snapshot(_):
    raise ClientError("stale_bridge_state", "过期")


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
        self.assertIn("!tools/", dockerignore)
        for name in ("shop_index.py", "shop_selection.py"):
            self.assertIn(f"!tools/{name}", dockerignore)
            self.assertIn(f"tools/{name}", dockerfile)
        self.assertNotIn("!private/", dockerignore)
        self.assertIn("BEIDOU_SUPPLY_ROOT=/work/bot/supply", dockerfile)
        self.assertIn('BEIDOU_SUPPLY_ROOT="$BEIDOU_SUPPLY_ROOT"', entrypoint)
        self.assertIn("python3 -m beidou_pilot.supply_supervisor", bootstrap)
        self.assertIn('kill -0 "$supply_supervisor_pid"\n', bootstrap)

    def test_native_chat_binds_final_reply_to_the_processing_request(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        source = (repo / "beidou-ijl15/ezorsia/NativeChatReply.cpp").read_text(encoding="utf-8-sig")
        self.assertIn('ReadJsonString(bridge + "\\\\state.json", "instance_id")', source)
        self.assertIn('base + ".processing"', source)
        self.assertIn('base + ".reply"', source)
        self.assertIn('reply["request_id"] == pending.requestId', source)
        self.assertIn('reply["sender"] == pending.senderUtf8', source)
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
        runtime = self.enterContext(patch("beidou_pilot.backend.load_runtime")).return_value
        runtime.run_id, runtime.character_id = "run-1", 7
        self.snapshot = self.enterContext(patch("beidou_pilot.bridge.BridgeClient.snapshot"))

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def runner(self, arguments: list[str], _timeout: float) -> dict[str, object]:
        self.cli_calls.append(arguments)
        raise AssertionError(arguments)

    def supervisor(self) -> SupplySupervisor:
        supervisor = SupplySupervisor(
            self.root,
            runner=self.runner,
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
        self.snapshot.return_value = state
        self.snapshot.side_effect = None
        return path, session, state, controller, action

    def test_advance_requires_a_released_bundled_manager_and_resumes_once(self) -> None:
        path, session, state, controller, action = self.quick_handoff("advance", job=110)
        writes = []

        def run(args, timeout):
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

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_advance_timeout_only_starts_idle_after_rechecking_job_and_release(self):
        path, session, state, _, action = self.quick_handoff("advance", job=110)
        del action["deadline_ms"]
        path.write_text(session + "\n")
        supervisor = self.supervisor()
        supervisor.now_ms = lambda: 100000

        def run(args, timeout):
            self.cli_calls.append(args[0])
            if args[0] == "quick":
                state["ready"] = False
                raise SupplySupervisorError("timeout", uncertain=True)
            self.assertEqual(os.environ["BEIDOU_HANDOFF_IDLE"], "resident")
            self.assertNotIn("BEIDOU_ADVANCE_RESUME", os.environ)
            return response({"status": "running"})

        supervisor.runner = run
        supervisor.poll_once()
        self.assertFalse(path.exists())
        self.assertFalse(supervisor.poll_once())
        self.assertEqual(self.cli_calls, ["quick"])
        state["ready"] = True
        state["held_keys"] = [38]
        self.assertFalse(supervisor.poll_once())
        state["held_keys"] = []
        del state["character"]["job"]
        self.assertFalse(supervisor.poll_once())
        state["character"]["job"] = 110
        pending = self.root / "runtime/bridge/script-center-action.txt"
        pending.touch()
        self.assertFalse(supervisor.poll_once())
        pending.unlink()
        self.assertTrue(supervisor.poll_once())
        self.assertFalse(supervisor.poll_once())
        self.assertEqual(self.cli_calls, ["quick", "script"])
        self.assertFalse((self.root / "bot/advance.rejected").exists())
        self.assertFalse(supervisor.control_lease_path.exists())

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_advance_missing_receipt_does_not_take_over_different_job_or_manager(self):
        supervisor = self.supervisor()
        supervisor.now_ms = lambda: 100000
        for change in ("job", "manager", "character", "instance_id"):
            path, session, state, controller, action = self.quick_handoff("advance", job=110)
            del action["deadline_ms"]
            path.write_text(session + "\n")

            def run(args, timeout):
                self.cli_calls.append(args[0])
                return response({})

            supervisor.runner = run
            supervisor.poll_once()
            if change == "job":
                state["character"]["job"] = 120
            elif change == "manager":
                state["scripts"].append(dict(controller, id="d" * 32))
            elif change == "character":
                state["character"]["id"] = 8
            else:
                state["instance_id"] = "new"
            with self.subTest(change=change):
                self.assertFalse(supervisor.poll_once())
                self.assertIsNone(supervisor.pending_idle)
        self.assertEqual(self.cli_calls, ["quick"] * 4)

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_advance_missing_frame_before_binding_only_recovers_idle(self):
        path, session, _, _, action = self.quick_handoff("advance", job=110)
        del action["deadline_ms"]
        path.write_text(session + "\n")
        supervisor = self.supervisor()
        supervisor.now_ms = lambda: 100000

        def run(args, timeout):
            self.cli_calls.append(args[0])
            if args[0] == "quick":
                return response({"request_id": session, "status": "rejected", "reason": "stale_bridge_state"})
            self.assertEqual(os.environ["BEIDOU_HANDOFF_IDLE"], "resident")
            self.assertNotIn("BEIDOU_ADVANCE_RESUME", os.environ)
            return response({"status": "running"})

        supervisor.runner = run
        self.assertTrue(supervisor.poll_once())
        self.assertTrue(supervisor.poll_once())
        self.assertEqual(self.cli_calls, ["quick", "script"])

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_advance_rechecks_a_late_frame_after_job_change_without_second_advance(self):
        path, session, state, _, action = self.quick_handoff("advance", job=110)
        del action["deadline_ms"]
        path.write_text(session + "\n")
        supervisor = self.supervisor()
        supervisor.now_ms = lambda: 100000

        def run(args, timeout):
            self.cli_calls.append(args[0])
            if args[0] == "quick":
                state["character"]["job"] = 110
                return response({"request_id": session, "character_id": 7, "before": 100, "target": 110,
                                 "status": "changed", "after": 110})
            self.assertEqual(json.loads(os.environ["BEIDOU_ADVANCE_RESUME"])["status"], "changed")
            if len(self.cli_calls) == 2:
                return {"ok": False, "error": {"code": "stale_bridge_state", "details": {"script_submitted": False}}}
            return response({"status": "running"})

        supervisor.runner = run
        self.assertTrue(supervisor.poll_once())
        self.assertFalse(supervisor.poll_once())
        self.assertEqual(self.cli_calls, ["quick", "script", "script"])

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_interrupted_advance_requests_clean_restart_with_only_hunt(self):
        path, session, state, _, action = self.quick_handoff("advance", job=220)
        action["restart_hunt"] = {"character_id": 7, "request_id": "a" * 32, "map_id": 100,
                                  "management": "hunt,advance:222:" + "b" * 16, "avoid_damage": False}
        state["character"]["job"] = action["before"] = 200
        del action["deadline_ms"]
        path.write_text(session + "\n")
        supervisor = self.supervisor()
        supervisor.now_ms = lambda: 100000

        def run(args, timeout):
            self.cli_calls.append(args)
            return response({"request_id": session, "character_id": 7, "before": 200, "target": 220,
                             "status": "rejected", "reason": "dialog_closed"})

        supervisor.runner = run
        self.assertTrue(supervisor.poll_once())
        self.assertFalse(supervisor.poll_once())
        self.assertEqual(self.cli_calls, [["quick", "advance", "--job", "220", "--request-id", session]])
        self.assertEqual((self.root / "state/workflow-restart.request").read_text(), "run-1\n")
        self.assertEqual(json.loads((self.root / "state/workflow-hunt.json").read_text()),
                         {"run_id": "run-1", "session": session, "restart_hunt": action["restart_hunt"]})
        self.assertEqual((self.root / "bot/advance.rejected").read_text(), f"session={session}\n")
        self.assertFalse(supervisor.control_lease_path.exists())

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_advance_does_not_restart_on_permanent_refusal_unknown_or_timed_run(self):
        supervisor = self.supervisor()
        supervisor.now_ms = lambda: 100000
        for status, reason, timed in (("unknown", "dialog_closed", False), ("rejected", "requirements_not_met", False),
                                      ("rejected", "dialog_changed", True)):
            path, session, _, _, action = self.quick_handoff("advance", job=110)
            if not timed:
                del action["deadline_ms"]
            path.write_text(session + "\n")

            def run(args, timeout):
                if args[0] == "quick":
                    return response({"request_id": session, "character_id": 7, "before": 100, "target": 110,
                                     "status": status, "reason": reason})
                self.assertEqual(json.loads(os.environ["BEIDOU_ADVANCE_RESUME"])["reason"], reason)
                return response({"status": "running"})

            supervisor.runner = run
            self.assertTrue(supervisor.poll_once())
            self.assertFalse((self.root / "state/workflow-restart.request").exists())
            if status == "unknown":
                self.assertFalse((self.root / "bot/advance.rejected").exists())
            elif reason == "requirements_not_met":
                self.assertIn("requirements_not_met", (self.root / "bot/advance.rejected").read_text())

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_expired_unbounded_quick_handoff_only_recovers_idle(self):
        supervisor = self.supervisor()
        supervisor.now_ms = lambda: 140000
        for kind, target in (("reward", {"reward": "daily"}), ("advance", {"job": 110})):
            path, session, _, _, action = self.quick_handoff(kind, **target)
            del action["deadline_ms"]
            path.write_text(session + "\n")
            starts = []

            def run(args, timeout):
                self.assertEqual(args, ["script", "start"])
                self.assertNotIn("BEIDOU_REWARD_RESUME", os.environ)
                self.assertNotIn("BEIDOU_ADVANCE_RESUME", os.environ)
                starts.append(os.environ["BEIDOU_HANDOFF_IDLE"])
                return response({"status": "running"})

            supervisor.runner = run
            self.assertFalse(supervisor.poll_once())
            self.assertFalse(path.exists())
            self.assertTrue(supervisor.poll_once())
            self.assertFalse(supervisor.poll_once())
            self.assertEqual(starts, ["resident"])

    def test_reward_uses_only_a_released_manager_and_one_exact_tier(self):
        path, session, state, controller, action = self.quick_handoff("reward", reward="daily")
        supervisor = self.supervisor()
        supervisor.now_ms = lambda: 100000
        writes, resumes = [], []
        receipt = {"request_id": session, "character_id": 7, "reward": "daily", "status": "claimed"}

        def run(args, timeout):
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

    def reward_case(self, supervisor, *, starts=(), samples=(), receipt=None, continuous=False, map_id=None):
        path, session, state, _, action = self.quick_handoff("reward", reward="online", tier=240)
        if map_id is not None:
            state["map_id"] = map_id
        if continuous:
            del action["deadline_ms"]
        path.write_text(session + "\n")
        state["command"]["id"] = "original"
        case = SimpleNamespace(session=session, claims=0, starts=[], idle=[], checks=0, now=100000)
        supervisor.now_ms = lambda: case.now
        supervisor.sleep = lambda seconds: setattr(case, "now", case.now + round(seconds * 1000))
        outcomes, rechecks = iter(starts), iter(samples)

        def observe():
            if case.claims or case.starts:
                case.checks += 1
                sample = next(rechecks, None)
                if sample is not None:
                    return sample(state)
            return state

        self.snapshot.side_effect = observe

        def run(args, timeout):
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
            self.assertEqual(os.environ["BEIDOU_HANDOFF_FROM"], session)
            case.idle.append(os.environ.get("BEIDOU_HANDOFF_IDLE"))
            case.starts.append((args, json.loads(os.environ["BEIDOU_REWARD_RESUME"])))
            result = next(outcomes, response({"status": "running"}))
            if isinstance(result, Exception):
                raise result
            return result

        supervisor.runner = run
        return case

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_reward_in_party_quest_map_is_rejected_before_claim(self):
        supervisor = self.supervisor()
        case = self.reward_case(supervisor, map_id=103000800)
        self.assertTrue(supervisor.poll_once())
        self.assertEqual(case.claims, 0)
        self.assertEqual(case.starts[0][1]["reason"], "party_quest_map")
        self.assertFalse(case.starts[0][1]["reward_submitted"])

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_reward_map_change_before_quick_is_recorded_as_rejected(self):
        supervisor = self.supervisor()
        path, session, state, _, action = self.quick_handoff("reward", reward="daily")
        path.write_text(session + "\n")
        supervisor.now_ms = lambda: 100000
        resumes = []

        def run(args, timeout):
            if args[0] == "quick":
                state["map_id"] = 103000800
                return response(
                    {
                        "request_id": session,
                        "character_id": 7,
                        "reward": "daily",
                        "status": "rejected",
                        "reason": "party_quest_map",
                        "reward_submitted": False,
                    }
                )
            resumes.append(json.loads(os.environ["BEIDOU_REWARD_RESUME"]))
            return response({"status": "running"})

        supervisor.runner = run
        self.assertTrue(supervisor.poll_once())
        self.assertEqual((resumes[-1]["status"], resumes[-1]["reason"]), ("rejected", "party_quest_map"))
        self.assertEqual((state["map_id"], resumes[-1]["reward_submitted"]), (103000800, False))

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_continuous_reward_survives_long_frame_without_losing_the_goal(self):
        supervisor = self.supervisor()

        def long_frame(state):
            if case.now < 113000:
                raise ClientError("stale_bridge_state", "过期")
            return state

        case = self.reward_case(supervisor, continuous=True, samples=[long_frame] * 50)
        self.assertTrue(supervisor.poll_once())
        self.assertEqual((case.claims, case.idle), (1, [None]))
        self.assertEqual(case.starts[0][1]["status"], "claimed")
        self.assertGreaterEqual(case.now, 113000)

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_continuous_reward_exhaustion_recovers_only_idle_on_fresh_frame(self):
        supervisor = self.supervisor()
        case = self.reward_case(supervisor, continuous=True, samples=[stale_snapshot] * 36)
        self.assertTrue(supervisor.poll_once())
        self.assertFalse(case.starts)
        self.assertFalse(supervisor.poll_once())
        self.assertFalse(supervisor.control_lease_path.exists())
        self.assertTrue(supervisor.poll_once())
        self.assertEqual((case.claims, case.idle), (1, ["reward"]))
        self.assertEqual(case.starts[0][1]["status"], "claimed")
        self.assertNotIn("BEIDOU_HANDOFF_IDLE", os.environ)
        self.assertFalse(supervisor.poll_once())

    @patch.dict(os.environ, {"RUN_ID": "run-1"})
    def test_reward_rechecks_before_each_unsubmitted_retry_without_reclaiming(self):
        supervisor = self.supervisor()
        failed = {"ok": False, "error": {"code": "stale_bridge_state", "details": {"script_submitted": False}}}
        case = self.reward_case(
            supervisor,
            starts=[failed],
            samples=[stale_snapshot, lambda s: s | {"ready": False, "map_id": None, "character": None}],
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
            {"character": {"id": 8, "job": 100}},
            {"character": {"id": 7, "job": 110}},
            {"command": {"id": "other", "status": "completed", "reason": "script_returned"}},
            {"held_keys": [37]},
            {"scripts": []},
        ):
            with self.subTest(changes=changes):
                case = self.reward_case(supervisor, starts=[failed], samples=[None, lambda s: s | changes])
                with self.assertRaisesRegex(SupplySupervisorError, "stage=reward.recheck code=handoff_changed"):
                    supervisor._poll_quick("reward")
                self.assertEqual((case.claims, len(case.starts)), (1, 1))

        def taken_over(state):
            new = {**state["scripts"][0], "id": "e" * 32}
            return state | {"scripts": [*state["scripts"], new]}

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
        case = self.reward_case(supervisor, samples=[stale_snapshot] * 5)
        with self.assertRaisesRegex(
            SupplySupervisorError, "stage=reward.recheck code=stale_bridge_state script_submitted=false"
        ):
            supervisor._poll_quick("reward")
        self.assertEqual((case.claims, case.checks, len(case.starts)), (1, 5, 0))

        def replace_lease(state):
            supervisor.control_lease_path.write_text(json.dumps({"token": "other"}))
            return state

        case = self.reward_case(supervisor, samples=[replace_lease])
        with self.assertRaisesRegex(SupplySupervisorError, "stage=reward.recheck code=lease_changed"):
            supervisor._poll_quick("reward")
        self.assertEqual((case.claims, len(case.starts)), (1, 0))
        self.assertEqual(json.loads(supervisor.control_lease_path.read_text()), {"token": "other"})

    def test_chat_request_waits_for_matching_agent_result_and_reuses_durable_reply(self) -> None:
        request_id = "supply_1_1"
        request = request_text(request_id)
        slot = self.root / "bot/supply/slot1.request"
        slot.write_text(request)
        events = [
            {"type": "agent/supply", "data": {"request_id": "another", "status": "complete"}},
            {"type": "agent/supply", "data": {"request_id": request_id, "status": "partial_safe"}},
        ]
        (self.root / "bot/events.jsonl").write_text("".join(json.dumps(event) + "\n" for event in events))
        with patch.dict(os.environ, RUN_ID="run-1"):
            supervisor = self.supervisor()
            self.assertTrue(supervisor.poll_once())
            reply = slot.with_suffix(".reply").read_text()
            self.assertIn("request_created_ms=", reply)
            self.assertIn("reply_created_ms=", reply)
            self.assertIn(f"request_id={request_id}", reply)
            self.assertIn("message=补给部分完成", reply)
            fence = supervisor._read_fence(parse_request(slot.with_suffix(".processing")))
            self.assertEqual(fence["step"], "agent:partial_safe")
            slot.with_suffix(".reply").unlink()
            slot.with_suffix(".processing").unlink()
            slot.write_text(request)
            with patch.object(supervisor, "_await_supply") as wait:
                self.assertTrue(supervisor.poll_once())
                wait.assert_not_called()
            self.assertIn("message=补给部分完成", slot.with_suffix(".reply").read_text())
        self.assertEqual(self.cli_calls, [])

    def test_no_matching_supply_result_is_unknown_and_not_replayed(self) -> None:
        with patch.dict(os.environ, RUN_ID="run-1"):
            supervisor = self.supervisor()
            request = SupplyRequest("supply_2_1", "chat", supervisor.now_ms(), "run-1", "native-1")
            with patch("beidou_pilot.supply_supervisor.time.monotonic", side_effect=[0, 3601]):
                fence = supervisor.await_result(request)
            self.assertEqual(fence["status"], "unknown")
            with patch.object(supervisor, "_await_supply") as wait:
                self.assertEqual(supervisor.await_result(request), fence)
                wait.assert_not_called()

    def test_interrupted_processing_becomes_unknown_without_replay(self) -> None:
        request_id = "supply_3_1"
        processing = self.root / "bot/supply/slot3.processing"
        processing.write_text(request_text(request_id), encoding="utf-8")
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            self.assertTrue(self.supervisor().poll_once())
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
        (self.root / "bot/supply/slot5.request").write_text(
            request_text("supply_5_1", instance_id="old-instance"), encoding="utf-8"
        )
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            self.assertTrue(supervisor.poll_once())
        self.assertEqual(self.cli_calls, [])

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

    def test_completed_supply_lease_is_recovered_but_unknown_is_preserved(self) -> None:
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            first = self.supervisor()
            _, session, state, controller, _ = self.quick_handoff("reward", reward="daily")
            state["script"] = {"id": "d" * 32, "status": "completed", "control_released": True}
            state["scripts"] = [controller, state["script"]]
            parsed = SupplyRequest(session, "agent-operation", first.now_ms(), "run-1", "native-1", 7)
            first._write_fence(parsed, "completed", "agent:bought_group", "shop_buy_group", session)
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
                        "session_id": session,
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
            first._write_fence(parsed, "unknown", "stopped", "unknown", session)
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
                        "session_id": session,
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
