from copy import deepcopy
import json
from pathlib import Path
import unittest

from beidou_pilot.coop_protocol import validate_event


class CoopProtocolTest(unittest.TestCase):
    def test_hunt_combat_telemetry(self):
        path = Path(__file__).resolve().parents[2] / "web/test/fixtures/coop/v1.json"
        options = json.loads(path.read_text(encoding="utf-8"))
        options["binding"] = options.pop("machine")
        event = "telemetry.samples"
        message = next(e["message"] for e in options.pop("examples") if e["event"] == event)
        sample = message["payload"]["samples"][0]
        now = sample["ts_ms"]
        events = [
            [11, now - 900, 0, 0, 0, 0, 0, 0],
            [12, now - 600, 0, 0, 0, 1, 1, 0],
            [13, now - 300, 2001005, 300, 2, 1, 2, 1],
            [14, now, -1, 0, 0, 0, -1, 0],
        ]
        combat = {"at_ms": now, "after_seq": 10, "last_seq": 14, "events": events}
        sample.update(mode="party", party_id=42, party_members=[7, 8], combat=combat)
        self.assertEqual(validate_event(event, message, options)["message"], message)
        sample["combat"] = dict(combat, events=[], after_seq=14)
        self.assertTrue(validate_event(event, message, options)["ok"])
        for members in ([7, 7], [8, 7], [8], [7, False], list(range(1, 8)), None):
            sample["party_members"] = members
            self.assertEqual(validate_event(event, message, options)["code"], "invalid_payload")
        sample["party_members"] = [7, 8]
        for invalid in (
            dict(combat, target_id=8),
            dict(combat, after_seq=9),
            dict(combat, events=events[::-1]),
            dict(combat, events=[[11, now, 0, 0, 0, 1, 0, 0]], last_seq=11),
            dict(combat, events=[[11, now, 0, 0, 0, 0, 1, 0]], last_seq=11),
            dict(combat, events=[[11, now, 0, 0, 1, 0, 1, 0]], last_seq=11),
            dict(combat, events=[[11, now + 1, 0, 0, 0, 0, 0, 0]], last_seq=11),
            dict(combat, events=[[i, now, 0, 0, 0, 0, 0, 0] for i in range(11, 44)], last_seq=43),
        ):
            sample["combat"] = invalid
            self.assertEqual(validate_event(event, message, options)["code"], "invalid_payload")

    def test_shared_examples(self):
        path = Path(__file__).resolve().parents[2] / "web/test/fixtures/coop/v1.json"
        defaults = json.loads(path.read_text(encoding="utf-8"))
        examples, machine = defaults.pop("examples"), defaults.pop("machine")
        for example in examples:
            options = deepcopy(defaults)
            if example.get("machine"):
                options["binding"] = machine
            if "assignment" in example:
                options["assignment"] = example["assignment"]
            for key, value, code in [("", None, "accept"), *example["variants"]]:
                with self.subTest(event=example["event"], key=key, value=value):
                    args = deepcopy({"event": example["event"], "message": example["message"], "options": options})
                    if key:
                        *keys, last = key.split(".")
                        parent = args
                        for part in keys:
                            parent = parent[int(part) if isinstance(parent, list) else part]
                        parent[last] = value
                    before = deepcopy(args)
                    actual = validate_event(args["event"], args["message"], args["options"])
                    expected = {"ok": code == "accept", "code": code}
                    if code == "accept":
                        expected["message"] = before["message"]
                    self.assertEqual(actual, expected)
                    self.assertEqual(args, before)
