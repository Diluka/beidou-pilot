"""以实际输入锁、原生桥快照及邮箱文件核验服务端动作边界。"""

import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot.backend import Backend, ClientError
from beidou_pilot.client_actions import execute
from beidou_pilot.control import control
from beidou_pilot.control_lease import hold_workflow_lock
from .test_bridge import BridgeFiles, bot_controller_script, bot_session_scripts


class ClientActionsTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.files = BridgeFiles(root)
        self.enterContext(patch.dict(os.environ, self.files.environment, BEIDOU_WORKBENCH_ENV="dev"))
        self.backend = Backend(root)
        self.queue = root / "bot/queue"
        (self.queue / "done").mkdir(parents=True)
        (self.queue / "rejected").mkdir()
        package = r"Z:\opt\beidou-pilot\bot"
        self.manager = bot_controller_script("a" * 32, package)
        _, workers = bot_session_scripts(package)
        self.files.state["scripts"] = [self.manager, *workers]
        self.files.publish()
        self.clock = self.enterContext(patch("beidou_pilot.quick_actions.time"))
        self.clock.time_ns.return_value = 123000000

    def submit(self, request, directory="done", content=b"ok\n"):
        slot = len(list(self.queue.glob("*.cmd"))) + 1

        def reply(_):
            # 等待回执期间必须允许其它请求取得输入锁。
            with control(self.backend, "test"):
                lines = (self.queue / f"slot{slot}.cmd").read_text().splitlines()
                self.fields = dict(line.split("=", 1) for line in lines)
                self.assertEqual(len(self.fields), len(lines))
                self.assertRegex(self.fields["id"], r"^[a-f0-9]{32}$")
                (self.queue / directory / (self.fields["id"] if content else "other")).write_bytes(content or b"ok\n")

        self.clock.monotonic.side_effect = [0, 0, 0.1, 4]
        self.clock.sleep.side_effect = reply
        return execute(self.backend, request, self.fail)

    def test_gacha_validates_before_publication(self):
        for invalid in (
            {"count": 0},
            {"count": 101},
            {"count": 1.5},
            {"count": True},
            {"pool": 0},
            {"pool": 11},
            {"pool": "1"},
            {"count": None},
            {"itemId": 5451000},
        ):
            with self.subTest(invalid=invalid), self.assertRaises(ClientError) as raised:
                execute(self.backend, {"action": "gacha", **invalid}, self.fail)
            self.assertEqual(raised.exception.code, "usage")
        self.assertFalse(list(self.queue.glob("*.cmd")))

    def test_gacha_one_batch_progress_and_terminal_receipt(self):
        def respond(_):
            with control(self.backend, "test"):
                cmd = dict(line.split("=", 1) for line in (self.queue / "slot1.cmd").read_text().splitlines())
                self.assertEqual((cmd["source"], cmd["kind"], cmd["session_id"]), ("web", "gacha", self.manager["id"]))
                self.assertEqual((cmd["count"], cmd["pool"]), (str(count), str(pool)))
                job = cmd["id"]
                accepted = self.queue / "done" / job
                if not accepted.exists():
                    accepted.write_text("ok\n")
                    (self.queue.parent / "state.json").write_text(
                        json.dumps(
                            {
                                "maintenance": {"gacha": {"request_id": job, "drawn": 0}},
                            }
                        )
                    )
                else:
                    (self.queue / "move-results" / job).write_text(
                        json.dumps(
                            {
                                "request_id": job,
                                "status": status,
                                "drawn": drawn,
                                "remaining": 0,
                                "requested": count,
                                "pool": pool,
                                "prizes": "2044901;" * (drawn - unidentified),
                                "unidentified": unidentified,
                            }
                        )
                    )

        for request, count, pool, status, drawn, unidentified in (
            ({}, 1, 1, "completed", 1, 0),
            ({"count": 3}, 3, 1, "completed", 3, 1),
            ({"count": 100, "pool": 10}, 100, 10, "insufficient_tickets", 2, 0),
        ):
            progress = []
            with patch("beidou_pilot.gacha_request.time.sleep", side_effect=respond) as wait:
                result = execute(self.backend, {"action": "gacha", **request}, progress.append)
            self.assertEqual(wait.call_count, 2)
            self.assertEqual(len(progress), 1)
            self.assertEqual((result["status"], result["drawn"]), (status, drawn))
            self.assertEqual(result["awards"], f"2044901 ×{drawn - unidentified}")
            self.assertEqual(result["unidentified"], unidentified)
            self.assertEqual(len(list(self.queue.glob("*.cmd"))), 1)
            (self.queue / "slot1.cmd").unlink()

    def test_stopped_gacha_only_reports_confirmed_counts_without_retry(self):
        workflow = {"step": "ticket_draw", "attempts": 1, "reason": "inventory_unavailable"}

        def stop(_):
            cmd = dict(line.split("=", 1) for line in (self.queue / "slot1.cmd").read_text().splitlines())
            self.request_id = cmd["id"]
            (self.queue / "move-results" / self.request_id).write_text(
                json.dumps(
                    {
                        "request_id": self.request_id,
                        "pool": 4,
                        "requested": count,
                        "drawn": 1,
                        "remaining": 50,
                        "status": status,
                        "workflow": {**workflow, "message": "private"},
                    }
                )
            )

        for status, count, expected in (
            ("gacha_unconfirmed", 3, {"drawn": 1, "last_confirmed_tickets": 50, "workflow": workflow}),
            ("completed", 1, {}),  # 缺少奖品明细，不能显示为已确认一次。
        ):
            with (
                patch("beidou_pilot.gacha_request.time.sleep", side_effect=stop) as wait,
                self.assertRaises(ClientError) as error,
            ):
                execute(self.backend, {"action": "gacha", "pool": 4, "count": count}, self.fail)
            self.assertEqual(wait.call_count, 1)
            self.assertEqual(error.exception.code, "gacha_unconfirmed")
            self.assertEqual(error.exception.details, {"request_id": self.request_id, **expected})
            (self.queue / "slot1.cmd").unlink()

    def test_bound_bot_commands_confirm_acceptance_only(self):
        for kind, ttl, expected in (
            ("follow", 0, "0"),
            ("status", 0, "0"),
            ("kpq", 0, "10"),
            ("kpq", 3600, "3600"),
            ("lpq", 0, "10"),
            ("lpq", 3600, "3600"),
        ):
            target = {"target": "同图玩家"} if kind == "follow" else {}
            with self.subTest(kind=kind, ttl=ttl):
                result = self.submit(
                    {"action": "bot", "sessionId": self.manager["id"], "kind": kind, "ttl": ttl, **target}
                )
                self.assertEqual(result["status"], "accepted")
                self.assertTrue(result["message"])
                self.assertEqual(
                    self.fields,
                    {
                        "id": result["request_id"],
                        "kind": kind,
                        "source": "web",
                        "ttl": expected,
                        "session_id": self.manager["id"],
                        "character_id": "4",
                        "created_ms": "123",
                        **target,
                    },
                )

    def test_rejects_missing_identity_and_incomplete_handoffs_without_writing(self):
        handoff = dict(
            self.manager,
            status="completed",
            control_released=True,
            reason="script_returned",
            return_reason="agent_handoff",
            return_value={"command_handoff": True, "character_id": 4},
        )
        request = {"action": "bot", "sessionId": self.manager["id"], "kind": "status", "ttl": 10}
        for changes in (
            {"scripts": []},
            {"scripts": [handoff]},
            {"scripts": [self.manager, dict(self.manager, id="b" * 32)]},
            {"character": {**self.files.state["character"], "id": 7}},
            {"run_id": "another-run"},
        ):
            with self.subTest(changes=changes), patch.dict(self.files.state, changes), self.assertRaises(ClientError):
                self.files.publish()
                execute(self.backend, request, self.fail)
        self.assertFalse(list(self.queue.glob("*.cmd")))

    def test_existing_lease_and_handoff_allow_bounded_commands_without_input(self):
        previous = dict(
            self.manager,
            status="completed",
            control_released=True,
            reason="script_returned",
            return_reason="agent_handoff",
            return_value={"done": True, "command_handoff": True, "character_id": 4},
        )
        self.files.state["scripts"] = [previous]
        self.files.publish()
        lease = json.dumps(
            {
                "owner": "supply",
                "sender": "agent-operation",
                "token": "another",
                "request_id": previous["id"],
                "session_id": previous["id"],
                "run_id": self.files.state["run_id"],
                "instance_id": self.files.state["instance_id"],
            }
        )
        self.backend.paths.control_lease.write_text(lease)
        lock = self.backend.root / "state/maple-workflow.lock"
        lock.touch()
        status = {"action": "bot", "sessionId": previous["id"], "kind": "status", "ttl": 10}
        with self.assertRaises(ClientError):
            execute(self.backend, status, self.fail)
        self.assertFalse(list(self.queue.glob("*.cmd")))
        self.enterContext(hold_workflow_lock(lock))
        self.backend.paths.control_lease.write_text(json.dumps(dict(json.loads(lease), session_id="other")))
        with self.assertRaises(ClientError):
            execute(self.backend, status, self.fail)
        self.backend.paths.control_lease.write_text(lease)
        for index, kind in enumerate(("follow", "status", "kpq", "lpq"), 1):
            request = {
                "action": "bot",
                "sessionId": self.manager["id"],
                "kind": kind,
                "ttl": 10 if kind in ("kpq", "lpq") else 300,
            }
            if kind == "follow":
                request["target"] = "队长"
            result = execute(self.backend, request, self.fail)
            self.assertEqual(result["status"], "queued")
            lines = (self.queue / f"slot{index}.cmd").read_text().splitlines()
            fields = dict(line.split("=", 1) for line in lines)
            self.assertEqual((fields["session_id"], fields["id"]), (previous["id"], result["request_id"]))
            self.assertEqual(fields["ttl"], str(request["ttl"]))
        self.assertEqual(self.backend.paths.control_lease.read_text(), lease)
        with self.assertRaises(ClientError):
            execute(
                self.backend, {"action": "bot", "sessionId": self.manager["id"], "kind": "status", "ttl": 0}, self.fail
            )
        self.assertFalse((self.queue / "slot5.cmd").exists())
        self.clock.sleep.assert_not_called()

    def test_transition_and_receiver_recheck(self):
        request = {"action": "bot", "sessionId": self.manager["id"], "kind": "follow", "target": "队长", "ttl": 300}
        current = self.files.state
        for change in ({"scripts": [dict(self.manager, id="d" * 32)]}, {"character": {"id": 8}}, {"run_id": "other"}):
            with patch(
                "beidou_pilot.quick_mailbox.BridgeClient.snapshot", side_effect=[current, {**current, **change}]
            ):
                with self.assertRaises(ClientError):
                    execute(self.backend, request, self.fail)
        current.update(ready=False, map_id=None, position=None)
        self.files.publish()
        for blocked in (
            {**request, "ttl": 0},
            {"action": "bot", "sessionId": self.manager["id"], "kind": "kpq", "ttl": 10},
            {"action": "bot", "sessionId": self.manager["id"], "kind": "lpq", "ttl": 10},
        ):
            with self.assertRaises(ClientError):
                execute(self.backend, blocked, self.fail)
        self.assertFalse(list(self.queue.glob("*.cmd")))
        self.assertEqual(execute(self.backend, request, self.fail)["status"], "queued")

    def test_preflight_receiver_cannot_be_replaced_by_a_regular_restart(self):
        for ttl in (0, 300):
            with self.subTest(ttl=ttl), self.assertRaises(ClientError) as error:
                execute(
                    self.backend,
                    {"action": "bot", "kind": "follow", "sessionId": "d" * 32, "target": "队长", "ttl": ttl},
                    self.fail,
                )
            self.assertEqual(error.exception.code, "input_busy")
        self.assertFalse(list(self.queue.glob("*.cmd")))

    def test_handoff_between_samples_binds_only_the_direct_predecessor(self):
        request = {"action": "bot", "sessionId": self.manager["id"], "kind": "follow", "target": "队长", "ttl": 300}
        previous = dict(
            self.manager,
            status="completed",
            control_released=True,
            reason="script_returned",
            return_reason="reward_handoff",
            return_value={"done": True, "command_handoff": True, "session": self.manager["id"], "character_id": 4},
        )
        final = dict(self.files.state, scripts=[previous, dict(self.manager, id="d" * 32)])
        with patch("beidou_pilot.quick_mailbox.BridgeClient.snapshot", side_effect=[self.files.state, final]):
            result = execute(self.backend, request, self.fail)
        self.assertEqual(result["status"], "queued")
        self.assertIn(f"session_id={previous['id']}\n", (self.queue / "slot1.cmd").read_text())
        self.clock.sleep.assert_not_called()

    def test_only_matching_pending_command_can_confirm_queueing_after_timeout(self):
        request = {"action": "bot", "sessionId": self.manager["id"], "kind": "follow", "target": "队长", "ttl": 300}

        def defer(_):
            lines = (self.queue / "slot1.cmd").read_text().splitlines()
            fields = dict(line.split("=", 1) for line in lines)
            (self.queue.parent / "state.json").write_text(json.dumps({"pending_command_id": fields["id"]}))

        self.clock.monotonic.side_effect = [0, 0, 4, 0, 4]
        self.clock.sleep.side_effect = defer
        result = execute(self.backend, request, self.fail)
        self.assertEqual(result["status"], "queued")
        with self.assertRaises(ClientError) as error:
            execute(self.backend, request, self.fail)
        self.assertEqual(error.exception.code, "bot_not_confirmed")
        self.assertNotEqual(error.exception.details["request_id"], result["request_id"])

    def test_rejected_and_inconclusive_receipts_are_not_success_or_retried(self):
        for index, (directory, content, reason) in enumerate(
            (
                ("rejected", b"rejected=session_changed\n", "session_changed"),
                ("rejected", b"ok\n", "bot_not_confirmed"),
                ("done", b"rejected=expired\n", "bot_not_confirmed"),
                ("done", b"ok\nother\n", "bot_not_confirmed"),
                ("done", None, "bot_not_confirmed"),
            ),
            start=1,
        ):
            with self.subTest(content=content), self.assertRaises(ClientError) as error:
                self.submit(
                    {"action": "bot", "sessionId": self.manager["id"], "kind": "status", "ttl": 10}, directory, content
                )
            self.assertEqual(error.exception.code, reason)
            self.assertEqual(error.exception.details["request_id"], self.fields["id"])
            self.assertEqual(len(list(self.queue.glob("*.cmd"))), index)

    def test_malformed_requests_never_reach_the_bridge(self):
        bot = {"action": "bot", "sessionId": self.manager["id"], "kind": "status", "ttl": 10}
        combat = {"action": "combat", "mode": "objects", "halfWidth": 100, "halfHeight": 50}
        move = {"action": "move", "kind": "player", "target": "同图玩家"}
        requests = [
            {},
            {"action": []},
            {"action": "cli", "commandLine": "status"},
            {"action": "targets"},
            {"action": "supply", "path": "../../bot"},
            {"action": "revive", "args": []},
            {"action": "idle", "ifRequestId": None},
            {"action": "party", "targetId": 1},
            {"action": "party-leave", "sceneGeneration": 2**53, "partyGeneration": 1},
            {"action": "hunt", "skillId": 1, "areaSkillId": 1},
            {"action": "hunt", "mapId": -1},
            {"action": "hunt", "mobIds": "1"},
            {"action": "hunt", "avoidDamage": 1},
            {**bot, "target": "someone"},
            {**bot, "kind": "kpq", "target": "someone"},
            {**bot, "kind": "lpq", "target": "someone"},
            {**move, "kind": "platform", "target": "0"},
            {**move, "target": "-x"},
            {**move, "target": "a\nkind=stop"},
            {**move, "avoidDamage": True, "skillId": 1, "proximityRange": 2001},
            {**combat, "objectIds": "7", "halfWidth": 100.5},
            {**combat, "mode": "area_single", "avoidDamage": True},
            *({**combat, "objectIds": value} for value in ("9" * 5000, "7,0", "1\nkind=stop", "１", "4294967296")),
            *({**bot, "kind": kind} for kind in ("stop", "stay", "hunt", "follow", "status\nkind=stop")),
            *({**bot, "ttl": ttl} for ttl in (None, True, 1.5, -1, 3601)),
            *({**bot, "kind": "follow", "target": value} for value in ("", "a b", "x\r\nkind=stop", "x" * 65)),
        ]
        with patch("beidou_pilot.quick_mailbox.BridgeClient.snapshot") as observe:
            for request in requests:
                with self.subTest(request=request), self.assertRaises(ClientError):
                    execute(self.backend, request, self.fail)
            observe.assert_not_called()
        self.assertFalse(list(self.queue.glob("*.cmd")))
