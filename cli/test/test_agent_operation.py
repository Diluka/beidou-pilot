"""离线覆盖主控退出、CLI 独占事务、单次续启的完整交接。"""

import fcntl
import json
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from beidou_pilot import client_views
from beidou_pilot.agent_operation import poll
from beidou_pilot.backend import Backend, ClientError
from beidou_pilot.bot_start import _handoff_context
from beidou_pilot.bridge import BridgeClient
from beidou_pilot.cli import dispatch, parser
from beidou_pilot.control_lease import CHARACTER_ENV, TOKEN_ENV
from beidou_pilot.supply_supervisor import SupplyRequest, SupplySupervisor, SupplySupervisorError


SESSION = "ab" * 16
BUY_GROUP = {"kind": "shop_buy_group", "npc_id": 123, "item_id": 2330000, "cost": 600, "capacity": 800}


class AgentOperationCase(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.enterContext(patch.dict(os.environ, RUN_ID="run", BEIDOU_WORKBENCH_ENV="dev"))
        self.log = self.enterContext(patch("sys.stderr"))
        self.supervisor = SupplySupervisor(root, runner=self.run_cli, consume_slots=False)
        self.wake = self.supervisor.bot_root / "agent-operation.request"
        self.wake.write_text(SESSION + "\n")
        self.handoff = {
            "done": True,
            "kind": "agent_operation",
            "created_ms": self.supervisor.now_ms(),
            "character_id": 7,
            "map_id": 100,
            "scene_generation": 6,
            "operation": BUY_GROUP,
            "resume": {"kind": "supply", "npc": 123, "target": 100, "needs_groups": True},
        }
        self.controller = {
            "id": SESSION,
            "status": "completed",
            "reason": "script_returned",
            "control_released": True,
            "return_reason": "agent_handoff",
            "return_value": self.handoff,
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.agent.manager"}],
        }
        self.state = {
            "run_id": "run",
            "instance_id": "instance",
            "ready": True,
            "character": {"id": 7},
            "scene_generation": 6,
            "map_id": 100,
            "held_keys": [],
            "script": self.controller,
            "command": {"status": "completed", "reason": "script_returned"},
            "scripts": [self.controller, {"id": "worker", "status": "cancelled", "control_released": True}],
        }
        (root / "runtime/bridge").mkdir(parents=True)
        (root / "state").mkdir()
        (root / "runtime/bridge/state.json").write_text(json.dumps(self.state))
        self.shop = {
            "open": True,
            "npc_id": 123,
            "busy": False,
            "unavailable": [],
            "quantity_dialog": None,
            "buy_items": [{"item_id": 2000001, "unit_price": 50, "bundle_quantity": 1, "name": "药水"}],
            "window": {"address": "private"},
        }
        self.response = {
            "ok": True,
            "data": {
                "completed": True,
                "npc_id": 123,
                "shop_quote": 600,
                "count": 1,
                "item_id": 2330000,
                "capacity": 800,
                "character_id": 7,
                "run_id": "run",
                "instance_id": "instance",
                "scene_generation": 6,
                "mesos_before": 900,
                "mesos_after": 300,
                "quantity_after": 800,
            },
        }
        self.actions = []
        self.resumes = []
        self.idle = []
        self.after = {}

        self.view_backend = self.enterContext(patch.object(client_views, "Backend")).return_value
        self.script_view = self.enterContext(patch.object(client_views, "script_status", return_value=self.state))
        self.bridge_view = self.enterContext(patch.object(client_views, "bridge_status", return_value=self.state))
        self.shop_view = self.enterContext(patch.object(client_views, "shop_status", side_effect=self.read_shop))

    def read_shop(self, backend, *, groups):
        self.assertIs(backend, self.view_backend)
        self.assertEqual(json.loads(self.supervisor.control_lease_path.read_text())["token"], os.environ[TOKEN_ENV])
        self.assertEqual("7", os.environ[CHARACTER_ENV])
        return self.shop

    def run_cli(self, args, timeout):
        lease = json.loads(self.supervisor.control_lease_path.read_text())
        self.assertEqual(lease["token"], os.environ[TOKEN_ENV])
        self.assertEqual("7", os.environ[CHARACTER_ENV])
        if args == ["script", "start"]:
            self.assertEqual(os.environ["BEIDOU_HANDOFF_FROM"], SESSION)
            if idle := os.environ.get("BEIDOU_HANDOFF_IDLE"):
                self.assertNotIn("BEIDOU_AGENT_RESUME", os.environ)
                self.idle.append(idle)
                return {"ok": True, "data": {"status": "running"}}
            self.resumes.append(json.loads(os.environ["BEIDOU_AGENT_RESUME"]))
            return {"ok": True, "data": {"status": "running"}}
        self.actions.append(args)
        parser().parse_args(args)
        self.assertEqual("processing", self.fence()["status"])
        self.state.update(self.after)
        if isinstance(self.response, SupplySupervisorError):
            raise self.response
        return self.response

    def fence(self):
        (path,) = self.supervisor.fences.glob("*.json")
        return json.loads(path.read_text())

    def move(self):
        self.handoff["resume"] = {"kind": "move", "id": "move-1"}
        self.handoff["operation"] = {"kind": "teleport", "destination": 200}
        self.response["data"] = {"status": "arrived", "character_id": 7, "request_id": SESSION, "map_id": 200}
        self.after = {"scene_generation": 7, "map_id": 200}
        return self.supervisor.bot_root / "queue/move-results/move-1"


class AgentOperationTest(AgentOperationCase):
    def test_dismiss_landing_notice_preserves_original_supply_and_no_teleport(self):
        self.handoff["operation"] = {"kind": "dismiss_notice", "npc_id": 9000066}
        self.handoff["resume"] = {"kind": "supply", "target": 100, "npc": 123, "no_teleport": True}
        self.response["data"] = {"character_id": 7, "npc_id": 9000066, "status": "dismissed"}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [["dialog", "dismiss-notice", "--npc-id", "9000066"]])
        self.assertEqual(self.resumes[0]["resume"], self.handoff["resume"])
        self.assertEqual(self.resumes[0]["result"]["status"], "dismissed")

    def test_unconfirmed_notice_only_returns_control_without_a_second_click(self):
        self.handoff["operation"] = {"kind": "dismiss_notice", "npc_id": 9000066}
        self.handoff["resume"] = {"kind": "supply", "notice_generation": 6}
        self.response = {"ok": False, "error": {"code": "agent_notice_unconfirmed"}}
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.resumes[0]["result"]["ok"])
        self.assertEqual(self.resumes[0]["resume"]["notice_generation"], 6)
        self.assertFalse(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)

    def test_busy_admission_keeps_original_wakeup_until_single_dispatch(self):
        result = self.move()
        stamp = self.wake.stat().st_mtime_ns
        for path in (
            self.supervisor.workflow_lock_path,
            self.supervisor.input_lock_path,
            self.supervisor.bridge_lock_path,
        ):
            with self.subTest(lock=path), path.open("a+") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                self.assertFalse(poll(self.supervisor))
                self.assertEqual(stamp, self.wake.stat().st_mtime_ns)
                self.assertEqual(self.wake.read_text(), SESSION + "\n")
                self.assertFalse(self.actions)
                self.assertFalse(self.supervisor.control_lease_path.exists())
                self.assertFalse(self.supervisor.fences.exists())
                self.assertFalse(result.exists())
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.wake.exists())
        self.assertEqual(len(self.actions), 1)
        self.assertEqual(len(self.resumes), 1)
        self.assertFalse(result.exists())

    def test_stale_first_status_waits_for_fresh_sample_without_consuming(self):
        stamp = self.wake.stat().st_mtime_ns
        self.script_view.side_effect = ClientError("stale_bridge_state", "过期")
        self.assertFalse(poll(self.supervisor))
        self.script_view.assert_called_once_with(self.view_backend)
        self.script_view.side_effect = None
        self.assertEqual(self.wake.stat().st_mtime_ns, stamp)
        self.assertFalse(self.supervisor.fences.exists())
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)

    def test_stale_under_workflow_lock_before_lease_keeps_original_request(self):
        self.handoff["operation"] = {"kind": "shop_close", "npc_id": 123}
        self.response["data"] = {"closed": True}
        stamp = self.wake.stat().st_mtime_ns
        self.script_view.side_effect = [self.state, ClientError("stale_bridge_state", "过期")]
        self.assertFalse(poll(self.supervisor))
        self.script_view.side_effect = None
        self.assertFalse(self.actions or self.supervisor.control_lease_path.exists())
        self.assertEqual(self.wake.stat().st_mtime_ns, stamp)
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [["shop", "close"]])
        self.assertEqual(len(self.resumes), 1)

    def test_stale_status_expires_then_verifies_original_before_rejecting_and_recovering_idle(self):
        result = self.move()
        now = self.wake.stat().st_mtime_ns // 1_000_000 + 30_001
        self.supervisor.now_ms = lambda: now
        self.script_view.side_effect = ClientError("stale_bridge_state", "过期")
        self.assertFalse(poll(self.supervisor))
        self.script_view.side_effect = None
        self.assertTrue(self.wake.exists())
        self.assertFalse(result.exists())
        self.assertTrue(self.supervisor.poll_once())
        self.assertFalse(self.wake.exists())
        self.assertEqual(result.read_text(), "rejected=agent_handoff_failed\n")
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["teleport"])
        self.assertFalse(self.actions or self.resumes)

    def test_stale_error_after_admission_does_not_replay(self):
        self.response = {"ok": False, "error": {"code": "stale_bridge_state"}}
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.wake.exists())
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertIn("stale_bridge_state", self.fence()["message"])
        self.assertFalse(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)

    def test_only_explicit_supply_reports_expiry_in_queue(self):
        self.handoff["created_ms"] -= 60_000
        self.handoff["resume"] = {"kind": "supply", "auto": True}
        self.assertTrue(poll(self.supervisor))
        directory = self.supervisor.bot_root / "queue/move-results"
        self.assertFalse(directory.exists())
        self.wake.write_text(SESSION + "\n")
        self.handoff["resume"] = {"kind": "supply", "id": "supply-2"}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual((directory / "supply-2").read_bytes(), b"rejected=agent_handoff_failed\n")
        self.assertFalse(self.actions)

    def test_busy_lock_expires_with_original_move_and_reports_failure(self):
        result = self.move()
        with self.supervisor.input_lock_path.open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertFalse(poll(self.supervisor))
            self.supervisor.now_ms = lambda: self.handoff["created_ms"] + 30_001
            self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.wake.exists())
        self.assertEqual(result.read_bytes(), b"rejected=agent_handoff_failed\n")
        self.assertFalse(poll(self.supervisor))
        self.assertFalse(self.actions)
        self.assertFalse(self.resumes)

    def test_previous_fence_is_not_a_waitable_lock_failure(self):
        self.move()
        request = SupplyRequest(SESSION, "agent-operation", self.handoff["created_ms"], "run", "instance", 7)
        for status in ("processing", "unknown", "completed"):
            with self.subTest(status=status), self.supervisor.input_lock_path.open("a+") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                self.supervisor._write_fence(request, status, "agent:dispatch", "test", SESSION)
                self.wake.write_text(SESSION + "\n")
                self.assertTrue(poll(self.supervisor))
                self.assertFalse(self.wake.exists())
                self.assertFalse(self.actions)
                self.assertEqual(self.fence()["status"], status)

    def test_ambiguous_dispatch_never_waits_on_lock_and_rejects_move(self):
        result = self.move()
        error = SupplySupervisorError("timeout", uncertain=True)
        error.__cause__ = BlockingIOError()
        self.response = error
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.wake.exists())
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertEqual(result.read_bytes(), b"rejected=agent_handoff_failed\n")
        self.assertFalse(self.resumes)

    def test_final_failure_never_overwrites_a_completed_move(self):
        result = self.move()
        result.parent.mkdir(parents=True)
        result.write_text("ok\n")
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(result.read_text(), "ok\n")
        self.assertFalse(self.actions)

    def test_missing_lock_evidence_stops_instead_of_retrying(self):
        result = self.move()
        with patch.object(self.supervisor, "_workflow_control", side_effect=SupplySupervisorError("busy")):
            self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.wake.exists())
        self.assertEqual(result.read_bytes(), b"rejected=agent_handoff_failed\n")
        self.wake.write_text(SESSION + "\n")
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions)

    def test_unsafe_result_directory_cannot_receive_move_failure(self):
        result = self.move()
        result.parent.parent.mkdir(parents=True)
        result.parent.symlink_to(self.supervisor.client_root)
        self.handoff["created_ms"] -= 60_000
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(result.exists())
        self.assertFalse(self.actions)

    def test_unverified_controller_or_unsafe_move_id_cannot_write_result(self):
        result = self.move()
        with patch.dict(self.controller, {"return_reason": "user_stop"}):
            self.assertTrue(poll(self.supervisor))
        self.assertFalse(result.exists())
        self.wake.write_text(SESSION + "\n")
        self.handoff["resume"]["id"] = "../../invalid"
        self.assertTrue(poll(self.supervisor))
        self.assertFalse((self.supervisor.bot_root / "invalid").exists())
        self.assertFalse(self.actions)

    def test_failed_restart_does_not_delete_next_session_wakeup(self):
        result = self.move()

        def start(args, timeout):
            if args == ["script", "start"]:
                self.wake.write_text("d" * 32 + "\n")
                raise SupplySupervisorError("启动回执未知", uncertain=True)
            return self.run_cli(args, timeout)

        self.supervisor.runner = start
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.wake.read_text(), "d" * 32 + "\n")
        self.assertFalse(result.exists())

    def test_buy_group_and_resume_once_inside_lease(self):
        os.environ["BEIDOU_AGENT_RESUME"] = "outer"
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(
            self.actions,
            [["shop", "buy-group", "2330000", "--expect-npc", "123", "--capacity", "800", "--cost", "600"]],
        )
        (payload,) = self.resumes
        self.assertEqual(payload["previous_session"], SESSION)
        self.assertEqual(payload["character_id"], 7)
        self.assertEqual(payload["operation"], BUY_GROUP)
        self.assertEqual(payload["resume"], self.handoff["resume"])
        self.assertEqual(payload["result"]["status"], "bought_group")
        self.assertEqual(payload["result"]["mesos_after"], 300)
        self.assertEqual(payload["result"]["quantity_after"], 800)
        self.assertEqual(
            payload["result"]["shop"]["buy_items"],
            [{"item_id": 2000001, "unit_price": 50, "bundle_quantity": 1}],
        )
        self.assertEqual(os.environ["BEIDOU_AGENT_RESUME"], "outer")
        self.assertFalse(self.supervisor.control_lease_path.exists())
        self.assertEqual(self.fence()["status"], "completed")
        self.assertFalse(poll(self.supervisor))
        self.wake.write_text(SESSION + "\n")
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)
        self.assertEqual(len(self.resumes), 1)

    def test_wait_for_native_terminal_and_return_open_quote(self):
        self.handoff["resume"]["needs_groups"] = False
        self.controller["status"] = "running"
        self.assertFalse(poll(self.supervisor))
        self.assertEqual(self.actions, [])
        self.controller["status"] = "completed"
        self.handoff["operation"] = {"kind": "shop_open", "npc_id": 123, "object_id": 8}
        self.response["data"] = {"opened": True, "npc_id": 123}
        self.shop["window"]["instance_ref"] = "0x1000:0x10:0x20"
        self.shop["buy_tab_index"] = 0
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [["shop", "open", "--npc-template-id", "123", "--npc-object-id", "8"]])
        shop = self.resumes[0]["result"]["shop"]
        self.assertEqual((shop["npc_id"], shop["window_ref"], shop["buy_tab_index"]), (123, "0x1000:0x10:0x20", 0))
        self.assertNotIn("window", shop)

    def test_close_matches_current_shop(self):
        self.handoff["operation"] = {"kind": "shop_close", "npc_id": 123}
        self.response["data"] = {"closed": True}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [["shop", "close"]])
        self.assertEqual(self.resumes[0]["result"]["status"], "closed")

    def test_quote_weapon_missing_from_recommended_goods_does_not_reopen_or_buy(self):
        self.handoff["operation"] = {"kind": "shop_open", "npc_id": 123, "object_id": 8}
        self.handoff["resume"].update(npc=123, shop_permission="buy_equipment", weapon_target=1372005)
        self.response["data"] = {"opened": True, "npc_id": 123, "quote_error": "tab_unknown"}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(
            self.actions, [["shop", "open", "1372005", "--npc-template-id", "123", "--npc-object-id", "8"]]
        )
        self.assertEqual(self.resumes[0]["result"]["quote_error"], "tab_unknown")
        self.assertEqual(self.resumes[0]["result"]["status"], "opened")

    def test_group_purchase_waits_for_ready_frame_and_resumes_once(self):
        self.supervisor.sleep = lambda _: None
        self.bridge_view.side_effect = [self.state, dict(self.state, ready=False), self.state, self.state]
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual([p["result"]["status"] for p in self.resumes], ["bought_group"])
        self.assertFalse(self.supervisor.poll_once())
        self.assertEqual(len(self.actions), 1)
        self.assertFalse(self.supervisor.control_lease_path.exists())

    def test_close_waits_for_ready_frame_and_resumes_once(self):
        self.handoff["operation"] = {"kind": "shop_close", "npc_id": 123}
        self.response["data"] = {"closed": True}
        self.supervisor.sleep = lambda _: None
        self.bridge_view.side_effect = [self.state, dict(self.state, ready=False), self.state, self.state]
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual([p["result"]["status"] for p in self.resumes], ["closed"])
        self.assertEqual(self.actions, [["shop", "close"]])

    def test_close_unconfirmed_window_only_recovers_idle(self):
        self.handoff["operation"] = {"kind": "shop_close", "npc_id": 123}
        self.response = {"ok": False, "error": {"code": "shop_lifecycle_not_confirmed",
                         "details": {"lifecycle_result": "unknown"}}}
        self.assertTrue(self.supervisor.poll_once())
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["shop_close"])
        self.assertEqual(self.actions, [["shop", "close"]])
        self.assertEqual(self.fence()["status"], "unknown")

    def test_stale_inside_close_releases_input_and_later_starts_only_idle(self):
        self.handoff["operation"] = {"kind": "shop_close", "npc_id": 123}
        self.response = {"ok": False, "error": {"code": "stale_bridge_state"}}
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertFalse(self.supervisor.control_lease_path.exists())
        self.supervisor.sleep = lambda _: None
        self.script_view.side_effect = ClientError("stale_bridge_state", "过期")
        self.assertFalse(self.supervisor.poll_once())
        self.script_view.side_effect = None
        self.assertFalse(self.idle or self.resumes)
        self.assertFalse(self.supervisor.control_lease_path.exists())
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["shop_close"])
        self.assertFalse(self.resumes or self.supervisor.poll_once())
        self.assertEqual(self.actions, [["shop", "close"]])

    def test_stale_after_native_close_does_not_replay_or_keep_the_lease(self):
        self.handoff["operation"] = {"kind": "shop_close", "npc_id": 123}
        self.response = {"ok": False, "error": {"code": "shop_lifecycle_not_confirmed",
                         "details": {"lifecycle_result": "unknown", "cause": "stale_bridge_state"}}}
        self.assertTrue(self.supervisor.poll_once())
        self.assertFalse(self.supervisor.control_lease_path.exists())
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["shop_close"])
        self.assertEqual(self.actions, [["shop", "close"]])

    def test_close_idle_does_not_take_over_after_reentering_same_map(self):
        self.handoff["operation"] = {"kind": "shop_close", "npc_id": 123}
        self.response = {"ok": False, "error": {"code": "stale_bridge_state"}}
        self.assertTrue(self.supervisor.poll_once())
        self.state["scene_generation"] += 1
        self.assertFalse(self.supervisor.poll_once())
        self.assertFalse(self.idle or self.resumes or self.supervisor.pending_idle)

    def test_confirmed_close_retries_only_start_when_first_start_was_not_submitted(self):
        self.handoff["operation"] = {"kind": "shop_close", "npc_id": 123}
        self.response["data"] = {"closed": True}
        starts = []

        def start_once(args, timeout):
            if args == ["script", "start"]:
                starts.append(args)
                if len(starts) == 1:
                    return {"ok": False, "error": {"code": "stale_bridge_state", "details": {"script_submitted": False}}}
            return self.run_cli(args, timeout)

        self.supervisor.runner = start_once
        self.supervisor.sleep = lambda _: None
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.actions, [["shop", "close"]])
        self.assertEqual(len(starts), 2)
        self.assertEqual(self.resumes[0]["result"]["status"], "closed")

    def test_close_rechecks_after_stale_read_but_new_scene_does_not_resume(self):
        self.handoff["operation"] = {"kind": "shop_close", "npc_id": 123}
        self.response["data"] = {"closed": True}
        self.after["scene_generation"] = 7
        self.supervisor.sleep = lambda _: None
        self.shop_view.side_effect = [ClientError("stale_bridge_state", "过期"), self.shop]
        self.bridge_view.side_effect = [self.state, ClientError("stale_bridge_state", "过期"), self.state]
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.shop_view.call_count, 2)
        self.assertEqual(self.bridge_view.call_count, 3)
        self.assertEqual(self.actions, [["shop", "close"]])
        self.assertFalse(self.resumes)
        self.assertIn("场景代次不符", self.fence()["message"])
        self.assertEqual(self.fence()["status"], "unknown")

    def configure_recharge(self):
        self.handoff["operation"] = {
            "kind": "shop_recharge",
            "npc_id": 123,
            "item_id": 2070000,
            "slot": 7,
            "quantity": 0,
            "cost": 157,
            "capacity": 500,
        }
        self.shop["recharges"] = [{"item_id": 2070000, "slot": 8, "quantity": 300, "cost": 63, "capacity": 500}]
        self.response["data"].update(
            item_id=2070000, slot=7, quantity_before=0, quantity_after=500, mesos_before=500, mesos_after=343
        )

    def test_zero_quantity_recharges_the_same_slot_and_reads_remaining_quotes(self):
        self.configure_recharge()
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions[0][-4:], ["--slot", "7", "--quantity-before", "0"])
        self.assertEqual(self.resumes[0]["result"]["status"], "recharged")
        self.assertEqual(self.resumes[0]["result"]["shop"]["recharges"], self.shop["recharges"])

    def test_recharge_retries_stale_reads_before_and_after_one_action_in_original_lease(self):
        self.configure_recharge()
        self.shop["buy_tab_index"] = 1
        seen = []
        tokens = set()

        def observe(kind, data):
            tokens.add(os.environ[TOKEN_ENV])
            key = (kind, len(self.actions))
            seen.append(key)
            if seen.count(key) == 1:
                raise ClientError("stale_bridge_state", "过期")
            return data

        self.bridge_view.side_effect = lambda _: observe("bridge", self.state)
        self.shop_view.side_effect = lambda backend, groups: observe("shop", self.read_shop(backend, groups=groups))
        self.supervisor.sleep = lambda _: None
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(seen, [("bridge", 0)] * 2 + [("shop", 1)] * 2 + [("bridge", 1)] * 2)
        self.assertEqual(len(tokens), 1)
        self.shop_view.assert_called_with(self.view_backend, groups=True)
        (payload,) = self.resumes
        self.assertEqual(payload["result"]["status"], "recharged")
        self.assertEqual(payload["result"]["shop"]["recharges"], self.shop["recharges"])
        self.assertEqual(payload["result"]["shop"]["buy_tab_index"], 1)
        self.assertEqual(self.fence()["status"], "completed")
        self.assertFalse(self.supervisor.control_lease_path.exists())
        self.wake.write_text(SESSION + "\n")
        self.assertTrue(poll(self.supervisor))
        self.assertEqual([a[:2] for a in self.actions], [["shop", "recharge"]])
        self.assertEqual(len(self.resumes), 1)

    def test_recharge_rejection_retains_exact_cause_without_retrying_the_action(self):
        self.configure_recharge()
        self.response = {
            "ok": False,
            "error": {"code": "shop_recharge_rejected", "details": {"cause": "button_unavailable"}},
        }
        self.assertTrue(poll(self.supervisor))
        result = self.resumes[0]["result"]
        self.assertEqual(result["reason"], "shop_recharge_rejected")
        self.assertEqual(result["cause"], "button_unavailable")
        self.assertEqual(result["status"], "rejected")
        self.assertEqual(len(self.actions), 1)

    def test_stale_preflight_expires_without_extending_the_handoff_or_sending(self):
        self.supervisor.now_ms = lambda: self.handoff["created_ms"] + 29_900
        self.bridge_view.side_effect = ClientError("stale_bridge_state", "过期")
        self.supervisor.sleep = lambda _: self.fail("剩余授权时间不够等待下一次观察")
        with patch.object(client_views, "read", wraps=client_views.read) as reads:
            self.assertTrue(poll(self.supervisor))
            reads.assert_called_with(self.supervisor.client_root, self.bridge_view, 0.1)
        self.bridge_view.assert_called_once()
        self.assertFalse(self.actions or self.resumes or self.supervisor.control_lease_path.exists())
        self.assertIn("shop_buy_group", str(self.log.write.call_args_list))
        self.assertIn("stale_bridge_state", str(self.log.write.call_args_list))
        self.assertEqual(self.fence()["step"], "agent:rejected")
        self.bridge_view.side_effect = None
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["resident"])
        self.wake.write_text(SESSION + "\n")
        self.assertTrue(self.supervisor.poll_once())
        self.assertFalse(self.supervisor.poll_once())
        self.assertFalse(self.actions or self.resumes)

    def test_expired_after_wait_does_not_read_or_dispatch_again(self):
        now = self.handoff["created_ms"] + 29_800
        self.supervisor.now_ms = lambda: now

        def advance(_):
            nonlocal now
            now += 201

        self.supervisor.sleep = advance
        self.bridge_view.side_effect = ClientError("stale_bridge_state", "过期")
        self.assertTrue(poll(self.supervisor))
        self.bridge_view.assert_called_once()
        self.assertEqual(now, self.handoff["created_ms"] + 30_001)
        self.assertFalse(self.actions or self.resumes or self.supervisor.control_lease_path.exists())
        self.bridge_view.side_effect = None
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["resident"])
        self.assertFalse(self.actions or self.resumes)

    def test_expired_handoff_waits_for_lock_and_rejects_changed_character(self):
        self.handoff["created_ms"] -= 60_000
        self.supervisor.sleep = lambda _: None
        self.assertTrue(self.supervisor.poll_once())
        with self.supervisor.input_lock_path.open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertFalse(self.supervisor.poll_once())
            self.assertIsNotNone(self.supervisor.pending_idle)
        self.state["character"] = {"id": 8}
        self.assertFalse(self.supervisor.poll_once())
        self.assertIsNone(self.supervisor.pending_idle)
        self.assertFalse(self.actions or self.resumes or self.idle)

    def test_read_timeout_before_dispatch_retains_only_idle_and_rechecks_rejected_start(self):
        self.supervisor.sleep = lambda _: None

        self.bridge_view.side_effect = ClientError("query_timeout", "读取超时")
        self.assertTrue(self.supervisor.poll_once())
        self.bridge_view.side_effect = None
        self.assertFalse(self.supervisor.control_lease_path.exists())
        self.assertEqual(self.fence()["step"], "agent:rejected")

        def reject(args, timeout):
            if args == ["script", "start"]:
                self.assertNotIn("BEIDOU_AGENT_RESUME", os.environ)
                return {"ok": False, "error": {"code": "bridge_command_rejected", "details": {
                    "script_submitted": True, "script_admitted": False,
                }}}
            return self.run_cli(args, timeout)

        self.supervisor.runner = reject
        self.assertFalse(self.supervisor.poll_once())
        self.supervisor.runner = self.run_cli
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["resident"])
        self.assertFalse(self.actions or self.resumes)

    def test_stale_postflight_stops_with_unknown_fence_and_never_replays(self):
        def observe(_):
            if self.actions:
                raise ClientError("stale_bridge_state", "过期")
            return self.state

        self.bridge_view.side_effect = observe
        self.supervisor.sleep = lambda _: None
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.bridge_view.call_count, 6)  # 一次预检，五次后验
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertIn("stale_bridge_state", self.fence()["message"])
        self.assertTrue(self.supervisor.control_lease_path.exists())
        for elapsed in (1, 30, 600, 3600):
            self.supervisor.now_ms = lambda: self.handoff["created_ms"] + elapsed * 1000
            self.assertFalse(self.supervisor.poll_once())
            self.assertTrue(self.supervisor.control_lease_path.exists())
            self.assertFalse(self.resumes or self.idle)
        self.bridge_view.side_effect = None
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["resident"])
        self.assertFalse(self.supervisor.control_lease_path.exists())
        self.assertEqual(self.fence()["status"], "unknown")
        self.wake.write_text(SESSION + "\n")
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.resumes)
        self.assertEqual(len(self.actions), 1)

    def test_mismatched_bridge_read_fails_without_wait_or_submission(self):
        self.bridge_view.side_effect = ClientError("bridge_session_mismatch", "身份变化")
        self.supervisor.sleep = lambda _: self.fail("不能重试身份不匹配")
        self.assertTrue(poll(self.supervisor))
        self.assertIn("bridge_session_mismatch", str(self.log.write.call_args_list))
        self.assertFalse(self.actions or self.resumes)

    def test_close_wrong_npc_is_not_sent(self):
        self.handoff["operation"] = {"kind": "shop_close", "npc_id": 99}
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions)
        self.assertFalse(self.resumes[0]["result"]["ok"])

    def test_redeem_manuals_once_and_resume_on_the_same_scene(self):
        self.handoff["operation"] = {"kind": "redeem", "count": 3}
        self.handoff["resume"] = {"kind": "redeem", "auto": True}
        self.response["data"] = {"request_id": SESSION, "character_id": 7, "status": "claimed", "count": 3}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [["quick", "redeem", "--count", "3", "--request-id", SESSION]])
        self.assertEqual(self.resumes[0]["result"]["status"], "redeemed")
        self.assertEqual(self.resumes[0]["result"]["count"], 3)
        self.assertEqual(self.resumes[0]["result"]["scene_generation"], 6)
        self.assertFalse(poll(self.supervisor))

    def test_supply_redeems_before_shopping_and_keeps_follow(self):
        self.handoff["operation"] = {"kind": "redeem", "count": 100}
        self.handoff["resume"] = {
            "kind": "supply", "auto": True, "manual_attempted": True, "origin": 100,
            "previous": {"kind": "follow", "character_id": 7, "target": "Leader"},
        }
        self.response["data"] = {"request_id": SESSION, "character_id": 7, "status": "claimed", "count": 100}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [["quick", "redeem", "--count", "100", "--request-id", SESSION]])
        result = self.resumes[0]["result"]
        self.assertEqual((result["status"], result["count"]), ("redeemed", 100))
        self.assertEqual(self.resumes[0]["resume"], self.handoff["resume"])
        self.assertFalse(poll(self.supervisor))

    def test_supply_expand_marker_does_not_authorize_redeem(self):
        self.handoff["operation"] = {"kind": "redeem", "count": 1}
        self.handoff["resume"]["expand_attempted"] = True
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions or self.resumes)

    def test_mismatched_count_can_only_resume_with_an_unconfirmed_receipt(self):
        self.handoff["operation"] = {"kind": "redeem", "count": 100}
        self.handoff["resume"] = {"kind": "redeem", "auto": True}
        self.response["data"] = {"request_id": SESSION, "character_id": 7, "status": "claimed", "count": 10}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.resumes[0]["result"]["status"], "unconfirmed")
        self.assertFalse(self.resumes[0]["result"]["ok"])

    def test_hundred_books_receipt_from_another_session_cannot_resume(self):
        self.handoff["operation"] = {"kind": "redeem", "count": 100}
        self.handoff["resume"] = {"kind": "supply", "manual_attempted": True}
        self.response["data"] = {"request_id": "f" * 32, "character_id": 7, "status": "claimed", "count": 100}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [["quick", "redeem", "--count", "100", "--request-id", SESSION]])
        self.assertFalse(self.resumes)
        self.assertFalse(poll(self.supervisor))

    def test_no_dispatch_when_batch_exceeds_the_maximum(self):
        self.handoff["operation"] = {"kind": "redeem", "count": 101}
        self.handoff["resume"] = {"kind": "redeem", "auto": True}
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions or self.resumes)

    def configure_expand(self):
        self.handoff["operation"] = {"kind": "expand", "capacity": 32}
        self.handoff["resume"] = {"kind": "expand", "auto": True}
        self.response["data"] = {
            "request_id": SESSION, "character_id": 7, "status": "claimed",
            "capacity_before": 32, "capacity_after": 40, "price": 6800,
        }
        self.after = {"scene_generation": 9}

    def test_expand_checks_original_capacity_and_returns_from_the_shop(self):
        self.configure_expand()
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [["quick", "expand", "--capacity", "32", "--request-id", SESSION]])
        result = self.resumes[0]["result"]
        self.assertEqual((result["status"], result["capacity_after"], result["price"]), ("expanded", 40, 6800))
        self.assertEqual(result["scene_generation"], 9)

    def configure_supply_expand(self, disabled=None):
        self.configure_expand()
        self.handoff["resume"] = {
            "kind": "supply", "expand_attempted": True, "origin": 100,
            "previous": {"kind": "follow", "character_id": 7, "target": "Leader"},
        }
        (self.supervisor.bot_root / "management.state").write_text(
            "".join(f"manage_{key}=1\n" for key in ("restock", "expand", "cash") if key != disabled)
        )

    def test_supply_expands_once_and_keeps_original_job_after_shop_return(self):
        self.configure_supply_expand()
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [["quick", "expand", "--capacity", "32", "--request-id", SESSION]])
        self.assertEqual(self.resumes[0]["resume"], self.handoff["resume"])
        result = self.resumes[0]["result"]
        self.assertEqual((result["status"], result["capacity_after"], result["scene_generation"]), ("expanded", 40, 9))
        self.assertFalse(poll(self.supervisor))

    def assert_supply_expansion_denied(self, disabled):
        self.configure_supply_expand(disabled)
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions)
        result = self.resumes[0]["result"]
        self.assertEqual((result["status"], result["reason"]), ("rejected", "management_disabled"))
        self.assertFalse(poll(self.supervisor))

    def test_supply_expansion_requires_restock(self):
        self.assert_supply_expansion_denied("restock")

    def test_supply_expansion_requires_expand(self):
        self.assert_supply_expansion_denied("expand")

    def test_supply_expansion_requires_cash(self):
        self.assert_supply_expansion_denied("cash")

    def test_supply_expansion_rejects_numeric_marker_even_after_redeeming(self):
        self.configure_supply_expand()
        self.handoff["resume"]["manual_attempted"] = True
        self.handoff["resume"]["expand_attempted"] = 1
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions or self.resumes)

    def test_expansion_confirms_capacity_without_scene_change(self):
        self.configure_expand()
        self.after = {}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)
        self.assertEqual(self.resumes[0]["result"]["status"], "expanded")
        self.assertEqual(self.resumes[0]["result"]["capacity_after"], 40)
        self.assertEqual(self.fence()["status"], "completed")

    def test_expansion_never_dispatches_for_other_jobs(self):
        self.configure_expand()
        self.handoff["resume"] = {"kind": "supply", "auto": True}
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions or self.resumes)

    def test_unconfirmed_expansion_resumes_without_requesting_payment_again(self):
        self.configure_expand()
        self.response["data"].update(status="unknown", reason="cashshop_capacity_not_confirmed")
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.resumes[0]["result"]["ok"])
        self.assertEqual(self.resumes[0]["result"]["status"], "unconfirmed")
        self.assertFalse(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)

    def test_expansion_denied_before_opening_the_shop_can_resume(self):
        self.configure_expand()
        self.after = {}
        self.response["data"] = {"request_id": SESSION, "status": "rejected", "reason": "management_disabled"}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.resumes[0]["result"]["status"], "rejected")
        self.assertEqual(self.resumes[0]["result"]["reason"], "management_disabled")

    def test_confirmed_checkout_rejection_after_shop_exit_still_resumes(self):
        self.configure_set()
        self.response = {"ok": False, "error": {"code": "pet_purchase_rejected", "details": {"cause": "quote_changed"}}}
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.resumes[0]["result"]["ok"])
        self.assertEqual(self.resumes[0]["result"]["scene_generation"], 9)
        self.assertEqual(self.fence()["status"], "completed")
        self.assertFalse(self.supervisor.control_lease_path.exists())

    def configure_potion(self):
        self.handoff["operation"] = {
            "kind": "pet_mp",
            "item_id": 2010003,
            "previous": 0,
            "slot": 2,
            "pet_id": 5000020,
            "instance": 4,
        }
        self.handoff["resume"] = {"kind": "potion"}
        self.response["data"] = {
            "character_id": 7,
            "status": "bound",
            "column": "mp",
            "item_id": 2010003,
            "previous": 0,
            "slot": 2,
            "pet_id": 5000020,
            "instance": 4,
            "script_id": "cd" * 16,
        }
        tx = {"id": "cd" * 16, "status": "completed", "control_released": True, "return_reason": "dispatched"}
        self.after = {"script": tx, "scripts": [*self.state["scripts"], tx]}

    def test_potion_uses_the_original_scene_and_its_own_released_script(self):
        self.configure_potion()
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions[0][:3], ["pet", "mp", "2010003"])
        self.assertEqual(self.resumes[0]["result"]["status"], "bound")
        self.assertEqual(self.resumes[0]["result"]["scene_generation"], 6)

    def test_already_bound_potion_resumes_from_original_controller_without_a_new_script(self):
        self.configure_potion()
        self.after = {}
        del self.response["data"]["script_id"]
        self.response["data"]["already_bound"] = True
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(
            self.resumes[0]["result"], {**self.response["data"], "ok": True, "map_id": 100, "scene_generation": 6}
        )

    def test_potion_without_already_bound_proof_requires_a_script(self):
        self.configure_potion()
        self.after = {}
        del self.response["data"]["script_id"]
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.resumes)
        self.assertEqual(self.fence()["status"], "unknown")

    def test_already_bound_marker_does_not_bypass_script_identity_if_present(self):
        self.configure_potion()
        self.response["data"].update(already_bound=True, script_id=SESSION)
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.resumes)
        self.assertEqual(self.fence()["status"], "unknown")

    def test_potion_accepts_changed_scene(self):
        self.configure_potion()
        self.after["scene_generation"] = 9
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.resumes[0]["result"]["status"], "bound")
        self.assertEqual(self.resumes[0]["result"]["scene_generation"], 9)
        self.assertEqual(self.fence()["status"], "completed")

    def test_potion_rejection_returns_same_scene_without_second_submission(self):
        self.configure_potion()
        self.after["script"]["return_reason"] = "rejected"
        self.response = {"ok": False, "error": {"code": "pet_potion_rejected", "details": {"script_id": "cd" * 16}}}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)
        self.assertEqual(self.resumes[0]["result"]["status"], "rejected")

    def configure_wear(self, status="equipped", completed=2):
        positions = {str(1812000 + i): -(i + 22) for i in range(7)}
        positions.update({"1812007": 15, "1802006": 5})
        batch = {"pet_id": 5000015, "instance": 73, "manifest": "1812007:15;1802006:5;"}
        self.handoff["origin"] = {"x": -922, "y": -149, "hp": 412}
        self.handoff["operation"] = {"kind": "pet_wear_set", "item_id": 1812007, "slot": 15, **batch}
        self.handoff["resume"] = {
            "kind": "pet",
            "purchase": True,
            "startup": {
                "phase": "pet_wear_set",
                "pet_id": 5000015,
                "instance": "73",
                "worn": 7,
                "positions": positions,
                "character_id": 7,
                "resume_only": True,
            },
        }
        self.response["data"] = {"status": status, "character_id": 7, "completed": completed, **batch}

    def test_one_wear_dispatch_per_manifest_including_negative_field_coordinates(self):
        self.configure_wear()
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(
            self.actions,
            [
                [
                    "pet",
                    "wear-set",
                    "--manifest",
                    "1812007:15;1802006:5;",
                    "--pet-id",
                    "5000015",
                    "--pet-instance",
                    "73",
                    "--origin",
                    "-922",
                    "-149",
                    "412",
                ]
            ],
        )
        self.assertEqual(self.resumes[0]["result"]["completed"], 2)
        self.assertEqual(self.fence()["step"], "agent:equipped")

    def test_wear_window_rejection_returns_cause_without_replaying(self):
        self.configure_wear()
        self.response = {"ok": False, "error": {"code": "pet_wear_rejected", "details": {"cause": "window_changed"}}}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.resumes[0]["result"]["cause"], "window_changed")
        self.assertEqual(self.resumes[0]["result"]["reason"], "pet_wear_rejected")
        self.assertFalse(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)

    def test_partial_wear_only_accepts_existing_pet_and_matching_progress(self):
        self.configure_wear(completed=1)
        batch = {"pet_id": 5000041, "manifest": "1812000:1;"}
        self.handoff["operation"].update(item_id=1812000, slot=1, **batch)
        self.response["data"].update(set_complete=False, **batch)
        startup = self.handoff["resume"]["startup"]
        startup.update(pet_id=5000041, positions={"1812000": 1}, worn=0)
        for changes in (
            {"worn": 1}, {"worn": False}, {"resume_only": False}, {"positions": {"1812000": 2}},
            {"positions": {"1812000": 1, "1812001": 1}}, {"positions": {"1812000": 1, "1812001": 2}},
        ):
            with self.subTest(changes=changes), patch.dict(startup, changes):
                self.wake.write_text(SESSION + "\n")
                self.assertTrue(poll(self.supervisor))
                self.assertFalse(self.actions)
        self.wake.write_text(SESSION + "\n")
        self.assertTrue(poll(self.supervisor))
        self.assertEqual([a[:4] for a in self.actions], [["pet", "wear-set", "--manifest", "1812000:1;"]])
        self.assertFalse(self.resumes[0]["result"]["set_complete"])

    def test_wear_unknown_window_change_returns_to_lua_for_observation(self):
        self.configure_wear()
        self.response = {"ok": False, "error": {"code": "pet_wear_unconfirmed", "details": {"cause": "window_changed"}}}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.resumes[0]["result"]["status"], "unconfirmed")
        self.assertEqual(self.resumes[0]["result"]["reason"], "pet_wear_unconfirmed")
        self.assertFalse(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)

    def test_confirmed_interruption_returns_progress_to_lua_once(self):
        self.configure_wear("interrupted", 1)
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.resumes[0]["result"]["completed"], 1)
        self.assertEqual(self.resumes[0]["result"]["status"], "interrupted")
        self.assertEqual(self.fence()["status"], "completed")
        self.assertFalse(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)

    def test_wear_changed_scene_before_dispatch_returns_the_original_batch_without_clicking(self):
        self.configure_wear()
        self.state.update(scene_generation=7, map_id=200)
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions)
        self.assertEqual(self.resumes[0]["resume"], self.handoff["resume"])
        self.assertEqual(self.resumes[0]["result"], {
            **self.response["data"], "ok": True, "status": "interrupted", "completed": 0,
            "map_id": 200, "scene_generation": 7,
        })

    def test_expired_wear_does_not_click_or_discard_the_pending_batch(self):
        self.configure_wear()
        self.state.update(scene_generation=7, map_id=200)
        self.supervisor.now_ms = lambda: self.handoff["created_ms"] + 30_001
        self.assertTrue(self.supervisor.poll_once())
        if self.supervisor.pending_idle:
            self.assertTrue(self.supervisor.poll_once())
        self.assertFalse(self.actions or self.idle)
        self.assertEqual(self.resumes[0]["resume"], self.handoff["resume"])
        self.assertEqual(self.resumes[0]["result"]["status"], "interrupted")

    def test_wear_loading_during_preflight_waits_only_to_resume(self):
        self.configure_wear()
        loading = dict(self.state, ready=False, character=None, map_id=None)
        self.bridge_view.side_effect = [loading, loading, dict(self.state, scene_generation=7, map_id=200)]
        self.supervisor.sleep = lambda _: None
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions or self.idle)
        self.assertEqual(self.resumes[0]["result"]["map_id"], 200)
        self.assertEqual(self.resumes[0]["result"]["status"], "interrupted")

    def test_interrupted_before_first_click_returns_to_lua_on_reentering_the_map(self):
        self.configure_wear("interrupted", 0)
        self.after["scene_generation"] = 9
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.resumes[0]["result"]["scene_generation"], 9)
        self.assertEqual(self.fence()["step"], "agent:interrupted")
        self.assertFalse(self.supervisor.control_lease_path.exists())

    def test_wear_unconfirmed_survives_long_load_without_replaying_clicks(self):
        self.configure_wear()
        self.response = {"ok": False, "error": {"code": "pet_wear_unconfirmed", "details": {"cause": "loading"}}}
        self.after.update(ready=False, character=None, map_id=None, scene_generation=7)
        self.supervisor.sleep = lambda _: None
        self.assertTrue(self.supervisor.poll_once())
        self.assertFalse(self.resumes or self.idle)
        self.assertFalse(self.supervisor.control_lease_path.exists())
        self.state.update(ready=True, character={"id": 7}, map_id=200)
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.resumes[0]["result"], {
            "ok": False, "status": "unconfirmed", "reason": "pet_wear_unconfirmed", "cause": "loading",
            "scene_generation": 7, "map_id": 200,
        })
        self.assertFalse(self.supervisor.poll_once())
        self.assertEqual(len(self.actions), 1)

    def test_wear_resume_rechecks_scene_at_script_start_without_losing_progress(self):
        self.configure_wear("interrupted", 1)
        contexts = []

        def runner(args, timeout):
            if args == ["script", "start"]:
                self.state.update(scene_generation=8, map_id=300)
                runtime = SimpleNamespace(run_id="run", character_id=7)
                with patch("beidou_pilot.backend.load_runtime", return_value=runtime):
                    backend = Backend(self.supervisor.client_root)
                contexts.append(_handoff_context(backend, self.state, None))
            return self.run_cli(args, timeout)

        self.supervisor.runner = runner
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(contexts[0]["agent_resume"]["result"], {
            **self.response["data"], "ok": True, "scene_generation": 8, "map_id": 300,
        })
        self.assertEqual(len(self.actions), 1)

    def test_wear_does_not_resume_as_another_character_after_map_change(self):
        self.configure_wear()
        self.after.update(scene_generation=7, map_id=200, character={"id": 8})
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.resumes or self.idle)
        self.assertEqual(len(self.actions), 1)

    def test_wear_waits_for_release_then_rechecks_only_unsubmitted_start(self):
        self.configure_wear()
        self.after.update(scene_generation=7, map_id=200, held_keys=[38])
        attempts = []

        def runner(args, timeout):
            if args == ["script", "start"]:
                self.assertFalse(self.state["held_keys"])
                attempts.append(json.loads(os.environ["BEIDOU_AGENT_RESUME"])["result"]["map_id"])
                if len(attempts) == 1:
                    self.state.update(scene_generation=8, map_id=300)
                    return {"ok": False, "error": {"code": "bridge_not_ready", "details": {"script_submitted": False}}}
            return self.run_cli(args, timeout)

        self.supervisor.runner = runner
        self.supervisor.sleep = lambda _: self.state.update(held_keys=[])
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(attempts, [200, 300])
        self.assertEqual(self.resumes[0]["result"]["status"], "equipped")
        self.assertEqual(len(self.actions), 1)

    def test_wear_cannot_skip_unconfirmed_tail_or_replay_uncertain_click(self):
        self.configure_wear("equipped", 1)
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.resumes)
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertFalse(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)

    def test_wear_requires_original_slots_and_landing_before_dispatch(self):
        self.configure_wear()
        self.handoff["resume"]["startup"]["positions"]["1802006"] = 6
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions)
        self.assertFalse(self.resumes)

    def test_wear_missing_landing_is_not_sent(self):
        self.configure_wear()
        del self.handoff["origin"]
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions)

    def configure_set(self):
        items = [5000015, *range(1812000, 1812008), 1802006]
        sns = [60000002, 60100000, 60100004, 60100036, 60100038, 60100041, 60100042, 60100040, 60100064, 60100006]
        manifest = "".join(f"{item}:{sn}:0;" for item, sn in zip(items, sns))
        self.handoff["operation"] = {"kind": "pet_set_login", "manifest": manifest}
        self.handoff["resume"] = {
            "kind": "pet",
            "purchase": True,
            "startup": {"character_id": 7, "pet_id": 5000015, "phase": "pet_set_login", "manifest": manifest},
        }
        self.response["data"] = {
            "character_id": 7,
            "status": "delivered_set",
            "credit": 10000,
            "credit_after": 0,
            "manifest": manifest.replace(":0;", ":1000;"),
            "items": [
                dict(item_id=item, sn=sn, price=1000, credit_after=9000 - 1000 * i, instance=str(i + 1), slot=i or 1)
                for i, (item, sn) in enumerate(zip(items, sns))
            ],
        }
        self.after = {"scene_generation": 9}

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_one_set_runs_once_and_preserves_each_receipt(self):
        self.configure_set()
        self.assertTrue(self.supervisor.poll_once())
        self.wake.write_text(SESSION + "\n")
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.actions, [["pet", "login-buy-set", "--manifest", self.handoff["operation"]["manifest"]]])
        (resume,) = self.resumes
        self.assertEqual(resume["character_id"], 7)
        self.assertEqual(resume["operation"], self.handoff["operation"])
        self.assertEqual(resume["result"]["items"], self.response["data"]["items"])
        self.assertEqual(resume["result"]["credit_after"], 0)
        self.assertEqual(resume["result"]["scene_generation"], 9)
        self.assertFalse(self.supervisor.control_lease_path.exists())

    def test_no_checkout_if_preset_mismatches(self):
        self.configure_set()
        self.handoff["resume"]["startup"]["pet_id"] = 5000000
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions)

    def test_unknown_set_delivery_not_replayed(self):
        self.configure_set()
        self.response["data"]["items"][3]["credit_after"] += 1
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.resumes)
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertEqual(len(self.actions), 1)

    def test_pet_purchase_unconfirmed_waits_for_return_without_rebuying(self):
        self.configure_set()
        self.supervisor.sleep = lambda _: None
        self.response = {"ok": False, "error": {"code": "pet_purchase_unconfirmed",
                         "details": {"cause": "cashshop_notice_not_dismissed"}}}
        self.assertTrue(self.supervisor.poll_once())
        page = {"grid_count": 1, "modal_count": 0, "notice_count": 1}
        with patch("beidou_pilot.cashshop.read_cashshop", side_effect=[
            ClientError("native_observation_timeout", "暂缺"), page, page,
        ]):
            self.assertFalse(self.supervisor.poll_once())
            self.assertFalse(self.supervisor.poll_once())
            self.assertTrue(self.supervisor.control_lease_path.exists())
            page.update(grid_count=0, notice_count=0)
            self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["resident"])
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertFalse(self.resumes or self.supervisor.control_lease_path.exists())
        self.assertEqual(len(self.actions), 1)

    def test_claim_passes_cash_balance(self):
        self.handoff["operation"] = {"kind": "claim_newbie"}
        self.response["data"] = {"status": "claimed", "character_id": 7, "request_id": SESSION, "cash_after": 20100}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [["quick", "claim", "newbie", "--request-id", SESSION]])
        self.assertEqual(self.resumes[0]["result"]["cash_after"], 20100)

    def test_pet_check_requires_the_same_slot_and_actor(self):
        self.handoff["operation"] = {"kind": "pet_check", "item_id": 5000003, "slot": 1}
        self.handoff["resume"] = {"kind": "pet"}
        self.response["data"] = {"status": "stored", "character_id": 7, "slot": 1, "item_id": 5000003}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [["pet", "check", "5000003", "--slot", "1"]])
        self.assertEqual(self.resumes[0]["result"]["status"], "stored")

    def test_summon_preserves_original_instance_and_pre_click_refusal(self):
        self.handoff["operation"] = {"kind": "pet_summon", "item_id": 5000003, "slot": 2}
        self.handoff["resume"] = {
            "kind": "pet",
            "login_pet": {"character_id": 7, "slot": 2, "item_id": 5000003, "instance": "6"},
        }
        self.response = {"ok": False, "error": {"code": "pet_slot_unavailable", "details": {"cause": "cash_tab"}}}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.actions, [["pet", "summon", "5000003", "--slot", "2", "--pet-instance", "6"]])
        self.assertEqual(self.resumes[0]["result"]["status"], "rejected")
        self.assertEqual(self.resumes[0]["result"]["cause"], "cash_tab")

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_stale_teleport_before_character_sample_returns_only_to_idle(self):
        self.move()
        self.after = {}
        self.response["data"] = {"request_id": SESSION, "status": "rejected", "reason": "stale_bridge_state"}
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.fence()["step"], "agent:rejected")
        self.assertFalse(self.supervisor.control_lease_path.exists())
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["teleport"])
        self.assertFalse(self.resumes)
        self.assertEqual(len(self.actions), 1)

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_teleport_requires_new_scene(self):
        self.handoff["operation"] = {"kind": "teleport", "destination": 200}
        self.response["data"] = {"status": "arrived", "character_id": 7, "request_id": SESSION, "map_id": 200}
        self.after = {"scene_generation": 7, "map_id": 200}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(
            self.actions, [["quick", "teleport", "apply", "--destination", "200", "--request-id", SESSION]]
        )
        self.assertEqual(self.resumes[0]["result"]["scene_generation"], 7)

    def test_interrupted_automatic_supply_hands_off_only_hunt_without_resending_travel(self):
        hunt = {"request_id": "chat_1_2_3_4", "character_id": 7, "map_id": 101000000,
                "management": "hunt,restock:0:" + "a" * 16, "skill_id": 123, "mob_ids": "12,34", "avoid_damage": True}
        self.handoff.update(operation={"kind": "teleport", "destination": 200},
                            restart_hunt=hunt,
                            resume={"kind": "supply", "auto": True, "previous": {"kind": "hunt"}})
        self.response["data"] = {"request_id": SESSION, "character_id": 7, "status": "rejected", "reason": "dialog_changed"}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.fence()["status"], "completed")
        self.assertEqual((self.supervisor.client_root / "state/workflow-restart.request").read_text(), "run\n")
        self.assertEqual(json.loads((self.supervisor.client_root / "state/workflow-hunt.json").read_text()),
                         {"run_id": "run", "session": SESSION, "restart_hunt": hunt})
        self.assertFalse(self.supervisor.control_lease_path.exists())
        self.assertFalse(self.resumes or self.idle)
        self.assertEqual(len(self.actions), 1)

    def test_disabled_follow_teleport_returns_rejection_and_releases_lease(self):
        self.handoff.update(operation={"kind": "teleport", "destination": 101000000}, resume={"kind": "follow_travel"})
        (self.supervisor.bot_root / "management.state").write_text("manage_party=1\nmanage_travel=1\n")
        with patch("beidou_pilot.backend.load_runtime"):
            backend = Backend(self.supervisor.client_root)

        def run(args, timeout):
            if args[0] == "quick":
                self.actions.append(args)
                return {"ok": True, "data": dispatch(backend, parser().parse_args(args))}
            return self.run_cli(args, timeout)

        self.supervisor.runner = run
        with patch.object(BridgeClient, "snapshot", return_value=self.state), patch.object(Backend, "read") as read:
            self.assertTrue(poll(self.supervisor))
            read.assert_not_called()
        self.assertEqual(len(self.actions), 1)
        self.assertEqual(self.fence()["status"], "completed")
        self.assertFalse(self.supervisor.control_lease_path.exists())
        (resume,) = self.resumes
        self.assertEqual(resume["resume"], self.handoff["resume"])
        self.assertEqual(resume["result"]["status"], "rejected")
        self.assertEqual(resume["result"]["reason"], "management_disabled")

    def test_disabled_teleport_without_verified_character_still_retains_lease(self):
        self.handoff.update(operation={"kind": "teleport", "destination": 101000000}, resume={"kind": "follow_travel"})
        self.response["data"] = {"request_id": SESSION, "status": "rejected", "reason": "management_disabled"}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertTrue(self.supervisor.control_lease_path.exists())
        self.assertFalse(self.resumes)

    def test_pre_dispatch_rejection_returns_to_lua(self):
        self.response = {"ok": False, "error": {"code": "shop_quote_changed"}}
        self.assertTrue(poll(self.supervisor))
        result = self.resumes[0]["result"]
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "shop_quote_changed")

    def test_lost_next_quote_does_not_erase_completed_purchase(self):
        self.shop_view.side_effect = ClientError("invalid_response", "报价缺失")
        self.assertTrue(poll(self.supervisor))
        result = self.resumes[0]["result"]
        self.assertTrue(result["ok"])
        self.assertIn("shop_error", result)
        self.assertNotIn("shop", result)
        self.assertEqual(result["quantity_after"], 800)

    def test_failed_restart_does_not_reopen_the_transaction(self):
        def failed_start(args, timeout):
            if args == ["script", "start"]:
                raise SupplySupervisorError("启动未确认", uncertain=True)
            return self.run_cli(args, timeout)

        self.supervisor.runner = failed_start
        os.environ.pop("BEIDOU_AGENT_RESUME", None)
        self.assertTrue(poll(self.supervisor))
        self.assertNotIn("BEIDOU_AGENT_RESUME", os.environ)
        self.assertEqual(self.fence()["status"], "completed")
        self.wake.write_text(SESSION + "\n")
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)

    def test_confirmed_teleport_waits_only_for_fresh_arrival_observation(self):
        self.move()
        self.supervisor.sleep = lambda _: None
        pending = [
            ClientError("stale_bridge_state", "过期"),
            dict(self.state, ready=False, map_id=None, character=None),
        ]

        def observe(_):
            if self.actions and pending:
                result = pending.pop(0)
                if isinstance(result, Exception):
                    raise result
                return result
            return self.state

        self.bridge_view.side_effect = observe
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(pending)
        self.assertEqual(len(self.actions), 1)
        self.assertEqual(self.resumes[0]["result"]["map_id"], 200)

    def test_blocked_teleport_resumes_for_replanning_at_origin(self):
        self.move()
        self.after = {}
        self.response["data"] = {"status": "blocked", "destination": 200, "character_id": 7, "request_id": SESSION}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.fence()["step"], "agent:blocked")
        self.assertEqual(self.resumes[0]["result"], {
            "ok": False, "status": "blocked", "reason": "teleport_blocked", "map_id": 100, "scene_generation": 6,
        })
        self.assertEqual(len(self.actions), 1)

    def test_unconfirmed_arrival_rejects_old_move_but_allows_fresh_idle(self):
        result = self.move()
        self.response["data"].update(status="unknown", destination=200, reason="arrival_not_confirmed")
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(result.read_text(), "rejected=agent_handoff_failed\n")
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertFalse(self.supervisor.control_lease_path.exists())
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["teleport"])
        self.assertFalse(self.resumes)
        self.assertFalse(self.supervisor.poll_once())
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertEqual(len(self.actions), 1)

    def test_confirmed_teleport_rechecks_unsubmitted_start_before_idle(self):
        result = self.move()
        self.supervisor.sleep = lambda _: None
        attempts = []

        def stale_start(args, timeout):
            if args == ["script", "start"] and "BEIDOU_AGENT_RESUME" in os.environ:
                attempts.append(json.loads(os.environ["BEIDOU_AGENT_RESUME"]))
                return {"ok": False, "error": {"code": "stale_bridge_state", "details": {"script_submitted": False}}}
            return self.run_cli(args, timeout)

        self.supervisor.runner = stale_start
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(len(attempts), 3)
        self.assertEqual(attempts[0], attempts[-1])
        self.assertEqual(result.read_text(), "rejected=agent_handoff_failed\n")
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["teleport"])
        self.assertEqual(self.fence()["status"], "completed")
        self.assertEqual(len(self.actions), 1)

    def test_teleport_published_start_with_a_late_reply_does_not_reject_the_original_move(self):
        result = self.move()
        starts = []

        def late_start(args, timeout):
            if args == ["script", "start"]:
                starts.append(args)
                return {"ok": False, "error": {"code": "bridge_timeout", "details": {"script_submitted": True}}}
            return self.run_cli(args, timeout)

        self.supervisor.runner = late_start
        self.assertTrue(self.supervisor.poll_once())
        self.assertFalse(self.supervisor.poll_once())
        self.assertFalse(result.exists())
        self.assertEqual((len(starts), len(self.actions)), (1, 1))

    def test_teleport_ambiguous_start_never_issues_an_idle_start(self):
        result = self.move()
        starts = []

        def unknown_start(args, timeout):
            if args == ["script", "start"]:
                starts.append(args)
                return {"ok": False, "error": {"code": "stale_bridge_state"}}
            return self.run_cli(args, timeout)

        self.supervisor.runner = unknown_start
        self.assertTrue(self.supervisor.poll_once())
        self.assertFalse(self.supervisor.poll_once())
        self.assertFalse(result.exists())
        self.assertEqual((len(starts), len(self.actions)), (1, 1))

    def test_delayed_idle_never_takes_over_a_changed_command(self):
        self.move()
        self.response["data"].update(status="unknown", destination=200)
        self.assertTrue(self.supervisor.poll_once())
        self.state["command"] = {"id": "another", "status": "completed", "reason": "script_returned"}
        self.assertFalse(self.supervisor.poll_once())
        self.assertIsNone(self.supervisor.pending_idle)
        self.assertFalse(self.idle or self.resumes)

    def test_arrival_with_another_character_is_not_a_transient(self):
        self.move()
        self.after.update(ready=False, map_id=None, character={"id": 8})
        self.supervisor.sleep = lambda _: self.fail("角色改变时不能等待")
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)
        self.assertIn("角色已变化", self.fence()["message"])
        self.assertFalse(self.resumes)

    def test_arrival_observation_expires_without_clicking_again(self):
        self.move()
        self.after.update(ready=False, map_id=None)
        self.supervisor.sleep = lambda _: None
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertFalse(self.resumes)

    def test_teleport_report_alone_does_not_confirm_a_new_scene(self):
        self.handoff["operation"] = {"kind": "teleport", "destination": 200}
        self.response["data"] = {"status": "arrived", "character_id": 7, "request_id": SESSION, "map_id": 200}
        self.after = {"map_id": 200}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertFalse(self.resumes)

    def test_ambiguous_claim_never_requests_a_second_claim(self):
        self.handoff["operation"] = {"kind": "claim_newbie"}
        self.response["data"] = {"status": "unknown", "character_id": 7, "request_id": SESSION}
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertFalse(self.resumes)

    def test_post_dispatch_receipt_must_use_same_scene(self):
        self.response["data"]["scene_generation"] += 1
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertFalse(self.resumes)

    def test_unknown_never_replays_or_resumes(self):
        self.response = {"ok": False, "error": {"code": "shop_trade_not_confirmed"}}
        self.assertTrue(poll(self.supervisor))
        self.assertTrue(self.supervisor.control_lease_path.exists())
        self.assertEqual(self.fence()["status"], "unknown")
        self.wake.write_text(SESSION + "\n")
        self.assertTrue(poll(self.supervisor))
        self.assertEqual(len(self.actions), 1)
        self.assertFalse(self.resumes)

    def test_unknown_group_waits_for_clear_input_without_replaying_trade(self):
        self.supervisor.sleep = lambda _: None
        self.response = {"ok": False, "error": {"code": "shop_trade_not_confirmed"}}
        self.assertTrue(self.supervisor.poll_once())
        pending = self.supervisor.bridge_lock_path.parent / "shop-action.txt"
        pending.touch()
        self.assertFalse(self.supervisor.poll_once())
        pending.unlink()
        self.shop["busy"] = True
        self.assertFalse(self.supervisor.poll_once())
        self.shop["busy"] = False
        self.state["held_keys"] = [38]
        self.assertFalse(self.supervisor.poll_once())
        self.assertTrue(self.supervisor.control_lease_path.exists())
        self.state["held_keys"] = []
        self.assertTrue(self.supervisor.poll_once())
        self.assertFalse(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["resident"])
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertFalse(self.resumes or self.supervisor.control_lease_path.exists())
        self.assertEqual(len(self.actions), 1)

    def test_unknown_group_cannot_replace_another_lease(self):
        self.response = SupplySupervisorError("timeout", uncertain=True)
        self.assertTrue(self.supervisor.poll_once())
        lease = self.supervisor.control_lease_path
        replacement = json.dumps(dict(json.loads(lease.read_text()), token="other"))
        lease.write_text(replacement)
        self.assertFalse(self.supervisor.poll_once())
        self.assertFalse(self.idle or self.resumes)
        self.assertEqual(lease.read_text(), replacement)

    def busy_shop(self, code):
        with patch("beidou_pilot.backend.load_runtime"):
            backend = Backend(self.supervisor.client_root)
        observer = self.enterContext(patch("beidou_pilot.backend.NativeObserver"))
        observer.return_value.observe.side_effect = ClientError(code, "读取商店失败")
        self.shop_view.side_effect = lambda _, groups: backend.read("shop")

    def test_busy_native_shop_before_close_only_recovers_idle(self):
        self.handoff["operation"] = {"kind": "shop_close", "npc_id": 123}
        self.busy_shop("native_observation_busy")
        self.assertTrue(self.supervisor.poll_once())
        self.assertFalse(self.wake.exists())
        self.shop_view.side_effect = self.read_shop
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["shop_close"])
        self.assertFalse(self.actions or self.resumes)

    def test_busy_native_shop_during_unknown_trade_keeps_recovery(self):
        self.supervisor.sleep = lambda _: None
        self.response = SupplySupervisorError("timeout", uncertain=True)
        self.assertTrue(self.supervisor.poll_once())
        self.busy_shop("native_observation_busy")
        self.assertFalse(self.supervisor.poll_once())
        self.assertTrue(self.supervisor.control_lease_path.exists())
        self.shop_view.side_effect = self.read_shop
        self.assertTrue(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["resident"])
        self.assertEqual(len(self.actions), 1)
        self.assertEqual(self.fence()["status"], "unknown")
        self.assertFalse(self.supervisor.control_lease_path.exists())

    def test_wrapped_shop_identity_error_is_not_retried(self):
        self.response = SupplySupervisorError("timeout", uncertain=True)
        self.assertTrue(self.supervisor.poll_once())
        self.busy_shop("bridge_session_mismatch")
        self.assertFalse(self.supervisor.poll_once())
        self.assertIsNone(self.supervisor.pending_idle)
        self.assertTrue(self.supervisor.control_lease_path.exists())
        self.assertFalse(self.idle or self.resumes)

    def reject_idle_start(self):
        self.supervisor.sleep = lambda _: None
        self.response = SupplySupervisorError("timeout", uncertain=True)
        self.assertTrue(self.supervisor.poll_once())
        command = {"id": "cd" * 16, "status": "rejected", "reason": "invalid_or_stale_command"}

        def reject(args, timeout):
            self.assertEqual(args, ["script", "start"])
            self.state["command"] = command
            return {"ok": False, "error": {"code": "bridge_command_rejected", "details": {
                "script_submitted": True, "script_admitted": False,
                "request_id": command["id"], "reason": command["reason"],
            }}}

        self.supervisor.runner = reject
        self.assertFalse(self.supervisor.poll_once())
        self.assertTrue(self.supervisor.control_lease_path.exists())
        self.supervisor.runner = self.run_cli

    def test_retained_lease_rechecks_exact_rejected_idle_command(self):
        self.reject_idle_start()
        self.assertTrue(self.supervisor.poll_once())
        self.assertFalse(self.supervisor.poll_once())
        self.assertEqual(self.idle, ["resident"])
        self.assertEqual(len(self.actions), 1)
        self.assertFalse(self.supervisor.control_lease_path.exists())

    def test_retained_lease_never_restarts_for_someone_elses_rejection(self):
        self.reject_idle_start()
        self.state["command"]["id"] = "ef" * 16
        self.assertFalse(self.supervisor.poll_once())
        self.assertFalse(self.idle or self.resumes)
        self.assertTrue(self.supervisor.control_lease_path.exists())

    def test_unknown_group_never_retries_a_missing_start_receipt(self):
        self.response = SupplySupervisorError("timeout", uncertain=True)
        self.assertTrue(self.supervisor.poll_once())
        starts = []

        def run(args, timeout):
            starts.append(args)
            raise SupplySupervisorError("start timeout", uncertain=True)

        self.supervisor.runner = run
        self.assertFalse(self.supervisor.poll_once())
        self.assertFalse(self.supervisor.poll_once())
        self.assertEqual(starts, [["script", "start"]])
        self.assertEqual(len(self.actions), 1)
        self.assertEqual(self.fence()["status"], "unknown")

    def test_unconfirmed_executors_only_release_lease_after_matching_successor(self):
        self.supervisor.sleep = lambda _: None
        self.response = SupplySupervisorError("timeout", uncertain=True)
        self.assertTrue(self.supervisor.poll_once())
        session = "cd" * 16
        starts = []

        def run(args, timeout):
            starts.append(args)
            return {"ok": False, "error": {"code": "bot_sessions_unconfirmed", "details": {
                "script_submitted": True, "script_id": session,
            }}}

        self.supervisor.runner = run
        self.assertFalse(self.supervisor.poll_once())
        self.assertFalse(self.supervisor.poll_once())
        self.assertTrue(self.supervisor.control_lease_path.exists())
        manager = dict(self.controller, id=session, status="running", control_released=False)
        self.state.update(script=manager, character_id=7)
        self.state["scripts"].append(manager)
        with patch.dict(manager, id="ef" * 16):
            self.assertFalse(self.supervisor.poll_once())
            self.assertTrue(self.supervisor.control_lease_path.exists())
        self.assertTrue(self.supervisor.poll_once())
        self.assertFalse(self.supervisor.control_lease_path.exists())
        self.assertEqual(starts, [["script", "start"]])
        self.assertEqual(len(self.actions), 1)
        self.assertEqual(self.fence()["status"], "unknown")

    def test_interrupted_write_retains_lease(self):
        self.response = SupplySupervisorError("timeout", uncertain=True)
        self.assertTrue(poll(self.supervisor))
        self.assertTrue(self.supervisor.control_lease_path.exists())
        self.assertFalse(self.resumes)

    def test_manual_stop_after_dispatch_prevents_restart(self):
        self.after = {"command": {"status": "completed", "reason": "stopped"}}
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.resumes)

    def test_only_fresh_released_manager_may_request_an_operation(self):
        for target, changes in (
            (self.controller, {"reason": "stopped"}),
            (self.controller, {"status": "cancelled"}),
            (self.controller, {"return_reason": "user_stop"}),
            (self.controller, {"modules": []}),
            (self.controller, {"module_root": "/work/scripts"}),
            (self.controller, {"id": "a" * 32}),
            (self.state["scripts"][1], {"control_released": False}),
            (self.state, {"held_keys": [38]}),
            (self.state, {"character": {"id": 8}}),
            (self.state, {"run_id": "stale"}),
            (self.state, {"instance_id": "different"}),
            (self.state, {"scene_generation": 7}),
            (self.state, {"map_id": 101}),
            (self.handoff, {"created_ms": 0}),
            (self.handoff, {"resume": {"goal": {"__truncated": True}}}),
            (self.handoff, {"resume": {"goal": "[depth limit]"}}),
            (self.handoff, {"done": False}),
            (self.handoff, {"operation": {**BUY_GROUP, "cost": True}}),
            (self.handoff, {"operation": {**BUY_GROUP, "extra": "--unknown"}}),
            (self.handoff, {"operation": {"kind": "sell"}}),
        ):
            with self.subTest(changes=changes), patch.dict(target, changes):
                self.wake.write_text(SESSION + "\n")
                self.assertTrue(poll(self.supervisor))
                self.assertFalse(self.actions)
                self.assertFalse(self.resumes)
                self.assertFalse(self.supervisor.control_lease_path.exists())

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_live_chat_wait_processes_agent_operation_and_reads_supply_result(self):
        self.supervisor.consume_slots = True
        request = SupplyRequest("supply-1", "chat", self.supervisor.now_ms(), "run", "instance", 7)
        self.handoff["resume"] = {"kind": "supply", "id": request.request_id}
        event = {"type": "agent/supply", "data": {"request_id": request.request_id, "status": "complete"}}
        (self.supervisor.bot_root / "events.jsonl").write_text(json.dumps(event))
        result, _ = self.supervisor._await_supply(request, timeout=0)
        self.assertEqual(result, "complete")
        self.assertEqual(self.resumes[0]["result"]["status"], "bought_group")

    def test_file_is_not_an_action_and_unknown_partition_never_dispatches(self):
        with patch.dict(os.environ):
            os.environ.pop("BEIDOU_WORKBENCH_ENV")
            self.assertFalse(poll(self.supervisor))
            os.environ["BEIDOU_WORKBENCH_ENV"] = "unknown"
            self.assertFalse(poll(self.supervisor))
            self.assertTrue(self.wake.exists())
        self.wake.write_text(SESSION + "\nshop buy 2000001\n")
        self.assertTrue(poll(self.supervisor))
        self.assertFalse(self.actions)
        self.assertFalse(self.resumes)
