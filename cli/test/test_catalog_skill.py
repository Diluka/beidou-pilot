import json
import os
import secrets
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SKILL = Path(".agents/skills/beidou-pilot-client")
ROOT = Path(__file__).resolve().parents[2]
FAKE = """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

args = sys.argv[1:]
token = os.environ["BEIDOU_WEB_TOKEN"]
assert token == Path("expected").read_text()
assert token not in str(args)
assert args[0] == "--config"
config = json.loads(Path(args[1]).read_text())
assert config["imports"] == []
entry = config["mcpServers"]["beidou"]
assert entry["bearerTokenEnv"] == "BEIDOU_WEB_TOKEN"
assert os.path.expandvars(entry["baseUrl"]) == os.environ["EXPECTED_URL"]
assert args[2:4] == ["call", "beidou.search_workbenches"]
assert "--no-oauth" in args and args[args.index("--output") + 1] == "json"
payload = json.loads(args[args.index("--args") + 1])
if "FAIL" in os.environ:
    print(token, file=sys.stderr)
    print(json.dumps({"issue": token}))
    sys.exit(int(os.environ["FAIL"]))
print(json.dumps({"ok": True, "items": [payload], "total": 1, "unknownCount": 0, "collectedAt": 123}))
"""


class CatalogSkillTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.env = {"PATH": os.environ["PATH"], "EXPECTED_URL": "http://127.0.0.1:3000/api/mcp"}
        self.token = secrets.token_hex()
        (self.root / "expected").write_text(self.token)
        self.binary = self.root / "web/node_modules/.bin/mcporter"
        self.binary.parent.mkdir(parents=True)
        self.binary.write_text(FAKE)
        self.binary.chmod(0o755)
        self.pilot = self.root / SKILL / "scripts/pilot"
        self.pilot.parent.mkdir(parents=True)
        shutil.copy(ROOT / SKILL / "scripts/pilot", self.pilot)
        shutil.copy(ROOT / SKILL / "mcporter.json", self.root / SKILL)

    def invoke(self, command, expected=0):
        result = subprocess.run(
            [self.pilot, "workbench", *command.split()], cwd=self.root, env=self.env, capture_output=True, text=True
        )
        self.assertFalse(self.token in result.stdout + result.stderr)
        self.assertEqual(result.returncode, expected, result.stderr)
        return result

    def test_search_from_linked_checkout(self):
        subprocess.run(["git", "init", "-q"], cwd=self.root, env=self.env, check=True)
        checkout = self.root / "other"
        subprocess.run(["git", "worktree", "add", "-q", "--orphan", checkout], cwd=self.root, env=self.env, check=True)
        shutil.copytree(self.root / SKILL, checkout / SKILL)
        self.pilot = checkout / SKILL / "scripts/pilot"
        path = self.root / "private/workbenches/web/token"
        path.parent.mkdir(parents=True)
        path.write_text(self.token + "\n")
        result = self.invoke(
            "search --env dev --min-level 70 --max-level 90 --job 0 --skill 4101003 --equipment 1472000 --offset 0 --limit 5"
        )
        self.assertEqual(
            json.loads(result.stdout)["items"],
            [
                {
                    "environment": "dev",
                    "minLevel": 70,
                    "maxLevel": 90,
                    "job": 0,
                    "skillId": 4101003,
                    "equipmentId": 1472000,
                    "offset": 0,
                    "limit": 5,
                }
            ],
        )

    def test_get_and_overrides(self):
        self.env.update(
            BEIDOU_WEB_TOKEN=self.token, BEIDOU_WEB_PORT="4321", EXPECTED_URL="http://127.0.0.1:4321/api/mcp"
        )
        self.assertEqual(
            json.loads(self.invoke("get live/007").stdout)["items"], [{"environment": "live", "name": "007"}]
        )
        self.env.update(
            BEIDOU_WEB_TOKEN_FILE="expected",
            BEIDOU_WEB_TOKEN="ignored",
            BEIDOU_WEB_MCP_URL="https://example.invalid/mcp",
        )
        self.env["EXPECTED_URL"] = self.env["BEIDOU_WEB_MCP_URL"]
        self.assertEqual(json.loads(self.invoke("search --env dev").stdout)["items"], [{"environment": "dev"}])

    def test_failures(self):
        for command in ("search", "search --env test", "get NAME", "get dev/name/path", "search --env dev --job bad"):
            self.invoke(command, 2)
        self.assertEqual(json.loads(self.invoke("get dev/name", 1).stderr)["error"], "token_unavailable")
        for code in ("0", "1"):
            self.env.update(BEIDOU_WEB_TOKEN=self.token, FAIL=code)
            result = self.invoke("get dev/name", 1)
            self.assertFalse(result.stdout)
            self.assertFalse(json.loads(result.stderr)["ok"])
