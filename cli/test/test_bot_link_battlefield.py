"""同队 ACK 中的现场分组只投影到独立文件，不进入本端下一次上报。"""

import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import IsolatedAsyncioTestCase
from unittest.mock import patch

from beidou_pilot.bot_link.__main__ import CAPABILITIES, Link
from beidou_pilot.coop_protocol import validate_event
from .test_bot_link import MACHINE, NOW, SESSION
from .test_bot_link_support import OTHER, TEAM, teammate

TERRAIN = "t1-0123abcd"
LOCAL = dict(terrain=TERRAIN, complete=True, platform=0, rows=[])
REMOTE = dict(terrain=TERRAIN, complete=False, platform=65535, rows=[[-1, 1, 1], [65535, 9999999, 510], [0, 1, 1]])


class BattlefieldTest(IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        folder = root / "bot"
        folder.mkdir()
        self.state = folder / "state.json"
        self.support = folder / "support.conf"
        self.field = folder / "battlefield.conf"
        self.enterContext(patch.dict(os.environ, BEIDOU_BOT_ROOT=str(folder)))
        self.enterContext(patch("beidou_pilot.bot_link.__main__.clock", return_value=NOW))
        self.link = Link(root, MACHINE, 7, self.receive)
        native = dict(
            ready=True,
            character={"id": 7},
            instance_id="i7",
            map_id=42,
            scene_generation=4,
            run_id="r7",
            scripts=[{"id": SESSION, "status": "running"}],
        )
        self.enterContext(patch.object(self.link.bridge, "snapshot", return_value=native))
        self.peer = teammate()
        self.peer["payload"]["coordination"]["terrain_version"] = TERRAIN
        self.peer["payload"]["battlefield"] = REMOTE
        self.publish(1)
        await self.link.pump()

    def publish(self, seq, **changes):
        state = dict(
            session_id=SESSION,
            mode="agent",
            map_id=42,
            scene_generation=4,
            x=0,
            y=0,
            coordination=dict(
                **TEAM,
                sample_seq=seq,
                character_id=7,
                party_generation=2,
                party_member_ids=[7, 8],
                visible_ids=[8],
                terrain_version=TERRAIN,
            ),
            support={"activity": "hunt"},
            battlefield=LOCAL,
            merged=REMOTE,
        )
        self.state.write_text(json.dumps({**state, **changes}))
        os.utime(self.state, ns=(NOW * 1000000, NOW * 1000000))

    async def receive(self, name, event):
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
        if name == "state.update":
            self.sent = event
            return dict(ok=True, support=dict(forMessage=event["messageId"], peers=[self.peer]))
        return {"ok": True}

    def test_wire_and_local_groups_are_all_or_nothing(self):
        payload = self.peer["payload"]
        options = {"binding": self.peer["source"], "now": NOW}
        rows = [[i, 1, 1] for i in range(96)]
        for field in (LOCAL, REMOTE, dict(LOCAL, rows=rows), dict(LOCAL, rows=[[0, 1, 512]])):
            payload["battlefield"] = field
            self.assertTrue(validate_event("state.update", self.peer, options)["ok"])
        for field in (
            None,
            {},
            dict(LOCAL, merged=REMOTE),
            dict(LOCAL, terrain="t1-0123ABCD"),
            dict(LOCAL, terrain="t1-aaaaaaaa"),
            dict(LOCAL, complete=1),
            *(dict(LOCAL, platform=p) for p in (-1, 65536, True, 0.5)),
            dict(LOCAL, rows=None),
            dict(LOCAL, rows=rows + [[96, 1, 1]]),
            dict(LOCAL, rows=[[1, 1, 1], [1, 1, 2]]),
            dict(LOCAL, rows=[[0, 1, 512], [0, 2, 1]]),
            *(
                dict(LOCAL, rows=[row])
                for row in (
                    None,
                    [1, 1],
                    [1, 1, 1, 1],
                    [-2, 1, 1],
                    [65536, 1, 1],
                    [True, 1, 1],
                    [1, 0, 1],
                    [1, 10000000, 1],
                    [1, 1.2, 1],
                    [1, 1, 0],
                    [1, 1, 513],
                    [1, 1, True],
                )
            ),
        ):
            with self.subTest(field=field):
                payload["battlefield"] = field
                self.assertEqual(validate_event("state.update", self.peer, options)["code"], "invalid_payload")
                self.publish(2, battlefield=field)
                local = self.link.current()["payload"]
                self.assertNotIn("battlefield", local)
                self.assertEqual(local["support"], {"activity": "hunt"})
        payload["battlefield"] = LOCAL
        del payload["coordination"]["terrain_version"]
        self.assertFalse(validate_event("state.update", self.peer, options)["ok"])
        payload["coordination"]["terrain_version"] = TERRAIN
        del payload["support"]
        self.assertFalse(validate_event("state.update", self.peer, options)["ok"])
        self.publish(3, support=None)
        self.assertNotIn("battlefield", self.link.current()["payload"])

    async def test_peer_rows_keep_original_observation_and_never_echo(self):
        await self.link.pump()
        identity = f"8 {OTHER} 9 3 5 {NOW - 500} {NOW + 2000}"
        header = f"v1 {SESSION} 7 42 4 99 2 1 {NOW + 2500}\n"
        self.assertEqual(self.support.read_bytes(), f"{header}peer {identity} -1 6 idle - - - - -\n".encode())
        self.assertEqual(
            self.field.read_bytes(),
            f"{header}field {identity} {TERRAIN} 0 65535 -1,1,1;65535,9999999,510;0,1,1\n".encode(),
        )
        self.publish(2)
        self.peer["payload"]["battlefield"] = LOCAL
        await self.link.pump()
        self.assertEqual(self.sent["payload"]["battlefield"], LOCAL)
        self.assertNotIn("merged", self.sent["payload"])
        self.assertEqual(self.field.read_bytes().splitlines()[1], f"field {identity} {TERRAIN} 1 0 -".encode())

    async def test_only_matching_terrain_and_bilateral_reports_project(self):
        await self.link.pump()
        payload = self.peer["payload"]
        payload["battlefield"] = dict(REMOTE, terrain="t1-aaaaaaaa")
        payload["coordination"]["terrain_version"] = "t1-aaaaaaaa"
        for seq in (2, 3):
            self.publish(seq)
            await self.link.pump()
            self.assertEqual(self.field.read_bytes(), self.support.read_bytes().splitlines(keepends=True)[0])
            self.assertIn(b"peer 8 ", self.support.read_bytes())
            self.peer = teammate()
        self.publish(4, battlefield=None)
        await self.link.pump()
        self.assertEqual(self.field.read_bytes(), b"")
        self.assertIn(b"peer 8 ", self.support.read_bytes())

    async def test_disconnect_replay_expiry_and_invalid_peers_revoke(self):
        await self.link.pump()
        self.assertIn(b"field 8 ", self.field.read_bytes())
        self.link.reset()
        self.assertEqual(self.field.read_bytes(), b"")
        await self.link.pump()
        await self.link.pump()
        self.assertEqual(self.field.read_bytes(), b"")
        for i, (target, change) in enumerate(
            (
                (self.peer, {"expiresAt": NOW}),
                (self.peer["source"], {"sessionId": SESSION}),
                (self.peer["payload"], {"battlefield": None}),
                (self.peer["payload"]["coordination"], {"visible_ids": []}),
            ),
            1,
        ):
            self.publish(2 * i)
            await self.link.pump()
            self.assertIn(b"field 8 ", self.field.read_bytes())
            self.publish(2 * i + 1)
            with patch.dict(target, change):
                await self.link.pump()
            self.assertEqual(self.field.read_bytes(), b"")

    async def test_failed_field_write_preserves_support(self):
        self.field.mkdir()
        await self.link.pump()
        self.assertIn(b"peer 8 ", self.support.read_bytes())
        self.assertEqual(self.link.last_state, 1)

    async def test_changed_sample_during_ack_cannot_attach_peers(self):
        await self.link.pump()
        self.assertIn(b"field 8 ", self.field.read_bytes())

        async def delayed(name, event):
            self.publish(3, battlefield=REMOTE)
            return await self.receive(name, event)

        self.publish(2)
        self.link.call = delayed
        await self.link.pump()
        self.assertEqual(self.field.read_bytes(), b"")
        self.assertEqual(self.support.read_bytes(), b"")
