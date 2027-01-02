"""停止旧端后才能检查最终邮箱；不会给新主控授予旧会话收件权。"""

import json
from pathlib import Path
import tempfile
import unittest

from beidou_pilot import workflow_restart


class WorkflowRestartContract(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.old = root / "20270101T010203.123456789Z"
        self.new = root / "20270101T010204.123456789Z"
        self.new.mkdir()
        self.queue = root / "bot/queue"
        self.queue.mkdir(parents=True)
        self.path = self.old / "state/workflow-hunt.json"
        self.path.parent.mkdir(parents=True)
        self.hunt = {
            "character_id": 7,
            "request_id": "a" * 32,
            "map_id": 100,
            "avoid_damage": True,
            "management": "hunt:0:" + "b" * 16,
        }
        self.config = {"characterId": 7, "enabled": ["hunt"], "revision": self.hunt["management"]}
        self.offer = {"run_id": self.old.name, "session": "c" * 32, "restart_hunt": self.hunt}
        self.path.write_text(json.dumps(self.offer))
        self.resume = self.new / "workflow-resume.json"

    def transfer(self):
        return workflow_restart.transfer(self.old, self.new, self.queue, 7, self.config)

    def test_pending_stop_or_new_intent_blocks_hunt_without_migrating_commands(self):
        for slot in ("slot1.cmd", "slot8.processing", "pending.processing"):
            for kind, extra in [("move", ""), ("stop", ""), ("stop", "if_request_id=" + "a" * 32 + "\n")]:
                with self.subTest(slot=slot, kind=kind):
                    path = self.queue / slot
                    data = f"id=next\nkind={kind}\nsession_id={'c' * 32}\ncharacter_id=7\n{extra}"
                    path.write_text(data)
                    self.assertFalse(self.transfer())
                    self.assertEqual(path.read_text(), data)
                    self.assertFalse(self.resume.exists())
                    path.unlink()

    def test_status_and_stop_for_another_request_do_not_revoke_hunt(self):
        identity = "session_id=" + "c" * 32 + "\ncharacter_id=7\n"
        (self.queue / "slot1.cmd").write_text(identity + "kind=status\n")
        (self.queue / "slot2.processing").write_text(identity + "kind=stop\nif_request_id=" + "d" * 32 + "\n")
        self.assertEqual(self.transfer(), self.hunt["request_id"])
        self.assertEqual(json.loads(self.resume.read_text())["restart_hunt"], self.hunt)

    def test_bad_offer_or_changed_authority_falls_back_to_idle(self):
        for change in (
            {"operation": {}},
            {"character_id": 8},
            {"map_id": False},
            {"mob_ids": "01,2"},
            {"management": "hunt:0:" + "f" * 16},
            {"request_id": "1\n"},
            {"scene_generation": 2},
            {"skill_id": -1},
            {"avoid_damage": 0},
            {"mob_ids": "1,1"},
        ):
            with self.subTest(change=change):
                self.path.write_text(json.dumps(self.offer | {"restart_hunt": self.hunt | change}))
                self.assertFalse(self.transfer())
        for change in ({"run_id": self.new.name}, {"session": ""}, {"unexpected": True}):
            self.path.write_text(json.dumps(self.offer | change))
            self.assertFalse(self.transfer())
        self.path.write_text(json.dumps(self.offer))
        self.config["characterId"] = 8
        self.assertFalse(self.transfer())
        self.config["characterId"] = 7
        self.path.with_name("workflow-hunt.stop").write_text(self.offer["session"] + "\n")
        self.assertFalse(self.transfer())
        self.assertFalse(self.resume.exists())

    def test_linked_oversized_or_corrupt_offer_not_opened_as_hunt(self):
        other = self.old / "other"
        self.path.rename(other)
        self.path.symlink_to(other)
        self.assertFalse(self.transfer())
        self.path.unlink()
        self.path.hardlink_to(other)
        self.assertFalse(self.transfer())
        self.path.unlink()
        for raw in (b"\xff", b"{", b"[]", other.read_bytes() + b" " * 8192):
            self.path.write_bytes(raw)
            self.assertFalse(self.transfer())
        self.assertFalse(self.resume.exists())
