"""客户端私有连接：用真实运行登记、输入锁和邮箱检查请求与进度。"""

import json
import os
from pathlib import Path
import socket
import tempfile
from threading import Thread
import time
import unittest
from unittest.mock import patch

from beidou_pilot.client_service import ClientHandler, ClientServer
from .test_bridge import BridgeFiles, bot_controller_script, bot_session_scripts


class ClientServiceTest(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.files = BridgeFiles(root)
        self.enterContext(
            patch.dict(
                os.environ,
                self.files.environment,
                CLIENT_ROOT=str(root),
                BEIDOU_WORKBENCH_ENV="dev",
                BEIDOU_BOT_ROOT=str(root / "bot"),
            )
        )
        self.identity = {
            "version": 1,
            "environment": "dev",
            "containerId": self.files.runtime["container_id"],
            "runId": self.files.runtime["run_id"],
            "image": self.files.runtime["image"],
            "characterId": 4,
        }
        self.queue = root / "bot/queue"
        for name in ("done", "rejected"):
            (self.queue / name).mkdir(parents=True)
        self.manager = "a" * 32
        package = r"Z:\opt\beidou-pilot\bot"
        _, workers = bot_session_scripts(package)
        self.files.state["scripts"] = [bot_controller_script(self.manager, package), *workers]
        self.files.publish()
        self.endpoint = str(root / "client.sock")
        server = self.enterContext(ClientServer(self.endpoint, ClientHandler))
        thread = Thread(target=server.serve_forever, args=(0.01,), daemon=True)
        thread.start()
        self.addCleanup(thread.join, 1)
        self.addCleanup(server.shutdown)

    def request(self, request, **identity):
        client = self.enterContext(socket.socket(socket.AF_UNIX))
        client.settimeout(3)
        client.connect(self.endpoint)
        client.sendall((json.dumps({**self.identity, **identity, "request": request}) + "\n").encode())
        return self.enterContext(client.makefile("rb"))

    def test_identity_and_protocol_rejected_before_publication(self):
        for key, value in self.identity.items():
            with self.subTest(field=key):
                stream = self.request({"action": "hunt"}, **{key: f"wrong-{value}"})
                self.assertFalse(json.loads(stream.readline())["ok"])
                self.assertEqual(stream.read(), b"")
        for action in (
            {"action": "cli", "commandLine": "open"},
            {"action": "status", "debug": True},
            {"action": "facts", "sections": ["login"]},
            {"action": "open"},
        ):
            self.assertEqual(json.loads(self.request(action).readline())["error"]["code"], "usage")
        self.assertFalse(list(self.queue.glob("*.cmd")))

    def test_location_requires_the_same_character_and_scene_without_a_manager(self):
        self.files.state.update(scripts=[], map_id=0)
        self.files.publish()
        stage = {"stage": "IN_GAME", "channel": 3, "character": {"id": 4, "name": "Fixture"}}
        request = {"action": "facts", "sections": ["location"]}

        def observe(domain, timeout):
            self.assertEqual(domain, "stage")
            return {**self.files.state, "data": stage.copy()}, time.monotonic()

        self.enterContext(patch("beidou_pilot.observations.NativeObserver._read", side_effect=observe))
        catalog = self.enterContext(patch("beidou_pilot.chat_facts.Catalog"))
        catalog.return_value.map_name.return_value = "村庄"
        result = json.loads(self.request(request).readline())
        self.assertEqual(
            result["data"],
            {
                "character_id": 4,
                "name": "Fixture",
                "location": {"map_id": 0, "map_name": "村庄", "channel": 3},
            },
        )
        catalog.return_value.map_name.assert_called_once_with(0)
        for change in (
            {"stage": "TRANSITION"},
            {"character": {"id": 5, "name": "Fixture"}},
            {"character": {"id": 4, "name": "Other"}},
        ):
            with self.subTest(change=change), patch.dict(stage, change):
                self.assertEqual(
                    json.loads(self.request(request).readline())["error"]["code"], "chat_character_changed"
                )
        self.files.state["scene_generation"] += 1  # 新场景的阶段应答，桥快照仍为先前场景。
        self.assertEqual(json.loads(self.request(request).readline())["error"]["code"], "chat_character_changed")
        self.assertFalse(list(self.queue.glob("*.cmd")))

    def test_request_id_arrives_before_hunt_receipt_and_idle_is_not_blocked(self):
        hunt = self.request({"action": "hunt"})
        request_id = json.loads(hunt.readline())["progress"]["requestId"]
        self.assertRegex(request_id, "^[a-f0-9]{32}$")
        self.assertIn(f"id={request_id}\n", (self.queue / "slot1.cmd").read_text())
        stop = self.request({"action": "idle", "ifRequestId": request_id})
        slot = self.queue / "slot2.cmd"
        deadline = time.monotonic() + 2
        while not slot.is_file() and time.monotonic() < deadline:
            time.sleep(0.01)
        fields = dict(line.split("=", 1) for line in slot.read_text().splitlines())
        self.assertEqual(fields["kind"], "stop")
        self.assertEqual(fields["if_request_id"], request_id)
        (self.queue / "done" / fields["id"]).write_text("ok\n")
        self.assertEqual(json.loads(stop.readline())["data"]["target_request_id"], request_id)
        (self.queue / "rejected" / request_id).write_text("rejected=superseded\n")
        self.assertEqual(json.loads(hunt.readline())["error"]["code"], "superseded")
        self.assertEqual(hunt.read(), b"")

    def test_heartbeat_and_targets_bound_to_current_manager_and_scene(self):
        sample = {
            "stage": "IN_GAME",
            "instance_id": "client-1",
            "run_id": self.identity["runId"],
            "character": {"id": 4},
            "map_id": 100,
            "running": True,
        }
        self.enterContext(patch("beidou_pilot.client_views.status", return_value=sample))
        scope = {"character_id": 4, "session_id": self.manager, "scene_generation": 1, "map_id": 100}
        heartbeat = {**scope, "ts_ms": time.time_ns() // 1_000_000, "mode": "agent", "management": "m1"}

        def status(state, targets):
            (self.queue.parent / "state.json").write_text(json.dumps(state))
            (self.queue.parent / "targets.json").write_text(json.dumps(targets))
            return json.loads(self.request({"action": "status"}).readline())

        result = status(heartbeat, scope)
        receiver = {"sessionId": self.manager, "characterId": 4, "scene": {"mapId": 100, "generation": 1}}
        self.assertEqual(
            result["bot"], {"ready": True, "reason": None, "management": "m1", "canReceive": True, "receiver": receiver}
        )
        self.assertEqual(result["targets"], scope)
        for field in scope:
            self.assertIsNone(status(heartbeat, {**scope, field: "old"})["targets"])
        for change, reason in [({"ts_ms": 0}, "state_stale"), ({"session_id": "old"}, "session_mismatch")]:
            result = status({**heartbeat, **change}, scope)
            self.assertEqual(
                result["bot"], {"ready": False, "reason": reason, "canReceive": True, "receiver": receiver}
            )
            self.assertIsNone(result["targets"])
        self.files.state["scripts"].append(self.files.state["scripts"][0])
        self.files.publish()
        self.assertEqual(status(heartbeat, scope)["bot"]["reason"], "native_script_ambiguous")
        self.files.publish(age=3)
        self.assertEqual(status(heartbeat, scope)["bot"]["reason"], "stale_bridge_state")

    def test_handoff_retains_inbox_without_reusing_previous_scene(self):
        sample = {"stage": "STARTING", "run_id": self.identity["runId"], "running": True}
        self.enterContext(patch("beidou_pilot.client_views.status", side_effect=lambda _: sample.copy()))
        previous = self.files.state["scripts"][0]
        previous.update(
            status="completed",
            control_released=True,
            reason="script_returned",
            return_reason="agent_handoff",
            return_value={"done": True, "command_handoff": True, "character_id": 4},
        )
        self.files.state.update(scripts=[previous], ready=False, map_id=None)
        self.files.publish()
        result = json.loads(self.request({"action": "status"}).readline())
        self.assertEqual(
            result["bot"],
            {
                "canReceive": True,
                "ready": False,
                "reason": "map_unavailable",
                "receiver": {"sessionId": self.manager, "characterId": 4},
            },
        )
        self.assertIsNone(result["targets"])
        self.assertEqual(result["data"]["instance_id"], "client-1")
        self.assertEqual(
            json.loads(self.request({"action": "run"}).readline())["data"], {"run_id": self.identity["runId"]}
        )
        self.files.state["character"]["id"] = 9
        self.files.publish()
        changed = json.loads(self.request({"action": "status"}).readline())
        self.assertNotIn("receiver", changed["bot"])
        self.assertFalse(changed["bot"]["ready"])

    def test_start_handoff_is_not_reported_as_running(self):
        with patch(
            "beidou_pilot.bot_start.start_manager", return_value={"status": "running", "handoff": "reward"}
        ) as start:
            result = json.loads(self.request({"action": "bot-start", "seconds": 10}).readline())
            self.assertEqual(result["data"]["status"], "handoff")
            self.assertEqual(start.call_args.args[1], 10)
            for bad in [{"file": "other.lua"}, {"seconds": 0}, {"seconds": True}]:
                self.assertFalse(json.loads(self.request({"action": "bot-start", **bad}).readline())["ok"])
            start.assert_called_once()
