"""沿真实 Link 握手、现场校验和文件投影回放建议 ACK。"""

import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import IsolatedAsyncioTestCase
from unittest.mock import patch

from beidou_pilot.bot_link.__main__ import CAPABILITIES, Link
from .test_bot_link import MACHINE, NOW, SESSION, point


class AdviceTest(IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        self.folder = root / "bot"
        self.folder.mkdir()
        self.file = self.folder / "advice.conf"
        self.enterContext(patch.dict(os.environ, BEIDOU_BOT_ROOT=str(self.folder)))
        self.clock = self.enterContext(patch("beidou_pilot.bot_link.__main__.clock", return_value=NOW))
        self.events = []
        self.link = Link(root, MACHINE, 7, self.receive)
        self.native = dict(
            ready=True,
            character={"id": 7},
            instance_id="i7",
            map_id=42,
            scene_generation=3,
            run_id="r7",
            scripts=[{"id": SESSION, "status": "running"}],
        )
        self.enterContext(patch.object(self.link.bridge, "snapshot", return_value=self.native))
        self.publish(1)
        await self.link.pump()

    def publish(self, seq, **changes):
        coordination = dict(
            schema=2,
            character_id=7,
            policy="auto",
            sample_seq=seq,
            eligible=True,
            request_id="r-1",
            goal_id="abc:g2",
            party_status="joined",
            party_id=99,
            party_generation=4,
            party_member_ids=[7, 8],
            players_complete=True,
            visible_ids=[8],
        )
        state = dict(
            session_id=SESSION,
            mode="agent",
            map_id=42,
            scene_generation=3,
            x=5,
            y=6,
            coordination={**coordination, **changes},
        )
        path = self.folder / "state.json"
        path.write_text(json.dumps(state))
        os.utime(path, ns=(NOW * 1000000, NOW * 1000000))
        self.advice = dict(
            kind="shared", forMessage=f"state-{SESSION}-{seq}", peerId=8, observedAt=NOW - 300, expiresAt=NOW + 2200
        )
        self.ack = {"ok": True, "advice": self.advice}

    async def receive(self, name, event):
        self.events.append(name)
        if name == "session.hello":
            self.link.sync(
                dict(
                    v=1,
                    messageId="hello",
                    source=dict(environment="dev", serverId="gateway"),
                    target=event["source"],
                    sequence=1,
                    context={},
                    observedAt=NOW,
                    payload=dict(capabilities=CAPABILITIES),
                )
            )
        return self.ack if name == "state.update" else {"ok": True}

    async def test_exact_projection_and_revocation_do_not_touch_hard_files(self):
        hard = self.folder / "coord.conf"
        hard.write_text("hold\n")
        self.file.symlink_to(hard)
        state = (self.folder / "state.json").read_bytes()
        await self.link.pump()
        self.assertFalse(self.file.is_symlink())
        self.assertEqual(
            self.file.read_bytes(),
            f"shared {SESSION} 7 r-1 abc:g2 42 3 99 4 1 8 {NOW - 300} {NOW + 2200}\n".encode("ascii"),
        )
        self.assertEqual((self.folder / "state.json").read_bytes(), state)
        self.publish(2)
        self.ack = {"ok": True}
        await self.link.pump()
        self.assertEqual(self.file.read_bytes(), b"")
        self.assertEqual(hard.read_text(), "hold\n")
        self.assertEqual(self.link.last_state, 2)

    async def test_malformed_ack_revokes_instead_of_extending(self):
        for i, change in enumerate(
            (
                {"kind": "active"},
                {"forMessage": "other"},
                {"peerId": 7},
                {"peerId": 9},
                {"peerId": 8.0},
                {"peerId": True},
                {"observedAt": NOW + 1},
                {"expiresAt": NOW},
                {"expiresAt": NOW + 2201},
                {"observedAt": NOW, "expiresAt": NOW + 2501},
                {"assignment": {}},
            )
        ):
            with self.subTest(change=change):
                self.publish(2 * i + 1)
                await self.link.pump()
                self.assertTrue(self.file.read_bytes())
                self.publish(2 * i + 2)
                self.advice.update(change)
                await self.link.pump()
                self.assertEqual(self.file.read_bytes(), b"")

    async def test_untrusted_ack_or_ineligible_state_has_no_authority(self):
        for seq, change in enumerate(
            (
                {"ok": False, "code": "duplicate"},
                {"ok": 1},
                {"cursor": 1},
                {"advice": []},
                {"advice": {}},
            ),
            1,
        ):
            self.publish(seq)
            self.ack.update(change)
            await self.link.pump()
            self.assertFalse(self.file.exists())
        for seq, change in enumerate(
            (
                {"eligible": False},
                {"policy": "off"},
                {"party_status": "none"},
                {"party_generation": None},
                {"party_member_ids": [8]},
                {"party_member_ids": [7, 8, 8]},
                {"visible_ids": []},
                {"players_complete": False},
                {"request_id": None},
                {"goal_id": "中文"},
            ),
            6,
        ):
            with self.subTest(change=change):
                self.publish(seq, **change)
                await self.link.pump()
                self.assertEqual(self.link.last_state, seq)
                self.assertFalse(self.file.exists())

    async def test_stop_or_new_sample_during_call_discards_old_advice(self):
        async def changed(name, event):
            ack = await self.receive(name, event)
            if name == "state.update":
                if event["sequence"] == 1:
                    self.publish(2, party_generation=5)
                else:
                    self.native["scripts"].clear()
            return ack

        self.link.call = changed
        await self.link.pump()
        await self.link.pump()
        self.assertEqual(self.link.last_state, 2)
        self.assertFalse(self.file.exists())

    def assignment(self):
        return dict(
            session_id=SESSION,
            character_id=7,
            request_id="r-1",
            goal_id="abc:g2",
            map_id=42,
            scene_generation=3,
            party_id=99,
            party_generation=4,
            participants="7,8",
            epoch="c" * 32,
            generation=1,
            revision=1,
            phase="hold",
            lease_until_ms=NOW + 8000,
            x_min=0,
            x_max=0,
            x_max_inclusive=False,
            assist_px=0,
        )

    async def test_advisory_projection_requires_a_fresh_gateway_handshake(self):
        reports = []
        hello = {"ok": True, "advisory_version": 1}

        async def receive(name, event):
            ack = await self.receive(name, event)
            if name == "state.update":
                reports.append(event["payload"]["coordination"])
            return hello if name == "session.hello" else ack

        self.link.call = receive
        applied = dict(self.assignment(), phase="active", x_max=50, advisory=True, result="active")
        self.publish(2, advisory_version=1, applied=applied)
        self.link.reset()
        await self.link.pump()
        await self.link.pump()
        self.assertEqual(reports[-1]["advisory_version"], 1)
        self.assertEqual(reports[-1]["applied"], applied)
        self.assertFalse(self.file.exists())
        for hello in ({"ok": True}, {"ok": True, "advisory_version": True}):
            self.link.reset()
            await self.link.pump()
            await self.link.pump()
            self.assertNotIn("advisory_version", reports[-1])
            self.assertNotIn("applied", reports[-1])
            self.assertEqual(self.link.current()["payload"]["coordination"]["applied"], applied)
        del applied["advisory"]
        self.publish(3, advisory_version=1, applied=applied)
        await self.link.pump()
        self.assertNotIn("advisory_version", reports[-1])
        self.assertEqual(reports[-1]["applied"], applied)

    async def test_advisory_observation_rejects_malformed_or_unadvertised_receipts(self):
        applied = dict(self.assignment(), phase="active", x_max=50, advisory=True, result="active")
        self.publish(2, applied=applied)
        self.assertIsNone(self.link.current())
        for version in (True, None, 2, "1"):
            self.publish(2, advisory_version=version)
            self.assertIsNone(self.link.current())
        for change in ({"advisory": False}, {"advisory": 1}, {"result": "positioning"}, self.assignment()):
            self.publish(2, advisory_version=1, applied={**applied, **change})
            self.assertIsNone(self.link.current())

    async def test_hard_hold_revokes_advice_and_still_reports_acceptance(self):
        await self.link.pump()
        assignment = self.assignment()
        self.link.writer.current = {
            "context": {"attempt": 1},
            "payload": {"assignmentId": "p1", "assignment": assignment},
        }
        self.publish(2, applied={**assignment, "result": "hold"})
        await self.link.pump()
        self.assertEqual(self.file.read_bytes(), b"")
        self.assertEqual(self.events[-2:], ["state.update", "assignment.result"])
        self.assertEqual(self.link.writer.reported, "accepted")
        rejected = {**assignment, "result": "rejected"}
        self.publish(3, applied=rejected, request_id="r-2")
        await self.link.pump()
        self.assertEqual(self.file.read_bytes(), b"")
        self.publish(4, applied={**rejected, "lease_until_ms": NOW - 1}, request_id="r-2")
        await self.link.pump()
        self.assertTrue(self.file.read_bytes())

    async def test_disconnect_during_ack_and_replay_cannot_renew(self):
        await self.link.pump()
        original = self.file.read_bytes()
        self.link.reset()
        self.assertEqual(self.file.read_bytes(), original)
        await self.link.pump()
        self.advice.update(observedAt=NOW, expiresAt=NOW + 2500)
        await self.link.pump()
        self.assertIn(self.file.read_bytes(), (original, b""))

        async def disconnected(name, event):
            self.link.reset()
            return self.ack

        self.publish(2)
        self.link.call = disconnected
        await self.link.pump()
        self.assertEqual(self.link.last_state, 0)
        self.assertIn(self.file.read_bytes(), (original, b""))

    async def test_write_failure_does_not_block_state_heartbeat_or_telemetry(self):
        self.file.mkdir()
        (self.folder / "hunt.jsonl").write_text(point(1))
        await self.link.pump()
        self.assertEqual(self.link.last_state, 1)
        self.assertEqual(self.events, ["session.hello", "state.update", "presence.heartbeat", "telemetry.samples"])
        self.assertFalse((self.folder / "coord.conf").exists())
