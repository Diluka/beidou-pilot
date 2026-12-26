"""沿 Link 的握手、原生复核、状态 ACK 回放同队状态。"""

import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import IsolatedAsyncioTestCase
from unittest.mock import patch

from beidou_pilot.bot_link.__main__ import CAPABILITIES, Link
from beidou_pilot.coop_protocol import validate_event
from .test_bot_link import MACHINE, NOW, SESSION, point

OTHER = "b" * 32
HP = dict(hp=12, max_hp=80, mp=0, max_mp=0)
BUFF = dict(stat="Speed_2", disease=False, value=1, source=-2, remaining_ms=0)
TEAM = dict(schema=2, policy="auto", eligible=False, party_status="joined", party_id=99, players_complete=True)


def teammate(seq=5, **support):
    return dict(
        v=1,
        messageId=f"peer-{seq}",
        sequence=seq,
        source=dict(environment="dev", workbench="乙", runId="r8", instanceId="i8", characterId=8, sessionId=OTHER),
        observedAt=NOW - 500,
        expiresAt=NOW + 2000,
        context={},
        payload=dict(
            mapId=42,
            sceneGeneration=9,
            x=-1.9,
            y=6.2,
            support={"activity": "idle", **support},
            coordination=dict(
                **TEAM, sample_seq=seq, character_id=8, party_generation=3, party_member_ids=[8, 7], visible_ids=[7]
            ),
        ),
    )


class SupportTest(IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        self.folder = root / "bot"
        self.folder.mkdir()
        self.file = self.folder / "support.conf"
        self.enterContext(patch.dict(os.environ, BEIDOU_BOT_ROOT=str(self.folder)))
        self.clock = self.enterContext(patch("beidou_pilot.bot_link.__main__.clock", return_value=NOW))
        self.events = []
        self.link = Link(root, MACHINE, 7, self.receive)
        self.native = dict(
            ready=True,
            character={"id": 7},
            instance_id="i7",
            map_id=42,
            scene_generation=4,
            run_id="r7",
            scripts=[{"id": SESSION, "status": "running"}],
        )
        self.enterContext(patch.object(self.link.bridge, "snapshot", return_value=self.native))
        self.publish(1)
        await self.link.pump()

    def publish(self, seq, support=None, **changes):
        c = dict(**TEAM, sample_seq=seq, character_id=7, party_generation=2, party_member_ids=[7, 8], visible_ids=[8])
        state = dict(
            session_id=SESSION,
            mode="agent",
            map_id=42,
            scene_generation=4,
            x=0,
            y=0,
            coordination={**c, **changes},
            support={"activity": "hunt"} if support is None else support,
        )
        path = self.folder / "state.json"
        path.write_text(json.dumps(state))
        os.utime(path, ns=(NOW * 1000000, NOW * 1000000))
        self.peer = teammate()
        self.report = dict(forMessage=f"state-{SESSION}-{seq}", peers=[self.peer])
        self.ack = dict(ok=True, support=self.report)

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
        if name == "state.update":
            self.sent = event
            return self.ack
        return {"ok": True}

    async def test_whitelist_unknown_injured_buff_full_and_gone(self):
        hard = self.folder / "coord.conf"
        hard.write_text("hold\n")
        self.file.symlink_to(hard)
        self.publish(1, dict(activity="busy", **HP, token="private", states=[dict(**BUFF, secret=1)]))
        await self.link.pump()
        self.assertEqual(self.sent["payload"]["support"], dict(activity="busy", **HP, states=[BUFF]))
        self.assertFalse(self.file.is_symlink())

        def check(seq, expected):
            prefix = f"peer 8 {OTHER} 9 3 {seq + 4} {NOW - 500} {NOW + 2000} -1 6 idle"
            header = f"v1 {SESSION} 7 42 4 99 2 {seq} {NOW + 2500}\n"
            self.assertEqual(
                self.file.read_bytes(), (header + (f"{prefix} {expected}\n" if expected else "")).encode("ascii")
            )

        check(1, "- - - - -")
        self.publish(2, dict(activity="idle", hp=2, states=[BUFF, BUFF]))
        self.report["peers"] = [teammate(6, **HP, states=[BUFF, dict(stat="Speed_2", disease=True)])]
        await self.link.pump()
        self.assertEqual(self.sent["payload"]["support"], {"activity": "idle"})
        check(2, "12 80 0 0 Speed_2,0,1,-2,0;Speed_2,1,-,-,-")
        self.publish(3)
        self.report["peers"] = [teammate(7, hp=80, max_hp=80, mp=0, max_mp=0, states=[])]
        await self.link.pump()
        check(3, "80 80 0 0 0")
        self.publish(4, visible_ids=[])
        self.report["peers"] = []
        await self.link.pump()
        check(4, "")
        self.publish(5)
        self.report["peers"] = [teammate(9)]
        await self.link.pump()
        check(5, "- - - - -")
        self.assertEqual(hard.read_bytes(), b"hold\n")

    async def test_pressure_follows_only_the_injured_hunt_sample(self):
        hunt = dict(activity="hunt", **HP)
        for seq, support, suffix in ((1, dict(**hunt, pressure=True), " pressure"), (2, hunt, "")):
            self.publish(seq, support)
            self.report["peers"] = [teammate(seq, **support)]
            await self.link.pump()
            self.assertEqual(self.sent["payload"]["support"], support)
            header = f"v1 {SESSION} 7 42 4 99 2 {seq} {NOW + 2500}\n"
            line = f"peer 8 {OTHER} 9 3 {seq} {NOW - 500} {NOW + 2000} -1 6 hunt 12 80 0 0 -"
            self.assertEqual(self.file.read_bytes(), f"{header}{line}{suffix}\n".encode("ascii"))

        self.publish(3, dict(**hunt, pressure=1))
        self.report["peers"] = [teammate(3, **hunt, pressure=1)]
        await self.link.pump()
        self.assertEqual(self.sent["payload"]["support"], hunt)
        self.assertEqual(self.file.read_bytes(), b"")

    async def test_five_distinct_peers_or_no_projection(self):
        members = [7, 8, 9, 10, 11, 12]
        peers = []
        for n in members[1:]:
            peer = teammate(n)
            peer["source"].update(
                characterId=n, sessionId=f"{n:032x}", workbench=f"w{n}", instanceId=f"i{n}", runId=f"r{n}"
            )
            peer["payload"]["coordination"].update(party_member_ids=members, character_id=n)
            peers.append(peer)
        for seq, key in enumerate((None, "workbench", "sessionId", "characterId"), 1):
            self.publish(seq, party_member_ids=members, visible_ids=members[1:])
            self.report["peers"] = peers
            if key:
                with patch.dict(peers[-1]["source"], {key: peers[0]["source"][key]}):
                    await self.link.pump()
                    self.assertEqual(self.file.read_bytes(), b"")
            else:
                await self.link.pump()
                self.assertEqual(len(self.file.read_bytes().splitlines()), 6)

    def test_wire_rejects_malformed_groups_and_unlisted_fields(self):
        rows = [dict(stat=f"A_{n}", disease=True, value=-(2**31), source=2**31 - 1) for n in range(32)]
        event = teammate(**HP, states=rows)
        options = {"binding": event["source"], "now": NOW}
        self.assertTrue(validate_event("state.update", event, options)["ok"])
        for change in (
            dict(activity="unknown"),
            dict(pressure=False),
            dict(pressure=None),
            dict(pressure=1),
            dict(pressure="true"),
            dict(pressure=True, activity="idle"),
            dict(pressure=True, activity="busy"),
            dict(pressure=True, hp=80),
            dict(secret=True),
            dict(hp=0),
            dict(hp=True),
            dict(max_hp=11),
            dict(mp=-1),
            dict(mp=1),
            dict(max_mp=2**31),
            dict(mp=0.1),
            dict(states=None),
            dict(states=[BUFF, BUFF]),
            dict(states=[*rows, BUFF]),
            dict(states=[None]),
            *[
                dict(states=[{**BUFF, **change}])
                for change in (
                    dict(stat="A\n"),
                    dict(stat="A" * 49),
                    dict(stat="_A"),
                    dict(stat="a,b"),
                    dict(stat="中"),
                    dict(disease=1),
                    dict(value=2**31),
                    dict(source=-(2**31) - 1),
                    dict(remaining_ms=-1),
                    dict(extra=True),
                )
            ],
        ):
            with self.subTest(change=change):
                event["payload"]["support"] = {"activity": "hunt", **HP, **change}
                self.assertEqual(validate_event("state.update", event, options)["code"], "invalid_payload")
        for invalid in (None, {}, {"activity": "idle", "hp": 10}, {"activity": "hunt", "pressure": True}):
            event["payload"]["support"] = invalid
            self.assertFalse(validate_event("state.update", event, options)["ok"])

    async def test_invalid_peer_or_ack_revokes_the_whole_projection(self):
        for i, (target, change) in enumerate(
            (
                ("ack", {"ok": 1}),
                ("ack", {"code": "duplicate"}),
                ("ack", {"support": None}),
                ("report", {"forMessage": "old"}),
                ("report", {"peers": [None]}),
                ("report", {"peers": [teammate()] * 6}),
                ("peer", {"sequence": 7}),
                ("peer", {"observedAt": NOW + 1}),
                ("peer", {"expiresAt": NOW}),
                ("peer", {"expiresAt": NOW + 2001}),
                ("peer", {"context": {"attempt": 1}}),
                ("source", {"environment": "live"}),
                ("source", {"sessionId": SESSION}),
                ("source", {"workbench": "花花"}),
                ("source", {"sessionId": "中文"}),
                ("source", {"characterId": 7}),
                ("source", {"instanceId": None}),
                ("payload", {"mapId": 43}),
                ("payload", {"support": {"activity": "idle", "hp": 2}}),
                ("coordination", {"policy": "off"}),
                ("coordination", {"party_id": 7}),
                ("coordination", {"party_generation": None}),
                ("coordination", {"party_member_ids": [7, 8, 9]}),
                ("coordination", {"party_member_ids": [7, 8, 8]}),
                ("coordination", {"visible_ids": [7, 7]}),
                ("coordination", {"players_complete": False}),
                ("local", {"visible_ids": []}),
                ("local", {"party_status": "none"}),
                ("local", {"policy": "off"}),
            )
        ):
            with self.subTest(target=target, change=change):
                self.publish(2 * i + 1)
                await self.link.pump()
                self.assertTrue(self.file.read_bytes())
                self.publish(2 * i + 2, **(change if target == "local" else {}))
                if target != "local":
                    payload = self.peer["payload"]
                    parts = dict(
                        ack=self.ack,
                        report=self.report,
                        peer=self.peer,
                        source=self.peer["source"],
                        payload=payload,
                        coordination=payload["coordination"],
                    )
                    parts[target].update(change)
                await self.link.pump()
                self.assertEqual(self.file.read_bytes(), b"")

    async def test_advice_and_heartbeat_survive_failed_support_write(self):
        self.file.mkdir()
        self.publish(1, eligible=True, request_id="r-1", goal_id="g-1")
        self.ack["advice"] = dict(
            kind="shared", forMessage=self.report["forMessage"], peerId=8, observedAt=NOW, expiresAt=NOW + 2000
        )
        (self.folder / "hunt.jsonl").write_text(point(1))
        await self.link.pump()
        self.assertTrue((self.folder / "advice.conf").read_bytes())
        self.assertEqual(self.events, ["session.hello", "state.update", "presence.heartbeat", "telemetry.samples"])
        self.assertEqual(self.link.last_state, 1)

    async def test_replay_disconnect_and_changed_scene_cannot_refresh(self):
        await self.link.pump()
        self.assertTrue(self.file.read_bytes())
        self.link.reset()
        await self.link.pump()
        await self.link.pump()
        self.assertEqual(self.file.read_bytes(), b"")

        async def changed(name, event):
            if event["sequence"] == 2:
                self.publish(3, party_generation=4)
            else:
                self.link.reset()
            return dict(ok=True, support=dict(forMessage=event["messageId"], peers=[self.peer]))

        self.link.call = changed
        self.publish(2)
        await self.link.pump()
        self.assertEqual(self.file.read_bytes(), b"")
        await self.link.pump()
        self.assertEqual(self.file.read_bytes(), b"")
        self.assertEqual(self.link.last_state, 0)
