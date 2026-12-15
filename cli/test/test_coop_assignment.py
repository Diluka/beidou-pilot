import json
from pathlib import Path
from tempfile import TemporaryDirectory
import time
import unittest

from beidou_pilot.coop_assignment import AssignmentWriter


class AssignmentTest(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.file = self.folder / "coord.conf"
        self.writer = AssignmentWriter(self.folder)
        self.source = dict(
            environment="dev", workbench="A", runId="r1", instanceId="i1", characterId=1, sessionId="a" * 32
        )
        self.identity = dict(
            session_id="a" * 32,
            character_id=1,
            request_id="hunt",
            goal_id="b" * 32 + ":g1",
            party_id=2,
            party_generation=3,
            map_id=42,
            scene_generation=5,
        )
        self.local = {"schema": 2, "policy": "auto", "eligible": True, **self.identity}
        self.publish()
        self.context = dict(missionId="m1", stageId="hunt", attempt=1, groupId="g1", sceneId="s1", rosterVersion=1)
        self.grant = dict(
            serverId="web",
            target=self.source,
            assignmentId="p1",
            epoch="c" * 32,
            generation=2,
            identity=self.identity,
            participants="1,2",
            context=self.context,
        )
        self.owner = self.folder / "coord-writer.json"
        self.owner.write_text(json.dumps(self.grant))
        self.now = time.time_ns() // 1_000_000 - 10

    def publish(self):
        (self.folder / "state.json").write_text(
            json.dumps({"mode": "agent", **self.identity, "coordination": self.local})
        )

    def message(self, revision, phase, **changes):
        a = dict(
            schema=2,
            bot_id="dev/A",
            participants="1,2",
            epoch="c" * 32,
            generation=2,
            revision=revision,
            phase=phase,
            issued_ms=self.now,
            lease_until_ms=self.now + 8000,
            **self.identity,
        )
        if "platforms" not in changes:
            a.update(x_min=0, x_max=0, x_max_inclusive=False, assist_px=0)
        a.update(changes)
        return dict(
            v=1,
            messageId=f"p-{revision}",
            sequence=revision,
            target=self.source,
            context=self.context,
            source={"environment": "dev", "serverId": "web"},
            observedAt=a["issued_ms"],
            expiresAt=a["lease_until_ms"],
            payload={"assignmentId": "p1", "assignment": a},
        )

    def apply(self, message, event="assignment.update"):
        return self.writer.apply(event, message, self.source, "web")["code"]

    def test_fenced_delivery_and_renewal(self):
        hold = self.message(1, "hold")
        active = self.message(2, "active", x_max=500, assist_px=20)
        self.assertEqual(self.apply(active), "stale_assignment")
        self.assertEqual(self.apply(hold), "accepted")
        self.assertIn("x_max_inclusive=0\n", self.file.read_text())
        self.assertEqual(self.apply(active), "accepted")
        self.writer = AssignmentWriter(self.folder)
        self.assertEqual(self.apply(active), "stale_assignment")
        self.assertEqual(self.apply(hold), "stale_assignment")
        self.assertEqual(self.apply(self.message(3, "release"), "assignment.cancel"), "accepted")
        self.assertEqual(self.apply(self.message(4, "active", x_max=500)), "stale_assignment")
        self.owner.unlink()
        self.assertEqual(self.apply(hold), "not_owner")
        self.assertIn("phase=release\n", self.file.read_text())

    def test_reject_other_attempt_lease_and_stopped_hunt(self):
        hold = self.message(1, "hold")
        self.assertEqual(self.apply({**hold, "context": {**self.context, "attempt": 2}}), "stale_attempt")
        self.assertEqual(self.apply(self.message(1, "hold", generation=3)), "identity_mismatch")
        self.assertEqual(
            self.apply(self.message(1, "hold", issued_ms=self.now - 8000, lease_until_ms=self.now)), "expired"
        )
        self.assertEqual(self.apply(self.message(1, "hold", goal_id="other")), "identity_mismatch")
        self.local["eligible"] = False
        self.publish()
        self.assertEqual(self.apply(hold), "local_override")
        self.assertFalse(self.file.exists())

    def test_platform_receipt_requires_exact_execution_evidence(self):
        self.assertEqual(self.apply(self.message(1, "hold")), "accepted")
        active = self.message(2, "active", schema=3, terrain_version="t1-12345678", platforms="2:-150:20")
        self.assertEqual(self.apply(active), "unsupported_capability")
        self.local.update(platform_version=1, terrain_version="t1-12345678")
        self.publish()
        self.assertEqual(self.apply(active), "accepted")
        wire = dict(line.split("=") for line in self.file.read_text().splitlines())
        self.assertEqual(wire["platforms"], "2:-150:20")
        self.assertNotIn("x_min", wire)
        self.assertIsNone(self.writer.result(self.local))
        ack = {k: v for k, v in active["payload"]["assignment"].items() if k not in ("schema", "bot_id", "issued_ms")}
        self.assertIsNone(self.writer.result({"applied": {**ack, "revision": 1, "result": "active"}}))
        for phase, result in (("positioning", "executing"), ("active", "observed")):
            c = {"applied": {**ack, "result": phase}}
            payload = {**active["payload"], "result": result}
            self.assertEqual(self.writer.result(c), (self.context, payload))
            self.writer.acknowledge({**self.message(1, "hold")["payload"], "result": result})
            self.assertEqual(self.writer.result(c), (self.context, payload))
            self.writer.acknowledge(payload)
            self.assertIsNone(self.writer.result(c))
