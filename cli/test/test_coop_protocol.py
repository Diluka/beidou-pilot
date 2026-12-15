from copy import deepcopy
import json
from pathlib import Path
import unittest

from beidou_pilot.coop_protocol import validate_event


class CoopProtocolTest(unittest.TestCase):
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
