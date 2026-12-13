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
        self.now = 1_800_000_000_000
        self.states = {}
        self.service = fleet.Fleet(self.root, "dev")
        self.configure(2)

    def folder(self, bot):
        return self.root / "private/workbenches" / bot / "bot"

    def configure(self, count):
        self.bots = [f"dev/角色{i}" for i in range(1, count + 1)]
        for i, bot in enumerate(self.bots, 1):
            self.folder(bot).mkdir(parents=True, exist_ok=True)
            c = dict(
                schema=2,
                party_status="joined",
                party_id=7,
                party_generation=i + 2,
                party_member_ids=list(range(1, count + 1)),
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
            path = self.folder(bot) / "state.json"
            path.write_text(json.dumps(state))
            os.utime(path, ns=(self.now * 10**6,) * 2)

    def step(self, elapsed, bots=None):
        self.publish(elapsed, bots)
        return self.service.tick(self.now)

    def wire(self, bot):
        lines = (self.folder(bot) / "coord.conf").read_text().splitlines()
        self.assertEqual(len(lines), 21)
        msg = dict(line.split("=") for line in lines)
        self.assertEqual(msg["bot_id"], bot)
        self.assertEqual(msg["party_id"], str(self.states[bot]["coordination"]["party_id"]))
        self.assertEqual(msg["schema"], "2")
        self.assertRegex(msg["epoch"], "^[a-f0-9]{32}$")
        return msg

    def ack(self, bot, result, **changes):
        msg = self.wire(bot)
        for field in ("bot_id", "issued_ms", "schema"):
            del msg[field]
        for field in (
            "party_id",
            "party_generation",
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
        self.service.directory.mkdir(parents=True, exist_ok=True)
        self.service.start(self.now)
        self.step(0)
        self.assertEqual(self.step(1000)["groups"]["7:42"]["phase"], "attaching")
        for bot in self.bots:
            self.ack(bot, "hold")
        self.assertEqual(self.step(500)["groups"]["7:42"]["phase"], "activating")
        for bot in self.bots:
            self.ack(bot, "active")
        state = self.step(500)
        self.assertEqual(state["groups"]["7:42"]["phase"], "steady")
        return state

    def test_preview_and_stability_require_distinct_samples(self):
        self.assertFalse(self.service.tick(self.now, preview=True)["groups"])
        a, b = self.bots
        self.step(0, [a])
        self.assertEqual(self.service.tick(self.now, preview=True)["groups"]["7:42"]["reason"], "member_count")
        self.step(0, [b])
        info = self.service.tick(self.now, preview=True)["groups"]["7:42"]
        self.assertEqual(info["ranges"][a], dict(x_min=-669, x_max=990, x_max_inclusive=False, assist_px=20))
        self.assertFalse(self.service.directory.exists())
        self.step(999)
        self.step(1, [a])
        self.assertFalse((self.folder(a) / "coord.conf").exists())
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
            self.assertEqual(self.step(1000)["groups"]["7:42"]["reason"], reason)
        ca.update(terrain_left=-669)
        self.states[c]["map_id"] = 43
        self.assertEqual(self.step(1000)["groups"]["7:43"]["reason"], "member_count")
        self.service.directory.mkdir(parents=True)
        self.assertEqual(self.step(1000)["groups"]["7:42"]["phase"], "attaching")
        self.assertFalse((self.folder(c) / "coord.conf").exists())
        self.states[c]["map_id"] = 42
        self.assertEqual(self.step(500)["groups"]["7:42"]["reason"], "members_changed")
        self.assertEqual(self.wire(b)["phase"], "release")
        for bot in (a, b):
            self.ack(bot, "released")
        self.step(500)
        self.assertEqual(self.step(1000)["groups"]["7:42"]["generation"], 2)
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
        self.service.directory.mkdir(parents=True)
        self.step(0)
        self.step(1000)
        self.ack(a, "hold")
        for field, bad in (("revision", 2), ("epoch", "e" * 32), ("goal_id", "stale"), ("generation", 2)):
            self.ack(b, "hold", **{field: bad})
            self.assertEqual(self.step(500)["groups"]["7:42"]["waiting"], {b: 1})
            self.assertEqual(self.wire(a)["phase"], "hold")
        self.ack(b, "hold")
        self.assertEqual(self.step(500)["groups"]["7:42"]["phase"], "activating")
        self.ack(a, "active")
        self.ack(b, "active", assist_px=0)
        self.assertEqual(self.step(500)["groups"]["7:42"]["phase"], "activating")
        self.ack(b, "positioning")
        self.assertEqual(self.step(500)["groups"]["7:42"]["phase"], "positioning")
        self.ack(b, "active")
        self.assertEqual(self.step(500)["groups"]["7:42"]["phase"], "steady")
        self.ack(a, "positioning")
        self.assertEqual(self.step(500)["groups"]["7:42"]["phase"], "positioning")
        info = self.step(2000)["groups"]["7:42"]
        self.assertEqual(info["waiting"], {a: 3, b: 3})
        self.assertEqual(info["confirmed"][b]["lease_until_ms"], self.now + 4000)
        self.assertEqual(info["sent"][b]["lease_until_ms"], self.now + 8000)
        self.ack(a, "active")
        self.assertEqual(self.step(2000)["groups"]["7:42"]["waiting"], {b: 3})
        self.assertEqual(self.step(500)["groups"]["7:42"]["reason"], "lease_expired")
        self.assertEqual(self.wire(a)["phase"], "release")
        self.assertEqual(int(self.wire(b)["lease_until_ms"]), self.now + 5500)

    def test_withdrawn_hold_cannot_combine_with_later_peer_ack(self):
        a, b = self.bots
        self.service.directory.mkdir(parents=True)
        self.step(0)
        self.step(1000)
        self.ack(a, "hold")
        self.step(500)
        self.states[a]["coordination"]["applied"] = None
        self.ack(b, "hold")
        self.assertEqual(self.step(500)["groups"]["7:42"]["reason"], "unconfirmed")
        self.assertEqual(self.wire(b)["phase"], "release")

    def test_unrelated_active_ack_cannot_renew_a_plan(self):
        self.attach()
        a, b = self.bots
        self.step(2000)
        self.ack(a, "active", generation=99)
        self.assertEqual(self.step(1500)["groups"]["7:42"]["reason"], "unconfirmed")
        self.assertEqual(self.wire(b)["phase"], "release")

    def test_positioning_timeout_despite_renewals(self):
        self.attach()
        self.ack(self.bots[0], "positioning")
        self.step(500)
        for _ in range(29):
            for bot in self.bots:
                self.ack(bot, "positioning")
            self.assertEqual(self.step(1000)["groups"]["7:42"]["phase"], "positioning")
        self.assertEqual(self.step(1000)["groups"]["7:42"]["reason"], "band_unreachable")

    def test_lost_peer_and_restart(self):
        self.attach()
        a, b = self.bots
        old = self.wire(a)
        self.service = fleet.Fleet(self.root, "dev")
        self.service.start(self.now)
        self.assertEqual(self.wire(a)["phase"], "release")
        self.assertEqual(self.wire(a)["epoch"], old["epoch"])
        self.assertEqual(self.step(1000)["groups"]["7:42"]["phase"], "detaching")
        self.ack(a, "released")
        self.step(1000)
        self.assertEqual(self.wire(b)["phase"], "release")
        self.step(5500)
        self.step(1000)
        self.assertNotEqual(self.wire(b)["epoch"], old["epoch"])
        self.assertEqual(self.wire(b)["phase"], "hold")
        self.states[a]["coordination"]["visible_ids"] = []
        self.assertEqual(self.step(500)["groups"]["7:42"]["reason"], "peer_unconfirmed")
        self.assertEqual(self.wire(b)["phase"], "release")

    def test_missing_observation_does_not_refresh_age(self):
        self.configure(3)
        self.attach()
        a, b, c = self.bots
        (self.folder(c) / "state.json").write_text("{")
        self.step(2000, [a, b])
        self.assertEqual(self.step(501, [a, b])["groups"]["7:42"]["reason"], "observation_stale")
        self.assertEqual(self.wire(a)["phase"], "release")
        self.ack(a, "released")
        self.ack(b, "released")
        self.assertEqual(self.step(1000, [a, b])["groups"]["7:42"]["phase"], "detaching")
        self.assertEqual(self.step(1000, [a, b])["groups"]["7:42"]["phase"], "detaching")
        self.assertEqual(self.wire(a)["phase"], "release")

    def test_partial_write_and_persistent_backoff(self):
        self.service.directory.mkdir(parents=True)
        a, b = self.bots
        self.step(0)
        original = self.service.write

        def fail_once(bot, msg):
            if bot == b:
                raise OSError("full")
            original(bot, msg)

        with patch.object(self.service, "write", side_effect=fail_once):
            self.assertEqual(self.step(1000)["groups"]["7:42"]["reason"], "write_failed")
        self.assertEqual(self.wire(a)["phase"], "release")
        self.ack(a, "released")
        for delay in (10000, 20000):
            self.service = fleet.Fleet(self.root, "dev")
            self.service.start(self.now)
            info = self.step(0)["groups"]["7:42"]
            self.assertEqual(info["retry_ms"], self.now + delay)
            self.step(delay)
            self.assertEqual(self.step(1000)["groups"]["7:42"]["phase"], "attaching")
            self.assertEqual(self.step(2501)["groups"]["7:42"]["reason"], "hold_timeout")
            for bot in self.bots:
                self.ack(bot, "released")
        self.assertEqual(self.step(100000)["groups"]["7:42"]["reason"], "paused")
        self.service.start(self.now, retry=True)
        self.assertEqual(self.step(0)["groups"]["7:42"]["reason"], "stabilizing")

    def test_status_checks_heartbeat_and_lease(self):
        state = self.attach()
        file = self.service.directory / "service-state.json"
        file.write_text(json.dumps(state))
        self.assertEqual(self.service.status(self.now)["groups"]["7:42"]["phase"], "steady")
        self.assertEqual(self.service.status(self.now + 2501)["groups"]["7:42"]["reason"], "heartbeat_stale")
        state["groups"]["7:42"]["confirmed"][self.bots[0]]["lease_until_ms"] = self.now + 1500
        file.write_text(json.dumps(state))
        self.assertEqual(self.service.status(self.now)["groups"]["7:42"]["reason"], "lease_expired")

    def test_run_releases_on_sigterm(self):
        self.publish(0)
        handlers = {}

        def clock():
            return self.now * 10**6

        path = self.service.directory / "service-state.json"

        def after_poll(seconds):
            state = json.loads(path.read_text())
            if state["groups"]["7:42"]["phase"] == "attaching":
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
            self.assertEqual(fleet.main(["run", "dev"]), 0)
        self.assertTrue(json.loads(path.read_text())["stopped"])
        for bot in self.bots:
            self.assertEqual(self.wire(bot)["phase"], "release")

    def test_new_identity_restarts_barrier_and_incomplete_view_expires(self):
        self.attach()
        a, b = self.bots
        self.states[a]["scene_generation"] += 1
        self.assertEqual(self.step(500)["groups"]["7:42"]["reason"], "identity_changed")
        self.ack(b, "released")
        self.step(500)
        self.assertEqual(self.step(1000)["groups"]["7:42"]["generation"], 2)
        for bot in self.bots:
            self.assertEqual(self.wire(bot)["phase"], "hold")
            self.ack(bot, "hold")
        self.step(500)
        for bot in self.bots:
            self.ack(bot, "active")
        self.step(500)
        self.states[b]["coordination"]["players_complete"] = False
        self.assertEqual(self.step(2000)["groups"]["7:42"]["phase"], "steady")
        self.assertEqual(self.step(501)["groups"]["7:42"]["reason"], "observation_stale")

    def test_republished_old_seq_does_not_refresh_age(self):
        self.attach()
        a, b = self.bots
        self.states[b]["coordination"]["sample_seq"] -= 1
        self.assertEqual(self.step(2501)["groups"]["7:42"]["reason"], "observation_stale")
        self.assertEqual(self.wire(a)["phase"], "release")

    def test_two_parties_one_map_and_one_party_two_maps(self):
        self.configure(6)
        a, b, c, d, e, f = self.bots
        for bot in (a, b, e, f):
            self.states[bot]["coordination"]["party_member_ids"] = [1, 2, 5, 6]
        for bot in (c, d):
            self.states[bot]["coordination"].update(party_id=8, party_member_ids=[3, 4])
        for bot in (e, f):
            self.states[bot]["map_id"] = 43
        state = self.attach()
        expected = {"7:42": [a, b], "8:42": [c, d], "7:43": [e, f]}
        self.assertEqual({k: v["candidates"] for k, v in state["groups"].items()}, expected)
        events = [json.loads(line) for line in self.service.events.read_text().splitlines()]
        self.assertEqual({(e["party_id"], e["map_id"]) for e in events}, {(7, 42), (8, 42), (7, 43)})
        self.states[a]["coordination"]["visible_ids"] = []
        for _ in range(2):
            groups = self.step(500)["groups"]
            self.assertEqual(groups["7:42"]["phase"], "detaching")
            for key in ("8:42", "7:43"):
                self.assertEqual(groups[key]["phase"], "steady")
                self.assertEqual(groups[key]["generation"], state["groups"][key]["generation"])

    def test_non_hunters_and_remote_members_do_not_take_bands(self):
        self.configure(4)
        a, b, idle, disabled = self.bots
        self.states[idle]["coordination"].update(eligible=False, reason="not_hunting")
        self.states[disabled]["coordination"]["policy"] = "off"
        for bot, cid, other in ((a, 10, 2), (b, 2, 10)):
            self.states[bot]["coordination"].update(
                character_id=cid, party_member_ids=[2, 10, 3, 4, 99], visible_ids=[other, 3, 4, 99]
            )
        self.service.directory.mkdir(parents=True)
        self.step(0)
        info = self.step(1000)["groups"]["7:42"]
        self.assertEqual(info["ranges"][b]["x_max"], 990)
        self.assertEqual(info["ranges"][a]["x_min"], 990)
        for bot in (a, b):
            self.assertEqual(self.wire(bot)["participants"], "2,10")
        for bot in (idle, disabled):
            self.assertEqual(list(self.folder(bot).iterdir()), [self.folder(bot) / "state.json"])

    def test_invalid_or_one_sided_membership_never_attaches(self):
        a, b = self.bots
        ca = self.states[a]["coordination"]
        original = ca.copy()
        for change in (
            dict(schema=1),
            dict(party_id=None),
            dict(party_id=0),
            dict(party_id=True),
            dict(party_status="unknown"),
            dict(party_status="none"),
            dict(party_generation=0),
            dict(party_generation="1"),
            dict(party_member_ids=None),
            dict(party_member_ids=[2]),
            dict(party_member_ids=[1, 2, 2]),
            dict(party_member_ids=[1, 2.0]),
        ):
            ca.update(original | change | {"sample_seq": ca["sample_seq"]})
            self.assertIsNotNone(self.step(1000)["bots"][a]["reason"], change)
        ca.update(original | {"sample_seq": ca["sample_seq"], "party_member_ids": [1, 3]})
        self.assertEqual(self.step(1000)["groups"]["7:42"]["reason"], "party_unconfirmed")
        ca.update(party_id=9, party_member_ids=[1, 2])
        for group in self.step(1000)["groups"].values():
            self.assertEqual(group["reason"], "member_count")
        for bot in (a, b):
            self.assertFalse((self.folder(bot) / "coord.conf").exists())

    def test_discover_new_then_missing_workbench_without_restart(self):
        self.service.directory.mkdir(parents=True)
        self.service.start(self.now)
        a, b = self.bots
        self.step(0, [a])
        self.assertEqual(self.step(1000, [a])["groups"]["7:42"]["reason"], "member_count")
        self.step(500)
        self.assertEqual(self.step(1000)["groups"]["7:42"]["phase"], "attaching")
        (self.folder(b) / "state.json").unlink()
        state = self.step(500, [a])
        self.assertNotIn(b, state["bots"])
        self.assertEqual(state["groups"]["7:42"]["phase"], "detaching")
        self.assertEqual(self.wire(a)["phase"], "release")
        self.assertEqual(self.wire(b)["phase"], "hold")
        self.ack(a, "released")
        self.assertEqual(self.step(500)["groups"]["7:42"]["reason"], "previous_lease")
        self.step(7000)
        self.assertEqual(self.step(1000)["groups"]["7:42"]["generation"], 2)

    def test_party_switch_and_rejoin_require_new_holds(self):
        self.attach()
        a, b = self.bots
        for bot in self.bots:
            self.states[bot]["coordination"]["party_id"] = 9
        self.assertEqual(self.step(500)["groups"]["7:42"]["phase"], "detaching")
        self.step(500)
        self.assertEqual(self.step(1000)["groups"]["9:42"]["phase"], "attaching")
        self.states[a]["coordination"]["party_generation"] += 1
        self.assertEqual(self.step(500)["groups"]["9:42"]["reason"], "identity_changed")
        self.ack(b, "released")
        self.step(500)
        self.assertEqual(self.step(1000)["groups"]["9:42"]["generation"], 3)
        self.assertEqual(self.wire(a)["phase"], "hold")
        self.assertEqual(self.wire(a)["party_generation"], "4")

    def test_restart_does_not_adopt_other_protocol_or_session(self):
        self.attach()
        a, b = self.bots
        path = self.folder(a) / "coord.conf"
        path.write_text(path.read_text().replace("schema=2", "schema=1"))
        self.states[b]["session_id"] = "e" * 32
        self.publish(500)
        self.service = fleet.Fleet(self.root, "dev")
        self.service.start(self.now)
        self.assertIn("schema=1", path.read_text())
        self.assertEqual(self.wire(b)["phase"], "active")
        self.assertEqual(self.step(0)["groups"]["7:42"]["reason"], "stabilizing")
        self.assertEqual(self.step(1000)["groups"]["7:42"]["phase"], "attaching")
        self.assertEqual(self.wire(a)["phase"], "hold")

    def test_disband_and_create_party_during_hunt(self):
        self.attach()
        a, b = self.bots
        for bot in self.bots:
            self.ack(bot, "rejected", reason="identity_changed")
            self.states[bot]["coordination"].update(
                party_id=None, party_status="none", party_member_ids=None, eligible=False, reason="not_joined"
            )
        self.assertEqual(self.step(500)["groups"]["7:42"]["phase"], "detaching")
        self.assertFalse(self.step(500)["groups"])
        for bot in self.bots:
            c = self.states[bot]["coordination"]
            c.update(
                party_status="joined",
                party_id=23,
                party_generation=c["party_generation"] + 2,
                party_member_ids=[1, 2],
                eligible=True,
                reason=None,
            )
        self.step(500)
        self.assertEqual(self.step(1000)["groups"]["23:42"]["phase"], "attaching")
        self.assertEqual(self.wire(a)["request_id"], "hunt-1")
        self.assertEqual(self.wire(b)["phase"], "hold")

    def test_remaining_pair_regroups_after_confirmed_departure(self):
        self.configure(3)
        self.attach()
        a, b, c = self.bots
        for bot in self.bots:
            # The manager revokes locally, then no longer reads coord.conf for a departed party.
            self.ack(bot, "rejected", reason="identity_changed")
            sample = self.states[bot]["coordination"]
            sample.update(party_member_ids=[1, 2], party_generation=sample["party_generation"] + 1)
        self.states[c]["coordination"].update(
            party_id=None, party_member_ids=None, party_status="none", eligible=False, reason="not_joined"
        )
        self.assertEqual(self.step(500)["groups"]["7:42"]["phase"], "detaching")
        self.assertEqual(self.step(500)["groups"]["7:42"]["reason"], "stabilizing")
        self.assertEqual(self.step(1000)["groups"]["7:42"]["phase"], "attaching")
        for bot in (a, b):
            self.assertEqual(self.wire(bot)["participants"], "1,2")
            self.assertEqual(self.wire(bot)["phase"], "hold")

    def test_wrong_departure_receipt_does_not_skip_release(self):
        self.attach()
        a, b = self.bots
        self.ack(a, "rejected", reason="identity_changed", party_generation=77)
        self.states[a]["coordination"].update(eligible=False, reason="not_joined")
        self.step(500)
        self.assertEqual(self.wire(a)["phase"], "release")
        self.ack(b, "released")
        self.assertEqual(self.step(500)["groups"]["7:42"]["reason"], "previous_lease")

    def test_applied_must_match_party_generation_and_participants(self):
        self.service.directory.mkdir(parents=True)
        a, b = self.bots
        self.step(0)
        self.step(1000)
        self.ack(a, "hold")
        for change in (dict(party_id=8), dict(party_generation=3), dict(participants="1,2,3")):
            self.ack(b, "hold", **change)
            self.assertEqual(self.step(500)["groups"]["7:42"]["waiting"], {b: 1})
        self.ack(b, "hold")
        self.assertEqual(self.step(500)["groups"]["7:42"]["phase"], "activating")

    def test_cli_environment_lock_and_live_authorization(self):
        with (
            patch.object(fleet.subprocess, "check_output", return_value=str(self.root / ".git")),
            redirect_stderr(StringIO()),
        ):
            for action in ("plan", "status"):
                with redirect_stdout(StringIO()) as out:
                    self.assertEqual(fleet.main([action, "dev"]), 0)
                    self.assertEqual(json.loads(out.getvalue())["groups"], {})
            with self.assertRaises(SystemExit) as denied:
                fleet.main(["run", "live"])
            self.assertEqual(denied.exception.code, 2)
            self.assertFalse(self.service.directory.parent.exists())
            with self.service.locked():
                self.assertEqual(fleet.main(["run", "dev"]), 3)
                with patch.object(fleet.Fleet, "run") as run:
                    self.assertEqual(fleet.main(["run", "live", "--allow-live", "--retry-attach"]), 0)
                    run.assert_called_once_with(True)

    def test_discovery_ignores_links_and_other_environments(self):
        other = self.folder("live/其他")
        other.mkdir(parents=True)
        (other / "state.json").write_text("{}")
        (self.service.workbenches / "外链").symlink_to(other.parent)
        a, b = self.bots
        (self.folder(a) / "state.json").symlink_to(other / "state.json")
        (self.folder(b) / "coord.conf").symlink_to(other / "coord.conf")
        self.publish(0, [b])
        with self.service.locked():
            self.service.start(self.now)
            self.assertEqual(self.service.tick(self.now)["bots"], {})
        self.assertEqual(list(other.iterdir()), [other / "state.json"])
