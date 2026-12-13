"""Offline botfleet protocol replay: synthetic workbenches, clock and manager publications."""

from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from tools import bot_fleet as fleet


class FleetTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.config = Path("private/botfleet/alpha.ini")
        (self.root / self.config).parent.mkdir(parents=True)
        self.now = 1_800_000_000_000
        self.states = {}
        self.configure(2)

    def configure(self, count):
        text = "[party]\nschema = 1\nid = alpha\nenvironment = dev\n"
        for i in reversed(range(1, count + 1)):
            name = f"dev/角色{i}"
            (self.root / "private/workbenches" / name / "bot").mkdir(parents=True, exist_ok=True)
            text += f'[bot "b{i}"]\nworkbench = {name}\n'
        (self.root / self.config).write_text(text)
        self.party = fleet.load_party(self.root, self.config)
        self.bots = list(self.party.bots)
        self.service = fleet.Fleet(self.party)
        for i, bot in enumerate(self.bots, 1):
            c = dict(
                schema=1,
                policy="auto",
                eligible=True,
                reason=None,
                sample_seq=0,
                character_id=i,
                request_id=f"hunt-{i}",
                goal_id="f" * 32 + ":g1",
                players_complete=True,
                visible_ids=[j for j in range(1, count + 1) if j != i],
                terrain_left=-669,
                terrain_right=2649,
                applied=None,
            )
            self.states[bot] = dict(
                mode="agent",
                session_id=f"{i:032x}",
                x=123,
                y=12,
                hp=9,
                max_hp=10,
                map_id=42,
                scene_generation=i + 1,
                coordination=c,
            )

    def publish(self, elapsed, bots=None):
        self.now += elapsed
        for bot in self.bots if bots is None else bots:
            state = self.states[bot]
            state["coordination"]["sample_seq"] += 1
            path = self.party.bots[bot] / "state.json"
            path.write_text(json.dumps(state))
            os.utime(path, ns=(self.now * 10**6,) * 2)

    def step(self, elapsed, bots=None):
        self.publish(elapsed, bots)
        return self.service.tick(self.now)

    def wire(self, bot):
        lines = (self.party.bots[bot] / "coord.conf").read_text().splitlines()
        self.assertEqual(len(lines), 19)
        msg = dict(line.split("=") for line in lines)
        self.assertEqual(msg["bot_id"], bot)
        self.assertEqual(msg["party_id"], "alpha")
        self.assertEqual(msg["schema"], "1")
        self.assertRegex(msg["epoch"], "^[a-f0-9]{32}$")
        return msg

    def ack(self, bot, result, **changes):
        msg = self.wire(bot)
        for field in ("party_id", "bot_id", "issued_ms", "schema"):
            del msg[field]
        for field in (
            "revision",
            "generation",
            "map_id",
            "scene_generation",
            "character_id",
            "x_min",
            "x_max",
            "assist_px",
            "lease_until_ms",
        ):
            msg[field] = int(msg[field])
        msg["x_max_inclusive"] = msg["x_max_inclusive"] == "1"
        self.states[bot]["coordination"]["applied"] = dict(msg, result=result, hunt_version=12) | changes

    def attach(self):
        self.party.directory.mkdir(exist_ok=True)
        self.service.start(self.now)
        self.step(0)
        self.assertEqual(self.step(1000)["maps"]["42"]["phase"], "attaching")
        for bot in self.bots:
            self.ack(bot, "hold")
        self.assertEqual(self.step(500)["maps"]["42"]["phase"], "activating")
        for bot in self.bots:
            self.ack(bot, "active")
        state = self.step(500)
        self.assertEqual(state["maps"]["42"]["phase"], "steady")
        return state

    def test_preview_and_stability_require_distinct_samples(self):
        self.assertFalse(self.service.tick(self.now, preview=True)["maps"])
        a, b = self.bots
        self.step(0, [a])
        self.assertEqual(self.service.tick(self.now, preview=True)["maps"]["42"]["reason"], "member_count")
        self.step(0, [b])
        info = self.service.tick(self.now, preview=True)["maps"]["42"]
        self.assertEqual(info["ranges"][a], dict(x_min=-669, x_max=990, x_max_inclusive=False, assist_px=20))
        self.assertFalse(self.party.directory.exists())
        self.step(999)
        self.step(1, [a])
        self.assertFalse((self.party.bots[a] / "coord.conf").exists())
        self.assertEqual(self.step(2501, [])["bots"][a]["reason"], "observation_stale")

    def test_no_partial_groups(self):
        self.configure(3)
        a, b, c = self.bots
        ca = self.states[a]["coordination"]
        for updates, reason in [
            ({"visible_ids": [2]}, "peer_unconfirmed"),
            ({"visible_ids": [2, 3, 3]}, "peer_unconfirmed"),
            ({"visible_ids": [2, 3], "players_complete": False}, "incomplete"),
            ({"players_complete": True, "terrain_left": -660}, "bounds_conflict"),
        ]:
            ca.update(updates)
            self.assertEqual(self.step(1000)["maps"]["42"]["reason"], reason)
        ca.update(terrain_left=-669)
        self.states[c]["map_id"] = 43
        self.assertEqual(self.step(1000)["maps"]["43"]["reason"], "member_count")
        self.party.directory.mkdir()
        self.assertEqual(self.step(1000)["maps"]["42"]["phase"], "attaching")
        self.assertFalse((self.party.bots[c] / "coord.conf").exists())
        self.states[c]["map_id"] = 42
        self.assertEqual(self.step(500)["maps"]["42"]["reason"], "members_changed")
        self.assertEqual(self.wire(b)["phase"], "release")
        for bot in (a, b):
            self.ack(bot, "released")
        self.step(500)
        self.assertEqual(self.step(1000)["maps"]["42"]["generation"], 2)
        self.assertEqual(self.wire(c)["phase"], "hold")

    def test_bands(self):
        for count in range(2, 7):
            self.assertEqual(fleet.bands(0, count - 1, count), [])
            for width in (count, 5 * count, 3318):
                ranges = fleet.bands(-669, width - 669, count)
                self.assertEqual(len(ranges), count)
                self.assertEqual(ranges[0].x_min, -669)
                self.assertEqual(ranges[-1].x_max, width - 669)
                self.assertTrue(ranges[-1].x_max_inclusive)
                for left, right in zip(ranges, ranges[1:]):
                    self.assertFalse(left.x_max_inclusive)
                    self.assertEqual(left.x_max, right.x_min)
                    self.assertEqual(left.assist_px, min(20, width // (2 * count)))
        self.configure(6)
        self.attach()

    def test_full_barrier_and_renewal(self):
        a, b = self.bots
        self.party.directory.mkdir()
        self.step(0)
        self.step(1000)
        self.ack(a, "hold")
        for field, bad in (("revision", 2), ("epoch", "e" * 32), ("goal_id", "stale"), ("generation", 2)):
            self.ack(b, "hold", **{field: bad})
            self.assertEqual(self.step(500)["maps"]["42"]["waiting"], {b: 1})
            self.assertEqual(self.wire(a)["phase"], "hold")
        self.ack(b, "hold")
        self.assertEqual(self.step(500)["maps"]["42"]["phase"], "activating")
        self.ack(a, "active")
        self.ack(b, "active", assist_px=0)
        self.assertEqual(self.step(500)["maps"]["42"]["phase"], "activating")
        self.ack(b, "positioning")
        self.assertEqual(self.step(500)["maps"]["42"]["phase"], "positioning")
        self.ack(b, "active")
        self.assertEqual(self.step(500)["maps"]["42"]["phase"], "steady")
        self.ack(a, "positioning")
        self.assertEqual(self.step(500)["maps"]["42"]["phase"], "positioning")
        info = self.step(2000)["maps"]["42"]
        self.assertEqual(info["waiting"], {a: 3, b: 3})
        self.assertEqual(info["confirmed"][b]["lease_until_ms"], self.now + 4000)
        self.assertEqual(info["sent"][b]["lease_until_ms"], self.now + 8000)
        self.ack(a, "active")
        self.assertEqual(self.step(2000)["maps"]["42"]["waiting"], {b: 3})
        self.assertEqual(self.step(500)["maps"]["42"]["reason"], "lease_expired")
        self.assertEqual(self.wire(a)["phase"], "release")
        self.assertEqual(int(self.wire(b)["lease_until_ms"]), self.now + 5500)

    def test_withdrawn_hold_cannot_combine_with_later_peer_ack(self):
        a, b = self.bots
        self.party.directory.mkdir()
        self.step(0)
        self.step(1000)
        self.ack(a, "hold")
        self.step(500)
        self.states[a]["coordination"]["applied"] = None
        self.ack(b, "hold")
        self.assertEqual(self.step(500)["maps"]["42"]["reason"], "unconfirmed")
        self.assertEqual(self.wire(b)["phase"], "release")

    def test_unrelated_active_ack_cannot_renew_a_plan(self):
        self.attach()
        a, b = self.bots
        self.step(2000)
        self.ack(a, "active", generation=99)
        self.assertEqual(self.step(1500)["maps"]["42"]["reason"], "unconfirmed")
        self.assertEqual(self.wire(b)["phase"], "release")

    def test_positioning_timeout_despite_renewals(self):
        self.attach()
        self.ack(self.bots[0], "positioning")
        self.step(500)
        for _ in range(29):
            for bot in self.bots:
                self.ack(bot, "positioning")
            self.assertEqual(self.step(1000)["maps"]["42"]["phase"], "positioning")
        self.assertEqual(self.step(1000)["maps"]["42"]["reason"], "band_unreachable")

    def test_lost_peer_and_restart(self):
        self.attach()
        a, b = self.bots
        old = self.wire(a)
        self.service = fleet.Fleet(self.party)
        self.service.start(self.now)
        self.assertEqual(self.wire(a)["phase"], "release")
        self.assertEqual(self.wire(a)["epoch"], old["epoch"])
        self.assertEqual(self.step(1000)["maps"]["42"]["phase"], "detaching")
        self.ack(a, "released")
        self.step(1000)
        self.assertEqual(self.wire(b)["phase"], "release")
        self.step(5500)
        self.step(1000)
        self.assertNotEqual(self.wire(b)["epoch"], old["epoch"])
        self.assertEqual(self.wire(b)["phase"], "hold")
        self.states[a]["coordination"]["visible_ids"] = []
        self.assertEqual(self.step(500)["maps"]["42"]["reason"], "peer_unconfirmed")
        self.assertEqual(self.wire(b)["phase"], "release")

    def test_missing_observation_does_not_refresh_age(self):
        self.configure(3)
        self.attach()
        a, b, c = self.bots
        (self.party.bots[c] / "state.json").write_text("{")
        self.step(2000, [a, b])
        self.assertEqual(self.step(501, [a, b])["maps"]["42"]["reason"], "observation_stale")
        self.assertEqual(self.wire(a)["phase"], "release")
        self.ack(a, "released")
        self.ack(b, "released")
        self.assertEqual(self.step(1000, [a, b])["maps"]["42"]["phase"], "detaching")
        self.assertEqual(self.step(1000, [a, b])["maps"]["42"]["phase"], "detaching")
        self.assertEqual(self.wire(a)["phase"], "release")

    def test_partial_write_and_persistent_backoff(self):
        self.party.directory.mkdir()
        a, b = self.bots
        self.step(0)
        original = self.service.write

        def fail_once(bot, msg):
            if bot == b:
                raise OSError("full")
            original(bot, msg)

        with patch.object(self.service, "write", side_effect=fail_once):
            self.assertEqual(self.step(1000)["maps"]["42"]["reason"], "write_failed")
        self.assertEqual(self.wire(a)["phase"], "release")
        self.ack(a, "released")
        for delay in (10000, 20000):
            self.service = fleet.Fleet(self.party)
            self.service.start(self.now)
            info = self.step(0)["maps"]["42"]
            self.assertEqual(info["retry_ms"], self.now + delay)
            self.step(delay)
            self.assertEqual(self.step(1000)["maps"]["42"]["phase"], "attaching")
            self.assertEqual(self.step(2501)["maps"]["42"]["reason"], "hold_timeout")
            for bot in self.bots:
                self.ack(bot, "released")
        self.assertEqual(self.step(100000)["maps"]["42"]["reason"], "paused")
        self.service.start(self.now, retry=True)
        self.assertEqual(self.step(0)["maps"]["42"]["reason"], "stabilizing")

    def test_status_checks_heartbeat_and_lease(self):
        state = self.attach()
        file = self.party.directory / "service-state.json"
        file.write_text(json.dumps(state))
        self.assertEqual(self.service.status(self.now)["maps"]["42"]["phase"], "steady")
        self.assertEqual(self.service.status(self.now + 2501)["maps"]["42"]["reason"], "heartbeat_stale")
        state["maps"]["42"]["confirmed"][self.bots[0]]["lease_until_ms"] = self.now + 1500
        file.write_text(json.dumps(state))
        self.assertEqual(self.service.status(self.now)["maps"]["42"]["reason"], "lease_expired")

    def test_run_releases_on_sigterm(self):
        self.publish(0)
        handlers = {}

        def clock():
            return self.now * 10**6

        path = self.party.directory / "service-state.json"

        def after_poll(seconds):
            state = json.loads(path.read_text())
            if state["maps"]["42"]["phase"] == "attaching":
                handlers[fleet.signal.SIGTERM]()
                return
            self.assertLess(self.now, 1_800_000_003_000)
            self.publish(round(seconds * 1000))

        with (
            patch.object(fleet.subprocess, "check_output", return_value=str(self.root / ".git")),
            patch.object(fleet.signal, "signal", side_effect=handlers.__setitem__),
            patch.object(fleet.time, "time_ns", side_effect=clock),
            patch.object(fleet.time, "monotonic_ns", side_effect=clock),
            patch.object(fleet.time, "sleep", side_effect=after_poll),
        ):
            self.assertEqual(fleet.main(["run", str(self.config)]), 0)
        self.assertTrue(json.loads(path.read_text())["stopped"])
        for bot in self.bots:
            self.assertEqual(self.wire(bot)["phase"], "release")

    def test_new_identity_restarts_barrier_and_incomplete_view_expires(self):
        self.attach()
        a, b = self.bots
        self.states[a]["scene_generation"] += 1
        self.assertEqual(self.step(500)["maps"]["42"]["reason"], "identity_changed")
        self.ack(b, "released")
        self.step(500)
        self.assertEqual(self.step(1000)["maps"]["42"]["generation"], 2)
        for bot in self.bots:
            self.assertEqual(self.wire(bot)["phase"], "hold")
            self.ack(bot, "hold")
        self.step(500)
        for bot in self.bots:
            self.ack(bot, "active")
        self.step(500)
        self.states[b]["coordination"]["players_complete"] = False
        self.assertEqual(self.step(2000)["maps"]["42"]["phase"], "steady")
        self.assertEqual(self.step(501)["maps"]["42"]["reason"], "observation_stale")

    def test_republished_old_seq_does_not_refresh_age(self):
        self.attach()
        a, b = self.bots
        self.states[b]["coordination"]["sample_seq"] -= 1
        self.assertEqual(self.step(2501)["maps"]["42"]["reason"], "observation_stale")
        self.assertEqual(self.wire(a)["phase"], "release")

    def test_cli_paths_and_writer_locks(self):
        out = StringIO()
        with (
            patch.object(fleet.subprocess, "check_output", return_value=str(self.root / ".git")),
            redirect_stderr(out),
            redirect_stdout(out),
        ):
            for command in ("validate", "plan", "status"):
                self.assertEqual(fleet.main([command, str(self.config)]), 0)
            self.assertFalse(self.party.directory.exists())
            with fleet.locked(self.party):
                self.assertEqual(fleet.main(["run", str(self.config)]), 3)
                other = fleet.Party("beta", self.party.directory.parent / "beta", self.party.bots)
                with self.assertRaises(BlockingIOError), fleet.locked(other):
                    self.fail("overlapping writer")
            with fleet.locked(other):
                self.assertFalse((self.party.bots[self.bots[0]] / "coord.conf").exists())
            (self.party.bots[self.bots[0]] / "coord.conf").symlink_to("other")
            self.assertEqual(fleet.main(["validate", str(self.config)]), 4)

    def test_strict_config(self):
        path = self.root / self.config
        original = path.read_text()
        for text in (
            original + "extra=1",
            original + original,
            original.replace("角色2", "角色1"),
            original.replace("dev/", "live/"),
            original.replace("角色2", "../2"),
            original.replace("alpha", "beta"),
        ):
            path.write_text(text)
            with self.assertRaises((ValueError, fleet.configparser.Error)):
                fleet.load_party(self.root, self.config)
