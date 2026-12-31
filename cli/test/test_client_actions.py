"""以实际输入锁、原生桥快照及邮箱文件核验服务端动作边界。"""

import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot.backend import Backend, ClientError
from beidou_pilot.client_actions import execute
from beidou_pilot.control import control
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

    def test_bound_bot_commands_confirm_acceptance_only(self):
        for kind, ttl, expected in (("follow", 0, "0"), ("status", 0, "0"), ("kpq", 0, "10"), ("kpq", 3600, "3600")):
            target = {"target": "同图玩家"} if kind == "follow" else {}
            with self.subTest(kind=kind, ttl=ttl):
                result = self.submit({"action": "bot", "kind": kind, "ttl": ttl, **target})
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

    def test_rejects_missing_identity_and_released_handoffs_without_writing(self):
        handoff = dict(
            self.manager,
            status="completed",
            control_released=True,
            reason="script_returned",
            return_reason="agent_handoff",
            return_value={"command_handoff": True, "character_id": 4},
        )
        request = {"action": "bot", "kind": "status", "ttl": 10}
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
        self.files.publish()
        with control(self.backend, "another"), self.assertRaises(ClientError) as error:
            execute(self.backend, request, self.fail)
        self.assertEqual(error.exception.code, "input_busy")
        self.assertFalse(list(self.queue.glob("*.cmd")))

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
                self.submit({"action": "bot", "kind": "status", "ttl": 10}, directory, content)
            self.assertEqual(error.exception.code, reason)
            self.assertEqual(error.exception.details["request_id"], self.fields["id"])
            self.assertEqual(len(list(self.queue.glob("*.cmd"))), index)

    def test_malformed_requests_never_reach_the_bridge(self):
        bot = {"action": "bot", "kind": "status", "ttl": 10}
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
            {"action": "hunt", "mapId": 1},
            {"action": "hunt", "mobIds": "1"},
            {"action": "hunt", "avoidDamage": 1},
            {**bot, "target": "someone"},
            {**bot, "kind": "kpq", "target": "someone"},
            {**move, "kind": "platform", "target": "0"},
            {**move, "target": "-x"},
            {**move, "target": "a\nkind=stop"},
            {**move, "avoidDamage": True, "skillId": 1, "proximityRange": 2001},
            {**combat, "objectIds": "7", "halfWidth": 100.5},
            {**combat, "mode": "area_single", "hpFloor": True},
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
