"""每张券只允许从当前常驻主控的已放键交接进入；续启失败不重抽。"""

import json
import os
from types import SimpleNamespace
from unittest.mock import patch

from beidou_pilot.agent_operation import _arguments, _receipt, poll
from beidou_pilot.backend import Backend, ClientError
from beidou_pilot.bot_start import _handoff_context
from beidou_pilot.bridge import BridgeClient
from beidou_pilot.cli import dispatch, parser
from beidou_pilot.control_lease import CHARACTER_ENV, TOKEN_ENV
from beidou_pilot.strategies import compile_strategy
from beidou_pilot.supply_supervisor import SupplyRequest, SupplySupervisorError
from .test_agent_operation import AgentOperationCase, SESSION


class GachaOperationTest(AgentOperationCase):
    def setUp(self):
        super().setUp()
        self.batch = "be" * 16
        self.handoff.update(
            command_handoff=True,
            operation={"kind": "gacha", "pool": 10},
            resume={"kind": "gacha", "id": self.batch, "count": 100, "drawn": 99, "pool": 10, "tickets_before": 3},
        )
        self.result = self.supervisor.bot_root / "queue/move-results" / self.batch
        self.request = SupplyRequest(SESSION, "agent-operation", self.handoff["created_ms"], "run", "instance", 7)
        self.response["data"] = {
            "request_id": SESSION,
            "character_id": 7,
            "pool": 10,
            "status": "drawn",
            "tickets_before": 3,
            "remaining": 2,
            "item_id": 2044901,
            "quantity": 1,
        }

    def test_dispatch_is_internal_and_bound_to_original_lease(self):
        args = ["quick", "gacha", "--pool", "10", "--request-id", SESSION]
        with patch.dict(os.environ):
            os.environ.pop(TOKEN_ENV, None)
            with self.assertRaises(ClientError):
                parser().parse_args(args)
        with patch("beidou_pilot.backend.load_runtime", return_value=SimpleNamespace(run_id="run", character_id=7)):
            backend = Backend(self.supervisor.client_root)
        with (
            self.supervisor._workflow_control(self.request),
            patch.object(BridgeClient, "snapshot", return_value=self.state),
            patch("beidou_pilot.quick_gacha.draw", return_value=self.response["data"]) as draw,
        ):
            command = parser().parse_args(args)
            with patch.dict(os.environ, {CHARACTER_ENV: "8"}), self.assertRaises(ClientError):
                dispatch(backend, command)
            with patch.dict(os.environ, {TOKEN_ENV: "wrong"}), self.assertRaises(ClientError):
                dispatch(backend, command)
            with self.assertRaises(ClientError):
                dispatch(backend, parser().parse_args([*args[:-1], self.batch]))
            with patch.dict(self.state, instance_id="changed"), self.assertRaises(ClientError):
                dispatch(backend, command)
            draw.assert_not_called()
            self.assertEqual(dispatch(backend, command), self.response["data"])
            draw.assert_called_once_with(backend, 10, SESSION)
        with self.assertRaises(ClientError):
            dispatch(backend, command)

    def test_single_dispatch_and_original_batch_resume(self):
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [["quick", "gacha", "--pool", "10", "--request-id", SESSION]])
        self.assertEqual(self.resumes[0]["resume"], self.handoff["resume"])
        self.assertEqual(
            self.resumes[0]["result"],
            {
                "ok": True,
                "status": "drawn",
                "tickets_before": 3,
                "remaining": 2,
                "item_id": 2044901,
                "quantity": 1,
                "map_id": 100,
                "scene_generation": 6,
            },
        )
        self.assertEqual(self.fence()["step"], "agent:drawn")
        self.wake.write_text(SESSION + "\n")
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.wake.exists() or self.result.exists())
        self.assertEqual((len(self.actions), len(self.resumes)), (1, 1))

    def test_invalid_pool_progress_or_missing_command_handoff_never_dispatches(self):
        for operation in ({"pool": 0}, {"pool": 11}, {"pool": True}, {"count": 1}):
            with self.subTest(operation=operation), self.assertRaises(SupplySupervisorError):
                _arguments(self.handoff["operation"] | operation, SESSION)
        invalid = (
            {"kind": "supply"},
            {"pool": 9},
            {"pool": True},
            {"drawn": -1},
            {"drawn": 100},
            {"count": 101},
            {"count": 0, "drawn": 0},
            {"tickets_before": 0},
            {"tickets_before": True},
        )
        for index, changes in enumerate(invalid):
            batch = f"{index:032x}"
            with self.subTest(changes=changes), patch.dict(self.handoff["resume"], changes, id=batch):
                self.wake.write_text(SESSION + "\n")
                self.assertTrue(poll(self.supervisor))
                self.assertEqual(self.result.with_name(batch).read_text(), "rejected=agent_handoff_failed\n")
        with patch.dict(self.handoff["resume"], id="not-a-batch"):
            self.wake.write_text(SESSION + "\n")
            self.assertTrue(poll(self.supervisor))
            self.assertFalse(self.result.with_name("not-a-batch").exists())
        self.wake.write_text(SESSION + "\n")
        self.handoff["command_handoff"] = False
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions or self.resumes)
        self.assertEqual(self.result.read_text(), "rejected=agent_handoff_failed\n")

    def test_prize_metadata_cannot_undo_confirmed_ticket_debit(self):
        for updates in ({"quantity": 2}, {"quantity": True}, {"item_id": 5451000}, {"item_id": None}):
            with self.subTest(updates=updates), patch.dict(self.response["data"], updates):
                result = _receipt(self.response, self.handoff, self.request)
                self.assertEqual(result, {"ok": True, "status": "drawn", "tickets_before": 3, "remaining": 2})

    def test_workflow_is_only_diagnostic_for_the_original_failed_transaction(self):
        step = {"step": "inventory_scroll", "attempts": 2, "reason": "inventory_slot_not_visible"}
        data = self.response["data"]
        data.update(workflow={**step, "message": "private"})
        self.assertNotIn("workflow", _receipt(self.response, self.handoff, self.request))
        data.update(status="unknown", reason="inventory_unavailable")
        self.assertEqual(
            _receipt(self.response, self.handoff, self.request),
            {"ok": False, "status": "unknown", "reason": "inventory_unavailable", "workflow": step},
        )
        for changes in ({"pool": 9}, {"request_id": self.batch}, {"character_id": 8}, {"reason": "duplicate"}):
            with self.subTest(changes=changes), patch.dict(data, changes):
                self.assertNotIn("workflow", _receipt(self.response, self.handoff, self.request))
        for changes in (
            {"step": "book_prompt"},
            {"attempts": True},
            {"attempts": -1},
            {"attempts": 101},
            {"reason": "private text"},
        ):
            with self.subTest(changes=changes), patch.dict(data["workflow"], changes):
                self.assertNotIn("workflow", _receipt(self.response, self.handoff, self.request))

        handoff = {"operation": {"kind": "redeem", "count": 1}}
        step = {"step": "book_prompt", "attempts": 0, "reason": "manual_prompt_changed"}
        data.update(workflow=step, reason=step["reason"])
        for status, expected in (("unknown", "unconfirmed"), ("rejected", "rejected")):
            data.update(status=status)
            result = _receipt(self.response, handoff, self.request)
            self.assertEqual(result, {"ok": False, "status": expected, "reason": step["reason"], "workflow": step})
        data.pop("character_id")
        self.assertNotIn("workflow", _receipt(self.response, handoff, self.request))

    def test_invalid_ticket_delta_never_becomes_success_or_rejection(self):
        for updates in (
            {"request_id": self.batch},
            {"character_id": 8},
            {"pool": 1},
            {"remaining": 3},
            {"remaining": 1},
            {"tickets_before": 4, "remaining": 3},
            {"status": "rejected", "reason": "inventory_full", "request_id": "other"},
        ):
            with self.subTest(updates=updates), patch.dict(self.response["data"], updates):
                result = _receipt(self.response, self.handoff, self.request)
                self.assertFalse(result["ok"])
                self.assertEqual(result["status"], "unknown")
        self.assertEqual(_receipt({"ok": False}, self.handoff, self.request)["status"], "unknown")

    def test_rejected_and_uncertain_results_only_resume_to_report_the_original_decision(self):
        for status, reason in (
            ("rejected", "insufficient_tickets"),
            ("rejected", "inventory_full"),
            ("unknown", "duplicate"),
        ):
            data = {"status": status, "reason": reason, "request_id": SESSION, "pool": 10, "character_id": 7}
            self.assertEqual(
                _receipt({"ok": True, "data": data}, self.handoff, self.request),
                {"ok": False, "status": status, "reason": reason},
            )
        self.response["data"] = {"status": "unknown", "reason": "duplicate", "request_id": SESSION, "pool": 10}
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)
        self.assertEqual(self.resumes[0]["result"]["status"], "unknown")
        self.assertEqual(self.resumes[0]["result"]["reason"], "duplicate")
        self.assertFalse(self.supervisor.control_lease_path.exists())

    def test_stale_restart_only_retries_start_and_preserves_next_wakeup(self):
        self.supervisor.sleep = lambda _: None
        self.handoff["resume"]["drawn"] = 1
        starts = []
        second = "bb" * 16

        def runner(args, timeout):
            if args != ["script", "start"]:
                return self.run_cli(args, timeout)
            starts.append(json.loads(os.environ["BEIDOU_AGENT_RESUME"]))
            if len(starts) == 1:
                return {"ok": False, "error": {"code": "stale_bridge_state", "details": {"script_submitted": False}}}
            self.wake.write_text(second + "\n")
            return {"ok": True, "data": {"status": "completed", "handoff": True}}

        self.supervisor.runner = runner
        self.assertTrue(poll(self.supervisor))
        self.assertEqual((len(starts), len(self.actions)), (2, 1))
        self.assertEqual(starts[0], starts[1])
        self.assertEqual(self.wake.read_text(), second + "\n")
        self.assertFalse(self.result.exists())

    def test_lost_draw_response_reports_handoff_failure_and_recovers_only_idle(self):
        self.response = SupplySupervisorError("回执超时", uncertain=True)
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.result.read_text(), "rejected=agent_handoff_failed\n")
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertFalse(self.supervisor.control_lease_path.exists())
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["resident"])
        self.assertFalse(self.resumes)
        self.assertEqual(len(self.actions), 1)

    def test_expired_draw_reports_only_its_unsubmitted_ticket_during_idle_recovery(self):
        self.supervisor.now_ms = lambda: self.handoff["created_ms"] + 30001
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.result.read_text(), "rejected=gacha_not_dispatched\n")
        self.assertFalse(self.actions or self.resumes)
        contexts = []

        def runner(args, timeout):
            self.assertEqual(args, ["script", "start"])
            with patch("beidou_pilot.backend.load_runtime", return_value=SimpleNamespace(run_id="run", character_id=7)):
                backend = Backend(self.supervisor.client_root)
            contexts.append(_handoff_context(backend, self.state, None))
            return self.run_cli(args, timeout)

        self.supervisor.runner = runner
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["gacha_rejected"])
        self.assertFalse(self.actions or self.resumes)
        self.assertEqual(
            contexts,
            [
                {
                    "handoff_from": SESSION,
                    "handoff_idle": "gacha_rejected",
                    "gacha_rejected": {"id": self.batch, "pool": 10, "drawn": 99, "tickets_before": 3},
                }
            ],
        )
        compiled = compile_strategy("function main() end", {}, {}, contexts[0])
        self.assertIn('["gacha_rejected"]=', compiled)
        self.assertIn(f'["id"]="{self.batch}"', compiled)
        self.assertNotIn("agent_resume", compiled)

    def test_draw_preflight_rejected_and_never_replayed(self):
        self.bridge_view.side_effect = ClientError("query_timeout", "观察超时")
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.result.read_text(), "rejected=gacha_not_dispatched\n")
        self.assertEqual(self.fence()["step"], "agent:rejected")
        self.bridge_view.side_effect = None
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["gacha_rejected"])
        self.wake.write_text(SESSION + "\n")
        self.assertTrue(self.supervisor.poll_once())
        self.assertFalse(self.actions or self.resumes or self.supervisor.pending_idle)

    def test_rejected_draw_cannot_be_credited_to_a_changed_role(self):
        self.supervisor.now_ms = lambda: self.handoff["created_ms"] + 30001
        self.assertTrue(self.supervisor.poll_once())
        self.state["character"] = {"id": 8}
        self.assertFalse(self.supervisor.poll_once())
        self.assertFalse(self.idle or self.actions or self.resumes)

    def test_postflight_failure_is_not_an_unsubmitted_ticket(self):
        self.bridge_view.side_effect = [self.state, ClientError("query_timeout", "观察超时"), self.state]
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.result.read_text(), "rejected=agent_handoff_failed\n")
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["resident"])
        self.assertEqual(len(self.actions), 1)
        self.assertFalse(self.resumes)
