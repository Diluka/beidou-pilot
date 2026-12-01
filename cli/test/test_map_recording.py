import io
import json
from pathlib import Path
import stat
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from beidou_pilot import cli, map_recording as recording
from beidou_pilot.errors import ClientError


EPOCH_MS = 1_700_000_000_000
FIRST_PLAYER = 2345
SECOND_PLAYER = 555
GEOMETRY = {"id": 200, "footholds": [{"id": 1, "x1": -2000, "x2": 2000}]}


def frame(seq, **changes):
    return {
        "instance_id": "bridge",
        "run_id": "run",
        "scene_generation": 5,
        "map_id": 200,
        "ready": True,
        "seq": seq,
        "observed_at_ms": EPOCH_MS + seq,
        "character": {"id": 1234},
        "position": {"x": 12, "y": 34},
        "facing": "Left",
        "players": [
            {"character_id": FIRST_PLAYER, "x": 9000, "y": 100},
            {"character_id": SECOND_PLAYER, "x": -7000, "y": 200},
        ],
        "players_complete": True,
        "monsters": [{"object_id": 6, "x": -8000, "y": 100}],
        "monsters_complete": True,
        "drops": [{"object_id": 8, "x": 8000, "y": 100}],
        "drops_complete": True,
        "npcs": [{"object_id": 9, "x": 8000, "y": 100}],
        "projectiles": None,
        "projectiles_complete": None,
        **changes,
    }


def attack(seq, *, actor=FIRST_PLAYER, parsed=True, **changes):
    return {
        "seq": seq,
        "scene_generation": 5,
        "map_id": 200,
        "observed_at_ms": EPOCH_MS + seq,
        "character_id": actor,
        "kind": "melee",
        "parsed": parsed,
        **changes,
    }


def batch(first, last, *events, **changes):
    return {
        "instance_id": "bridge",
        "run_id": "run",
        "scene_generation": 5,
        "seq": 10,
        "observed_at_ms": EPOCH_MS + last,
        "data": {
            "map_id": 200,
            "source": "beidou_v17_remote_attack_broadcast",
            "first_seq": first,
            "last_seq": last,
            "events": list(events),
        },
        **changes,
    }


class RecordingTests(unittest.TestCase):
    def setUp(self):
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.path = self.directory / "captures/map-test.jsonl"
        self.backend = SimpleNamespace(root=self.directory, name="beidou", instance="default")
        self.now = 0.0
        self.enterContext(
            patch.object(recording, "time", SimpleNamespace(monotonic=lambda: self.now, sleep=self.sleep))
        )
        self.bridge = self.enterContext(patch.object(recording, "BridgeClient")).return_value
        self.observer = self.enterContext(patch.object(recording, "NativeObserver")).return_value
        self.catalog = self.enterContext(patch.object(recording, "Catalog")).return_value
        self.catalog.map.return_value = GEOMETRY

    def sleep(self, seconds):
        self.now += seconds

    def run_recording(self, *, seconds=0.13, interval_ms=50):
        return recording.record_map(self.backend, "test", seconds=seconds, interval_ms=interval_ms)

    def rows(self):
        return [json.loads(line) for line in self.path.read_text().splitlines()]

    def test_full_local_lists_static_map_and_no_historical_attacks(self):
        def static_lookup(map_id):
            self.assertEqual(200, map_id)
            self.assertEqual(1, self.bridge.snapshot.call_count)
            self.observer.remote_attacks.assert_not_called()
            self.now += 1.0
            return GEOMETRY

        def baseline(after):
            self.assertEqual(0, after)
            self.assertEqual(2, self.bridge.snapshot.call_count)
            return batch(1, 2, attack(1), attack(2))

        missed_player_pool = frame(17, players=None, players_complete=False, npcs=None)
        empty_player_pool = frame(20, players=[])
        received = (attack(3, skill_id=12, targets=[{"object_id": 6}]), attack(4, actor=SECOND_PLAYER))
        self.catalog.map.side_effect = static_lookup
        self.bridge.snapshot.side_effect = [frame(7), frame(8), frame(12), missed_player_pool, empty_player_pool]

        def remote_attacks(after, **_options):
            return (
                baseline(after)
                if after == 0
                else {2: batch(1, 4, *received), 4: batch(1, 4, observed_at_ms=EPOCH_MS + 132)}[after]
            )

        self.observer.remote_attacks.side_effect = remote_attacks
        result = self.run_recording()
        rows = self.rows()
        self.assertEqual("completed", result["status"])
        self.assertEqual(str(self.path), result["path"])
        self.assertEqual(0o600, stat.S_IMODE(self.path.stat().st_mode))
        self.assertEqual(0o700, stat.S_IMODE(self.path.parent.stat().st_mode))
        self.assertEqual("beidou-map-recording/v2", rows[0]["schema"])
        self.assertEqual(
            (1234, 2, EPOCH_MS + 2),
            tuple(rows[0][key] for key in ("observer_character_id", "attack_baseline_seq", "started_at_ms")),
        )
        self.assertNotIn("target_character_id", rows[0])
        self.assertEqual({"kind": "map", "map_id": 200, "data": GEOMETRY}, rows[1])
        samples = [row for row in rows if row["kind"] == "frame"]
        self.assertEqual([12, 17, 20], [row["seq"] for row in samples])
        self.assertEqual([0, 50, 100], [row["elapsed_ms"] for row in samples])
        self.assertEqual([FIRST_PLAYER, SECOND_PLAYER], [p["character_id"] for p in samples[0]["players"]])
        self.assertEqual([], samples[2]["players"])
        self.assertTrue(samples[2]["players_complete"])
        self.assertTrue(all("target_present" not in row for row in samples))
        self.assertEqual(
            (9000, -8000, 8000, 8000),
            tuple(samples[0][kind][0]["x"] for kind in ("players", "monsters", "drops", "npcs")),
        )
        self.assertTrue(samples[0]["npcs_complete"])
        self.assertFalse(samples[1]["npcs_complete"])
        self.assertIsNone(samples[1]["players"])
        self.assertIsNone(samples[0]["projectiles"])
        reports = [row["data"] for row in rows if row["kind"] == "remote_attack"]
        self.assertEqual(list(received), reports)
        self.assertEqual([0, 2, 4], [call.args[0] for call in self.observer.remote_attacks.call_args_list])
        self.assertEqual(0, result["gaps"])
        self.assertEqual("end", rows[-1]["kind"])

    def test_empty_initial_ring_and_retention_overrun_are_distinct_from_no_activity(self):
        self.bridge.snapshot.side_effect = [frame(8), frame(9), frame(10), frame(10), frame(25)]
        self.observer.remote_attacks.side_effect = [
            batch(1, 0),
            batch(3, 4, attack(3), attack(4)),
            batch(3, 4, observed_at_ms=EPOCH_MS + 130),
        ]
        result = self.run_recording()
        gaps = [r for r in self.rows() if r["kind"] == "gap"]
        self.assertEqual(["duplicate_bridge_sample", "native_retention_overrun"], [r["reason"] for r in gaps])
        self.assertEqual((1, 2), (gaps[1]["first_seq"], gaps[1]["last_seq"]))
        self.assertEqual([0, 0, 4], [call.args[0] for call in self.observer.remote_attacks.call_args_list])
        self.assertEqual((2, 2, 2), (result["frames"], result["remote_attacks"], result["gaps"]))

    def test_missed_scheduler_slots_have_explicit_bounds(self):
        def remote_attacks(after, **_options):
            if self.observer.remote_attacks.call_count == 2:
                self.now += 0.11
            return batch(1, 0, observed_at_ms=EPOCH_MS + round(self.now * 1000))

        self.bridge.snapshot.side_effect = [frame(1), frame(2), frame(12), frame(15), frame(20), frame(24)]
        self.observer.remote_attacks.side_effect = remote_attacks
        self.run_recording(seconds=0.22)
        gaps = [r for r in self.rows() if r["kind"] == "gap"]
        self.assertEqual([("schedule_overrun", 2, 2)], [(r["reason"], r["first_slot"], r["last_slot"]) for r in gaps])

    def test_frame_and_drained_attack_time_stay_within_requested_interval(self):
        self.bridge.snapshot.side_effect = [
            frame(8),
            frame(9),
            frame(10, observed_at_ms=EPOCH_MS + 98),
            frame(12, observed_at_ms=EPOCH_MS + 150),
        ]
        self.observer.remote_attacks.side_effect = [
            batch(1, 0, observed_at_ms=EPOCH_MS + 100),
            batch(
                1,
                3,
                attack(1, observed_at_ms=EPOCH_MS + 100),
                attack(2, observed_at_ms=EPOCH_MS + 199),
                attack(3, observed_at_ms=EPOCH_MS + 200),
                observed_at_ms=EPOCH_MS + 225,
            ),
        ]
        result = self.run_recording(seconds=0.1, interval_ms=1000)
        rows = self.rows()
        self.assertEqual("completed", result["status"])
        self.assertEqual(EPOCH_MS + 200, rows[0]["ends_before_ms"])
        self.assertEqual([EPOCH_MS + 150], [row["observed_at_ms"] for row in rows if row["kind"] == "frame"])
        self.assertEqual([1, 2], [row["data"]["seq"] for row in rows if row["kind"] == "remote_attack"])
        self.assertEqual((1, 2, 3), (result["frames"], result["remote_attacks"], result["attack_last_seq"]))

    def test_time_exactly_on_default_frame_boundary_does_not_add_a_slot(self):
        self.bridge.snapshot.side_effect = lambda: frame(
            10 + self.bridge.snapshot.call_count, observed_at_ms=EPOCH_MS + round(self.now * 1000)
        )
        self.observer.remote_attacks.side_effect = lambda *_, **__: batch(
            1, 0, observed_at_ms=EPOCH_MS + round(self.now * 1000)
        )
        result = self.run_recording(seconds=8.05)
        slots = [row["slot"] for row in self.rows() if row["kind"] == "frame"]
        self.assertEqual(list(range(161)), slots)
        self.assertEqual(0, result["gaps"])

    def test_recorder_stops_at_same_map_new_scene_or_new_instance(self):
        for changes, reason in [
            ({"scene_generation": 6}, "scene_changed"),
            ({"run_id": "replacement"}, "instance_changed"),
        ]:
            with self.subTest(reason=reason), tempfile.TemporaryDirectory() as directory:
                self.backend.root = Path(directory)
                self.path = self.backend.root / "captures/map-test.jsonl"
                self.bridge.snapshot.side_effect = [frame(8), frame(9), frame(10), frame(11, **changes)]
                self.observer.remote_attacks.side_effect = [batch(1, 0)]
                result = self.run_recording()
                self.assertEqual(("stopped", reason, 1), (result["status"], result["reason"], result["frames"]))
                rows = self.rows()
                self.assertEqual(["header", "map", "frame", "gap", "end"], [r["kind"] for r in rows])
                self.assertEqual("recording_ended_before_drain", rows[-2]["reason"])
                self.assertEqual(EPOCH_MS, rows[-2]["last_confirmed_at_ms"])

    def test_setup_requires_a_ready_observer_and_checks_scene_again(self):
        self.bridge.snapshot.side_effect = [frame(8), frame(9, map_id=300), frame(9, ready=False)]
        with self.assertRaisesRegex(ClientError, "旁观场景已变化"):
            self.run_recording()
        with self.assertRaisesRegex(ClientError, "已经入图"):
            self.run_recording()
        self.observer.remote_attacks.assert_not_called()
        self.assertFalse(self.path.exists())

    def test_unavailable_attack_mailbox_retains_cursor_until_success(self):
        self.bridge.snapshot.side_effect = [frame(8), frame(9), frame(13), frame(18), frame(23)]
        self.observer.remote_attacks.side_effect = [
            batch(5, 4),
            ClientError("native_observation_busy", "busy"),
            batch(5, 5, attack(5)),
        ]
        result = self.run_recording()
        rows = self.rows()
        self.assertEqual([0, 4, 4], [call.args[0] for call in self.observer.remote_attacks.call_args_list])
        self.assertEqual(
            [("observation_deferred", 4), ("recording_ended_before_drain", 5)],
            [(r["reason"], r["after_seq"]) for r in rows if r["kind"] == "gap"],
        )
        self.assertEqual(1, result["remote_attacks"])

    def test_file_kept_when_cancelled_and_name_cannot_be_reused(self):
        self.bridge.snapshot.side_effect = [frame(8), frame(9), frame(12), KeyboardInterrupt()]
        self.observer.remote_attacks.side_effect = [batch(1, 0)]
        result = self.run_recording()
        self.assertEqual(("cancelled", 1), (result["status"], result["frames"]))
        before = self.path.read_bytes()
        with self.assertRaisesRegex(ClientError, "拒绝覆盖"):
            self.run_recording()
        self.assertEqual(before, self.path.read_bytes())

    def test_attack_response_from_new_scene_is_never_recorded(self):
        self.bridge.snapshot.side_effect = [frame(8), frame(9), frame(12), frame(15)]
        self.observer.remote_attacks.side_effect = [batch(1, 0), batch(1, 1, attack(1), scene_generation=6)]
        result = self.run_recording()
        self.assertEqual(("stopped", "scene_changed"), (result["status"], result["reason"]))
        self.assertFalse(any(row["kind"] == "remote_attack" for row in self.rows()))

    def test_legacy_character_selection_is_rejected_before_accessing_client(self):
        with patch.object(cli, "Backend") as backend, patch("sys.stdout", new_callable=io.StringIO) as output:
            code = cli.main(["record-map", "test", "--character-id", str(FIRST_PLAYER), "--json"])
        self.assertEqual(2, code)
        self.assertEqual("usage", json.loads(output.getvalue())["error"]["code"])
        backend.assert_not_called()

    def test_cli_dispatch_does_not_take_input_control(self):
        with (
            patch.object(cli, "Backend", return_value=self.backend),
            patch.object(cli, "control") as control,
            patch.object(recording, "record_map", return_value={"status": "completed"}) as record,
            patch("sys.stdout", new_callable=io.StringIO) as output,
        ):
            code = cli.main(["record-map", "test", "--json"])
        self.assertEqual(0, code)
        control.assert_not_called()
        record.assert_called_once_with(self.backend, "test", seconds=60, interval_ms=50)
        self.assertTrue(json.loads(output.getvalue())["ok"])


if __name__ == "__main__":
    unittest.main()
