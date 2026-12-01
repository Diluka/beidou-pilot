"""游戏内远程补给编排器离线合同。"""

import json
import os
from pathlib import Path
import runpy
from types import SimpleNamespace
import tempfile
import time
import unittest
from unittest.mock import patch

from beidou_pilot import supply_supervisor
from beidou_pilot.supply_supervisor import (
    SupplyRequest,
    SupplySupervisor,
    SupplySupervisorError,
    parse_request,
)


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
        self.assertIn("BEIDOU_SUPPLY_ROOT=/work/bot/supply", dockerfile)
        self.assertIn('BEIDOU_SUPPLY_ROOT="$BEIDOU_SUPPLY_ROOT"', entrypoint)
        self.assertIn("python3 -m beidou_pilot.supply_supervisor", bootstrap)
        self.assertIn('kill -0 "$xvfb_pid" "$wm_pid" "$quest_supervisor_pid" "$supply_supervisor_pid"', bootstrap)

    def test_container_supply_adapter_calls_local_cli_and_local_bot_directory(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as temporary:
            client_root = Path(temporary)
            with patch.dict(os.environ, {"BOT_SUPPLY_CLIENT_ROOT": str(client_root)}):
                module = runpy.run_path(str(repo / "tools/bot_supply.py"))
            with patch("subprocess.run", return_value=SimpleNamespace(returncode=0, stdout="{}", stderr="")) as run:
                module["workbench"]("container", "inspect", "character")
            self.assertEqual(module["bot_directory"]("container"), client_root / "bot")
            self.assertEqual(
                run.call_args.args[0],
                ["/usr/local/bin/beidou-pilot", "--json", "inspect", "character"],
            )

    def test_explicit_supply_command_keeps_request_identity_before_idle_guard(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        main = (repo / "bot/main.lua").read_text(encoding="utf-8")
        state = (repo / "bot/lib/state.lua").read_text(encoding="utf-8")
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
        self.preflight_calls: list[tuple[str, bool]] = []
        self.cycle_calls: list[str] = []
        # The Bot is hunting (running) until the first ``script status`` check, then its
        # retreat session has ended and released input. Tests can start without a Bot for the
        # arrived-session handoff path.
        self.active = True

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def runner(self, arguments: list[str], _timeout: float) -> dict[str, object]:
        self.cli_calls.append(arguments)
        if arguments == ["inspect", "character"]:
            return response({"map_id": 1, "character": {"id": 7, "name": "Owner"}})
        if arguments == ["script", "status"] and self.active:
            self.active = False
            return response(
                {
                    "scripts": [{"id": "session-1", "status": "running", "control_released": False}],
                    "held_keys": [],
                }
            )
        return response(
            {
                "script": {"id": "session-1", "status": "completed", "control_released": True},
                "scripts": [{"id": "session-1", "status": "completed", "control_released": True}],
                "held_keys": [],
            }
        )

    def preflight(self, request_id: str, *, decision: bool) -> dict[str, object]:
        self.preflight_calls.append((request_id, decision))
        return {"status": "ready"}

    def cycle(self, session_id: str) -> dict[str, object]:
        self.cycle_calls.append(session_id)
        return {"status": "resume_requested"}

    def supervisor(self, cycle=None, preflight=None) -> SupplySupervisor:
        supervisor = SupplySupervisor(
            self.root,
            runner=self.runner,
            preflight_runner=preflight or self.preflight,
            cycle_runner=cycle or self.cycle,
            supply_root=self.root / "bot/supply",
            sleep=lambda _: None,
        )
        self.addCleanup(supervisor.lock_file.close)
        return supervisor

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
                        "reason": "low",
                        "character_id": 7,
                        "map_id": 1,
                        "goal": 1,
                    },
                }
            )
        (self.root / "bot/events.jsonl").write_text(
            "".join(json.dumps(event) + "\n" for event in events), encoding="utf-8"
        )

    def write_low_event(self, request_id: str, *, session_id: str = "session-1") -> int:
        created_ms = int(time.time() * 1000)
        (self.root / "bot/events.jsonl").write_text(
            json.dumps(
                {
                    "type": "supply/low",
                    "data": {
                        "request_id": request_id,
                        "session_id": session_id,
                        "reason": "low",
                        "items": [{"item_id": 2000000, "threshold": 10}],
                    },
                    "ts_ms": created_ms,
                }
            )
            + "\n",
            encoding="utf-8",
        )
        return created_ms

    def test_request_retreat_exclusive_cycle_and_reply_are_single_consume(self) -> None:
        request_id = "supply_1_1"
        (self.root / "bot/supply/slot1.request").write_text(request_text(request_id), encoding="utf-8")
        self.write_events(request_id)
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            supervisor = self.supervisor()
            self.assertTrue(supervisor.poll_once())
        self.assertEqual(self.cycle_calls, ["session-1"])
        self.assertEqual(self.preflight_calls, [(request_id, True)])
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
        self.assertEqual(self.preflight_calls, [(request_id, True)])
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
        self.assertEqual(self.preflight_calls, [(request_id, True)])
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

    def test_preflight_rejection_never_starts_retreat_or_control_lease(self) -> None:
        request_id = "supply_preflight_1"
        (self.root / "bot/supply/slot7.request").write_text(request_text(request_id), encoding="utf-8")

        def rejected_preflight(_request_id: str, *, decision: bool) -> dict[str, object]:
            self.assertEqual(decision, True)
            return {"status": "rejected", "reason": "no_route", "message": "世界地图没有可用路线"}

        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            supervisor = self.supervisor(preflight=rejected_preflight)
            self.assertTrue(supervisor.poll_once())
        self.assertEqual(self.cycle_calls, [])
        self.assertFalse((self.root / "state/maple-input.lease").exists())
        reply = (self.root / "bot/supply/slot7.reply").read_text(encoding="utf-8")
        self.assertIn("补给预检未通过，未撤退：no_route", reply)
        fence = json.loads(next((self.root / "bot/supply/fences").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual("completed", fence["status"])
        self.assertEqual("preflight:no_route", fence["step"])
        self.assertEqual(
            [], list((self.root / "bot/queue/rejected").iterdir()), "preflight rejection must not poison a command"
        )

    def test_preflight_runner_error_writes_reject_decision_before_stopping(self) -> None:
        request_id = "supply_preflight_error_1"
        (self.root / "bot/supply/slot5.request").write_text(request_text(request_id), encoding="utf-8")

        def broken_preflight(_request_id: str, *, decision: bool) -> dict[str, object]:
            self.assertEqual(decision, True)
            raise SupplySupervisorError("预检工具中断")

        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            supervisor = self.supervisor(preflight=broken_preflight)
            self.assertTrue(supervisor.poll_once())
        self.assertEqual(self.cycle_calls, [])
        self.assertFalse((self.root / "state/maple-input.lease").exists())
        self.assertEqual(
            "reject=preflight_error\n",
            (self.root / "bot/supply" / ("decision." + request_id)).read_text(encoding="utf-8"),
        )
        self.assertIn("预检工具中断", (self.root / "bot/supply/slot5.reply").read_text(encoding="utf-8"))

    def test_preflight_request_forwards_decision_before_explicit_entry(self) -> None:
        request = SupplyRequest("supply_preflight_req_1", "cli", int(time.time() * 1000), "run-1", "native-1")
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            self.assertEqual({"status": "ready"}, self.supervisor().preflight_request(request))
        self.assertEqual(self.preflight_calls, [(request.request_id, True)])

    def test_preflight_request_writes_reject_decision_when_runner_fails(self) -> None:
        request = SupplyRequest("supply_preflight_req_2", "cli", int(time.time() * 1000), "run-1", "native-1")

        def broken_preflight(_request_id: str, *, decision: bool) -> dict[str, object]:
            self.assertTrue(decision)
            raise SupplySupervisorError("预检工具中断")

        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            with self.assertRaisesRegex(SupplySupervisorError, "预检工具中断"):
                self.supervisor(preflight=broken_preflight).preflight_request(request)
        self.assertEqual(
            "reject=preflight_error\n",
            (self.root / "bot/supply" / ("decision." + request.request_id)).read_text(encoding="utf-8"),
        )

    def test_preflighted_request_skips_duplicate_preflight(self) -> None:
        request_id = "supply_preflighted_1"
        request = SupplyRequest(request_id, "cli", int(time.time() * 1000), "run-1", "native-1")
        self.write_events(request_id)
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            self.supervisor()._process(None, None, request, preflighted=True)
        self.assertEqual(self.preflight_calls, [], "the explicit entry already preflighted this request")
        self.assertEqual(self.cycle_calls, ["session-1"])
        fence = json.loads(next((self.root / "bot/supply/fences").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual("completed", fence["status"])
        self.assertEqual("cycle:resume_requested", fence["step"])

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
        self.assertEqual(self.preflight_calls, [(request_id, True)])
        self.assertIn("补给完成", (self.root / "bot/supply/slot8.reply").read_text(encoding="utf-8"))

    def test_low_water_event_preflights_approves_then_cycles(self) -> None:
        request_id = "auto_1-1"
        created_ms = self.write_low_event(request_id)
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            supervisor = self.supervisor()
            with patch.object(
                supervisor, "_await_handoff", return_value=("session-1", "安全撤退完成。")
            ) as handoff:
                self.assertTrue(supervisor.poll_low_water())
                self.assertFalse(supervisor.poll_low_water(), "the same low event is consumed once")
        self.assertEqual(self.preflight_calls, [(request_id, True)])
        self.assertTrue(handoff.call_args.kwargs["auto"])
        self.assertEqual(request_id, handoff.call_args.args[0].request_id)
        self.assertEqual(self.cycle_calls, ["session-1"])
        fence = json.loads(next((self.root / "bot/supply/fences").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual("bot", fence["sender"])
        self.assertEqual(created_ms, fence["created_ms"])
        self.assertEqual("completed", fence["status"])
        self.assertEqual("cycle:resume_requested", fence["step"])
        self.assertFalse((self.root / "bot/supply/slot1.reply").exists())

    def test_low_water_ignores_events_without_bound_request(self) -> None:
        requested_ms = int(time.time() * 1000)
        (self.root / "bot/events.jsonl").write_text(
            json.dumps({"type": "supply/low", "data": {"session_id": "session-1"}, "ts_ms": requested_ms})
            + "\n"
            + json.dumps(
                {"type": "supply/low", "data": {"request_id": "bad id!", "session_id": "session-1"}}
            )
            + "\n"
            + json.dumps(
                {"type": "supply/low", "data": {"request_id": "auto-unbound", "session_id": "session-1"}}
            )
            + "\n",
            encoding="utf-8",
        )
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            self.assertFalse(self.supervisor().poll_low_water())
        self.assertEqual(self.preflight_calls, [])
        self.assertEqual(self.cycle_calls, [])

    def test_arrived_session_path_preflights_without_decision_then_cycles(self) -> None:
        request_id = "supply_arrived_1"
        request = SupplyRequest(request_id, "cli", int(time.time() * 1000), "run-1", "native-1", 7)
        self.write_events(request_id)
        self.active = False
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            self.supervisor()._process(None, None, request, arrived_session="session-1")
        self.assertEqual(self.preflight_calls, [(request_id, False)])
        self.assertEqual(self.cycle_calls, ["session-1"])
        rejected = self.root / "bot/queue/rejected" / request_id
        self.assertEqual("rejected=already_retreated\n", rejected.read_text(encoding="utf-8"))
        fence = json.loads(next((self.root / "bot/supply/fences").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual("completed", fence["status"])
        self.assertEqual("cycle:resume_requested", fence["step"])

    def test_request_without_active_bot_continues_confirmed_handoff(self) -> None:
        request_id = "supply_fallback_1"
        (self.root / "bot/supply/slot1.request").write_text(request_text(request_id), encoding="utf-8")
        (self.root / "bot/events.jsonl").write_text(
            json.dumps(
                {
                    "type": "supply/retreat",
                    "data": {
                        "session_id": "session-1",
                        "result": "arrived",
                        "reason": "low",
                        "character_id": 7,
                        "map_id": 1,
                        "goal": 1,
                    },
                }
            )
            + "\n",
            encoding="utf-8",
        )
        self.active = False
        with patch.dict(os.environ, {"RUN_ID": "run-1"}):
            self.assertTrue(self.supervisor().poll_once())
        self.assertEqual(self.preflight_calls, [(request_id, False)])
        self.assertEqual(self.cycle_calls, ["session-1"])
        rejected = self.root / "bot/queue/rejected" / request_id
        self.assertEqual("rejected=already_retreated\n", rejected.read_text(encoding="utf-8"))
        fence = json.loads(next((self.root / "bot/supply/fences").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual("cycle:resume_requested", fence["step"])

    def test_supply_tool_commands_preflight_and_cycle(self) -> None:
        with patch.object(supply_supervisor, "_run_supply_tool", return_value={"status": "ready"}) as tool:
            self.assertEqual({"status": "ready"}, supply_supervisor.run_supply_preflight("req-1", decision=True))
            self.assertEqual({"status": "ready"}, supply_supervisor.run_supply_preflight("req-2", decision=False))
            self.assertEqual({"status": "ready"}, supply_supervisor.run_supply_cycle("session-1"))
        tool.assert_any_call(["preflight", "container", "--request-id", "req-1", "--decision"], apply=False)
        tool.assert_any_call(["preflight", "container", "--request-id", "req-2"], apply=False)
        tool.assert_any_call(["cycle", "container", "--session", "session-1", "--apply"], apply=True)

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
