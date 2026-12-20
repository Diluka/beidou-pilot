"""离线传输契约测试；仅网络、原生桥和时钟使用替身。"""

import asyncio
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from unittest import IsolatedAsyncioTestCase, TestCase, skipUnless
from unittest.mock import patch

from beidou_pilot.bot_link import HuntReader
from beidou_pilot.bot_link.__main__ import CAPABILITIES, Link, clock, connect, main
from beidou_pilot.coop_protocol import validate_event

NOW = 1800000000000
SESSION = "a" * 32
MACHINE = {"environment": "dev", "workbench": "花花", "runId": "r7"}
RUN = f"{SESSION}:1"


def point(seq, **fields):
    sample = dict(
        schema=1,
        character_id=7,
        map_id=42,
        scene_generation=3,
        ts_ms=NOW - 1000,
        elapsed_ms=seq * 1000,
        run=RUN,
        seq=seq,
    )
    if "end_reason" not in fields:
        sample.update(phase="fight", mode="solo")
    return json.dumps({**sample, **fields}) + "\n"


class LogTest(TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.folder = Path(directory.name)
        self.current = self.folder / "hunt.jsonl"
        self.previous = self.folder / "hunt.1.jsonl"
        self.reader = HuntReader(self.folder, 7, {})

    def test_local_audit_does_not_drop_or_extend_telemetry(self):
        self.current.write_text(
            point(
                1,
                exp=20,
                max_hp=100,
                max_mp=90,
                buff_stats=["ACC"],
                assists=[{"target_session": SESSION}],
                assist_dropped=1,
                order_version=9,
                verdict={"reason": "keep_work"},
            )
            + point(2, exp=22, private="secret", max_hp=100)
        )
        self.assertEqual([json.loads(point(1, exp=20))], self.reader.poll())

    def test_partial_line_rotation_and_crash(self):
        self.current.write_text(point(1) + point(2).rstrip())
        self.assertEqual([1], [p["seq"] for p in self.reader.poll()])
        self.assertFalse(self.reader.acknowledge({"ok": True}))
        with self.current.open("a") as file:
            file.write("\n" + point(3, end_reason="stopped"))
        self.current.rename(self.previous)
        self.current.write_text(point(1, run=f"{SESSION}:2"))
        self.assertEqual([1], [p["seq"] for p in self.reader.poll()])
        self.assertTrue(self.reader.acknowledge({"ok": True, "cursor": 1, "committed": [1]}))
        self.assertEqual([2, 3], [p["seq"] for p in self.reader.poll()])
        restarted = HuntReader(self.folder, 7, {f"{RUN}:7:42:3": 1, f"{RUN}:7:42:4": 99})
        self.assertEqual(self.reader.poll(), restarted.poll())
        self.assertEqual(restarted.poll()[-1]["end_reason"], "stopped")
        self.assertTrue(restarted.acknowledge({"ok": True, "cursor": 3, "committed": [2, 3]}))
        self.assertEqual(f"{SESSION}:2", restarted.poll()[0]["run"])

    def test_backlog_partial_ack_gap_and_private_fields(self):
        self.current.write_text(
            "{broken\n"
            + point(1, character_id=8)
            + point(2, private="secret")
            + "".join(point(i) for i in range(3, 80))
        )
        batch = self.reader.poll()
        self.assertEqual([p["seq"] for p in batch], list(range(3, 67)))
        self.assertFalse(self.reader.acknowledge({"ok": False, "cursor": 66, "committed": [3]}))
        self.assertFalse(self.reader.acknowledge({"ok": True, "cursor": True, "committed": [3]}))
        self.assertTrue(self.reader.acknowledge({"ok": True, "cursor": 0, "committed": [3, 5]}))
        self.assertEqual([4, 6], [p["seq"] for p in self.reader.poll()[:2]])
        self.assertTrue(self.reader.acknowledge({"ok": True, "cursor": 66, "committed": []}))
        self.assertEqual(67, self.reader.poll()[0]["seq"])

    def test_does_not_follow_log_symlink(self):
        private = self.folder / "other"
        private.write_text(point(1))
        self.current.symlink_to(private)
        self.assertEqual(self.reader.poll(), [])

    def test_lost_contiguous_cursor_replays_both_files_only_once(self):
        self.previous.write_text(point(1))
        self.current.write_text(point(2))
        for seq in (1, 2):
            self.assertEqual([seq], [p["seq"] for p in self.reader.poll()])
            self.assertTrue(self.reader.acknowledge({"ok": True, "cursor": seq, "committed": [seq]}))
        with self.current.open("a") as file:
            file.write(point(3))
        self.assertEqual([3], [p["seq"] for p in self.reader.poll()])
        self.assertTrue(self.reader.acknowledge({"ok": True, "cursor": 0, "committed": [3]}))
        self.assertEqual([1], [p["seq"] for p in self.reader.poll()])
        self.assertTrue(self.reader.acknowledge({"ok": True, "cursor": 1, "committed": [1]}))
        self.assertEqual([2, 3], [p["seq"] for p in self.reader.poll()])
        self.assertTrue(self.reader.acknowledge({"ok": True, "cursor": 0, "committed": [2, 3]}))
        self.assertEqual(self.reader.poll(), [])

    def test_optional_process_exit_is_not_a_gui_failure(self):
        script = (Path(__file__).resolve().parents[2] / "docker/gui/bootstrap.sh").read_text()
        start = script.split("game_pid=$!", 1)[1].split("while true;", 1)[0]
        with TemporaryDirectory() as directory:
            result = subprocess.run(
                [
                    "bash",
                    "-eu",
                    "-c",
                    """
                run_dir=$1; desktop_pids=(); BEIDOU_COOP=1; PYTHONPATH=/fixture
                python3() { exit 7; }
                """
                    + start
                    + """
                wait "${desktop_pids[0]}" || test $? = 7
                echo running
                """,
                    "test",
                    directory,
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(result.stdout, "running\n")


class LinkTest(IsolatedAsyncioTestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.folder = self.root / "bot"
        self.folder.mkdir()
        self.enterContext(patch.dict(os.environ, BEIDOU_BOT_ROOT=str(self.folder)))
        self.clock = self.enterContext(patch("beidou_pilot.bot_link.__main__.clock", return_value=NOW))
        self.link = Link(self.root, MACHINE, 7, self.receive)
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
        self.events = []
        self.ack = {}
        self.state(1)

    def state(self, seq, session=SESSION, stamp=NOW):
        state = self.folder / "state.json"
        state.write_text(
            json.dumps(
                dict(
                    session_id=session,
                    mode="agent",
                    ts_ms=stamp,
                    x=-100,
                    y=100,
                    map_id=42,
                    scene_generation=3,
                    last_command="secret",
                    coordination=dict(
                        schema=2,
                        character_id=7,
                        policy="off",
                        sample_seq=seq,
                        eligible=False,
                        party_status="none",
                        reason="disabled",
                        arbitrary="not allowed",
                    ),
                )
            )
        )
        os.utime(state, ns=(stamp * 1000000, stamp * 1000000))

    async def receive(self, name, event):
        result = validate_event(
            name,
            event,
            {"now": self.clock.return_value, "binding": MACHINE if name == "telemetry.samples" else event["source"]},
        )
        self.assertTrue(result["ok"], result)
        self.events.append((name, event))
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
        return self.ack if name == "telemetry.samples" else {"ok": True}

    async def test_state_first_no_ack_retry_and_stale_frame(self):
        logfile = self.folder / "hunt.jsonl"
        logfile.write_text(point(1))
        await self.link.pump()
        await self.link.pump()
        self.assertEqual(
            [n for n, _ in self.events], ["session.hello", "state.update", "presence.heartbeat", "telemetry.samples"]
        )
        state = self.events[1][1]
        self.assertEqual(state["observedAt"], NOW)
        self.assertEqual(state["expiresAt"], NOW + 2500)
        self.assertEqual(state["payload"]["coordination"]["policy"], "off")
        self.assertNotIn("arbitrary", state["payload"]["coordination"])
        self.assertNotIn("last_command", state["payload"])
        batch = self.events[-1][1]
        self.assertEqual(batch["source"]["sessionId"], SESSION)
        self.assertEqual(batch["observedAt"], NOW - 1000)
        self.state(2)
        self.link.retry_at = 0
        self.ack = {"ok": True, "cursor": 1, "committed": [1]}
        await self.link.pump()
        self.assertEqual([n for n, _ in self.events[-2:]], ["state.update", "telemetry.samples"])
        self.assertEqual(batch["messageId"], self.events[-1][1]["messageId"])
        self.assertEqual(logfile.read_text(), point(1))
        await self.link.pump()
        self.assertEqual(len(self.events), 6)
        self.clock.return_value += 2500
        await self.link.pump()
        self.assertEqual(self.events[-1][1]["source"], MACHINE)
        self.assertFalse(self.link.apply("assignment.update", {})["ok"])

    async def test_missed_publication_does_not_rebind_or_extend_the_old_state(self):
        await self.link.pump()
        await self.link.pump()
        self.events.clear()
        with patch.object(self.link, "current", return_value=None):
            self.clock.return_value += 500
            await self.link.pump()
            self.assertFalse(self.link.apply("assignment.update", {})["ok"])
            self.assertEqual(self.events, [])
        self.state(2, stamp=NOW + 500)
        await self.link.pump()
        self.assertEqual([name for name, _ in self.events], ["state.update"])
        self.clock.return_value += 2500
        await self.link.pump()
        self.assertEqual(self.events[-1][0], "session.hello")
        self.assertEqual(self.events[-1][1]["source"], MACHINE)

    async def test_reconnect_replays_unconfirmed_points_without_renewing_observation(self):
        (self.folder / "hunt.jsonl").write_text(point(5, gap=True))
        await self.link.pump()
        await self.link.pump()
        first = self.events[1][1]
        self.link.reset()
        self.clock.return_value += 2100
        await self.link.pump()
        await self.link.pump()
        repeated = [msg for name, msg in self.events if name == "state.update"]
        self.assertEqual([first, first], repeated)
        self.assertEqual(
            [5, 5], [msg["payload"]["samples"][0]["seq"] for name, msg in self.events if name == "telemetry.samples"]
        )

    async def test_assignment_retries_same_envelope_until_ack_or_replacement(self):
        await self.link.pump()
        state = self.link.current()
        self.enterContext(patch.object(self.link, "current", return_value=state))
        replies = []
        answers = iter([{}, {"ok": False, "code": "busy"}, {"ok": True}, {}, {}, {"ok": False, "code": "duplicate"}])

        async def receive(name, event):
            if name == "assignment.result":
                replies.append(event.copy())
                return next(answers)
            return {"ok": True}

        def update(revision, phase, result):
            assignment = {"revision": revision, "phase": phase, "lease_until_ms": NOW + 1500}
            self.link.writer.current = {
                "context": {"attempt": 1},
                "payload": {"assignmentId": "p1", "assignment": assignment},
            }
            state["payload"]["coordination"]["applied"] = {**assignment, "result": result}

        self.link.call = receive
        update(1, "hold", "hold")
        await self.link.pump()
        self.assertIsNone(self.link.writer.reported)
        await self.link.pump()
        self.assertIsNone(self.link.writer.reported)
        state.update(sequence=2, observedAt=NOW + 100)
        self.clock.return_value += 100
        await self.link.pump()
        await self.link.pump()
        self.assertEqual([replies[0]] * 3, replies)
        self.assertEqual(self.link.writer.reported, "accepted")
        update(2, "active", "active")
        await self.link.pump()
        update(3, "release", "released")
        await self.link.pump()
        await self.link.pump()
        await self.link.pump()
        self.assertEqual([r["payload"]["result"] for r in replies[3:]], ["observed", "released", "released"])
        self.assertEqual(replies[-2], replies[-1])
        self.assertEqual(self.link.writer.reported, "released")
        self.clock.return_value = NOW + 1500
        update(4, "hold", "hold")
        await self.link.pump()
        self.assertEqual(len(replies), 6)

    async def test_late_credential_backoff_and_rejection_until_rotation(self):
        prefix = "beidou_pilot.bot_link.__main__."
        self.enterContext(patch.dict(os.environ, CLIENT_ROOT=str(self.root), BEIDOU_WORKBENCH_ENV="dev"))
        runtime = self.enterContext(patch(prefix + "load_runtime")).return_value
        runtime.character_id, runtime.run_id = 7, "r7"
        first = ({**MACHINE, "token": "first", "url": "http://example.invalid"}, NOW)
        second = ({**first[0], "token": "second"}, NOW + 1)
        self.enterContext(patch(prefix + "publication", side_effect=[None, first, first, first, first, second]))
        pause = self.enterContext(patch(prefix + "asyncio.sleep"))
        dial = self.enterContext(patch(prefix + "connect", side_effect=[False, False, True, asyncio.CancelledError]))
        with self.assertRaises(asyncio.CancelledError):
            await main()
        self.assertEqual([1, 1, 2, 1, 1], [call.args[0] for call in pause.await_args_list])
        self.assertEqual(
            ["first", "first", "first", "second"], [call.args[1]["token"] for call in dial.await_args_list]
        )

    async def test_machine_only_before_login_changed_character_and_replaced_agent(self):
        self.native["ready"] = False
        await self.link.pump()
        self.assertEqual(self.events[-1][1]["source"], MACHINE)
        self.native["ready"] = True
        await self.link.pump()
        await self.link.pump()
        for key, value in (("character", {"id": 8}), ("map_id", 0), ("run_id", "old"), ("scripts", [])):
            with self.subTest(key=key), patch.dict(self.native, {key: value}):
                self.assertIsNone(self.link.current())
        new = "b" * 32
        self.native["scripts"][0]["id"] = new
        self.state(1, new)
        (self.folder / "hunt.jsonl").write_text(point(1, end_reason="cancelled"))
        await self.link.pump()
        self.assertEqual(self.events[-1][1]["source"]["sessionId"], new)
        await self.link.pump()
        self.assertEqual(self.events[-1][0], "telemetry.samples")
        self.assertEqual(self.events[-1][1]["source"], MACHINE)
        prior = self.events[-1][1]["sequence"]
        self.link.reset()
        await self.link.pump()
        self.assertGreater(self.events[-1][1]["sequence"], prior)
        self.assertEqual(self.events[-1][0], "session.hello")


@skipUnless(os.environ.get("BEIDOU_LINK_INTEROP") == "1", "单独运行：需 GUI 通信依赖及 Web 依赖")
class GatewayTest(IsolatedAsyncioTestCase):
    async def test_real_websocket_and_cursor(self):
        # 真正的 /bots 和两端协议。仅 ACK 持久层替换为内存接收器，不能作为入库证据。
        script = """
        import { createServer } from 'node:http';
        import { attachGateway } from './lib/coop/gateway.ts';
        const server = createServer();
        const gateway = attachGateway(server, {
          onDisconnect() {},
          async onBot(name, event) {
            if (name === 'telemetry.samples') {
              const seq = event.payload.samples.map(p => p.seq);
              console.log(name, ...seq);
              return { ok: true, cursor: seq.at(-1), committed: seq };
            }
            console.log(name);
            return { ok: true, cursors: {[process.env.TEST_RUN]: 1} };
          }
        }, { root: process.argv[1], authenticated: async () => false });
        server.listen(0, '127.0.0.2', () => console.log(server.address().port));
        process.stdin.once('data', async () => { await gateway.close(); process.exit(0); });
        """
        with TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            role = root / "private/workbenches/dev/花花"
            runtime = role / "runtime/default/r7"
            registration = root / "private/coop-bindings/dev/花花"
            for path in [registration, runtime / "runtime/bridge", runtime / "state", role / "bot"]:
                path.mkdir(parents=True)
            token = "b" * 64
            (registration / "registration.json").write_text(
                json.dumps(
                    dict(
                        runId="r7",
                        characterId=7,
                        address="127.0.0.1",
                        containerId="c",
                        tokenHash=sha256(token.encode()).hexdigest(),
                    )
                )
            )
            (runtime.parent / "host.json").write_text(json.dumps(dict(run_id="r7", character_id=7, container_id="c")))
            (runtime / "state/container.json").write_text(
                json.dumps(
                    dict(
                        backend="beidou",
                        instance="default",
                        run_id="r7",
                        character_id=7,
                        container_id="c",
                        image="test",
                        source_revision="fixture",
                        pid=os.getpid(),
                        run_dir=directory,
                        world=0,
                        channel=0,
                        target={},
                        target_ip="127.0.0.1",
                        target_container_id="test",
                        started_at="test",
                    )
                )
            )
            self.enterContext(patch.dict(os.environ, RUN_ID="r7", HOSTNAME="c", BEIDOU_BOT_ROOT=str(role / "bot")))
            server = await asyncio.create_subprocess_exec(
                "node",
                "--input-type=module",
                "-e",
                script,
                directory,
                cwd=Path(__file__).resolve().parents[2] / "web",
                env={**os.environ, "BEIDOU_COOP_DEV_NET": "127.0.0", "TEST_RUN": f"{RUN}:7:42:3"},
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
            )
            try:
                async with asyncio.timeout(12):
                    port = int(await server.stdout.readline())
                    credential = {**MACHINE, "token": token, "url": f"http://127.0.0.2:{port}"}
                    self.assertTrue(await connect(runtime, {**credential, "token": "0" * 64}, 7))
                    now = clock()
                    (runtime / "runtime/bridge/state.json").write_text(
                        json.dumps(
                            dict(
                                run_id="r7",
                                instance_id="i7",
                                ready=True,
                                observed_at_ms=now,
                                map_id=42,
                                scene_generation=3,
                                character={"id": 7},
                                scripts=[{"id": SESSION, "status": "running"}],
                            )
                        )
                    )
                    (role / "bot/state.json").write_text(
                        json.dumps(
                            dict(
                                session_id=SESSION,
                                mode="agent",
                                ts_ms=now,
                                x=3,
                                y=-4,
                                map_id=42,
                                scene_generation=3,
                                coordination=dict(
                                    schema=2,
                                    sample_seq=1,
                                    character_id=7,
                                    eligible=False,
                                    policy="off",
                                    party_status="none",
                                ),
                            )
                        )
                    )
                    (role / "bot/hunt.jsonl").write_text(point(1, ts_ms=now - 1000) + point(2, ts_ms=now))
                    client = asyncio.create_task(connect(runtime, credential, 7))
                    self.addCleanup(client.cancel)
                    for line in ("session.hello", "state.update", "presence.heartbeat", "telemetry.samples 2"):
                        self.assertEqual((await server.stdout.readline()).decode().strip(), line)
                    server.stdin.write(b"close")
                    self.assertEqual(await server.wait(), 0)
                    self.assertFalse(await client)
            finally:
                if server.returncode is None:
                    server.kill()
                    await server.wait()
