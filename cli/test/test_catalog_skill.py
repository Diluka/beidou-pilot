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
FAKE = r"""
import assert from 'node:assert/strict';
import { appendFileSync, readFileSync } from 'node:fs';

export async function createRuntime({ configPath }) {
  const token = process.env.BEIDOU_WEB_TOKEN;
  console.error(token);
  if (process.env.FAIL === 'init') throw new Error(token);
  assert.equal(token, readFileSync('../expected', 'utf8'));
  assert(![...process.argv, ...process.execArgv].join(' ').includes(token));
  const config = JSON.parse(readFileSync(configPath));
  assert.deepEqual(config.imports, []);
  const entry = config.mcpServers.beidou;
  assert.equal(entry.bearerTokenEnv, 'BEIDOU_WEB_TOKEN');
  assert.equal(entry.baseUrl.replace('${BEIDOU_WEB_MCP_URL}', process.env.BEIDOU_WEB_MCP_URL), process.env.EXPECTED_URL);
  return {
    async callTool(server, tool, { args, timeoutMs, disableOAuth }) {
      assert.equal(server, 'beidou');
      assert.equal(timeoutMs, 30000);
      assert.equal(disableOAuth, true);
      appendFileSync('../calls', JSON.stringify([tool, args]) + '\n');
      if (process.env.FAIL) {
        console.error(token);
        process.stdout.write(token);
        if (process.env.FAIL === 'timeout') return new Promise(() => {});
        if (process.env.FAIL === 'interrupt') {
          process.kill(process.pid, 'SIGINT');
          return new Promise(() => {});
        }
        if (process.env.FAIL === '1') throw new Error('Unknown tool: ' + tool + token);
        if (process.env.FAIL === 'error') return { isError: true, content: [{ type: 'text', text: token }] };
        if (process.env.FAIL === 'business') return {
          isError: true, structuredContent: { ok: false, error: { code: 'target_changed', message: token } },
        };
        return { structuredContent: { issue: token } };
      }
      if (tool === 'searchWorkbenches') return { structuredContent: { ok: true, items: [args] } };
      return { structuredContent: JSON.parse(process.env.RESPONSE) };
    },
    async close() {},
  };
}
"""


class CatalogSkillTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.env = {"PATH": os.environ["PATH"], "EXPECTED_URL": "http://127.0.0.1:3000/api/mcp"}
        # TMPDIR may be inside a real checkout. Keep token and package discovery in this fixture.
        subprocess.run(["git", "init", "-q"], cwd=self.root, env=self.env, check=True)
        self.token = secrets.token_hex()
        (self.root / "expected").write_text(self.token)
        package = self.root / "web/node_modules/mcporter"
        package.mkdir(parents=True)
        (package / "package.json").write_text('{"type":"module","exports":"./index.js"}')
        (package / "index.js").write_text(FAKE)
        self.pilot = self.root / SKILL / "scripts/pilot"
        self.pilot.parent.mkdir(parents=True)
        shutil.copy(ROOT / SKILL / "scripts/pilot", self.pilot)
        shutil.copy(ROOT / SKILL / "mcporter.json", self.root / SKILL)

    def invoke(self, command, expected=0):
        if isinstance(command, str):
            command = ["workbench", *command.split()]
        result = subprocess.run(
            [self.pilot, *command], cwd=self.root, env=self.env, capture_output=True, text=True, timeout=10
        )
        self.assertFalse(self.token in result.stdout + result.stderr)
        self.assertEqual(result.returncode, expected, result.stderr)
        return result

    def test_operations(self):
        role = {"role": "dev/007"}
        job = {"id": "job-2", **role, "action": "idle", "status": "accepted", "source": "agent", "canCancel": False}
        calls = []

        def check(command, tool, payload, **result):
            response = {"ok": True, **result}
            self.env.update(BEIDOU_WEB_TOKEN=self.token, RESPONSE=json.dumps(response))
            self.assertEqual(json.loads(self.invoke(command).stdout), response)
            calls.append([tool, payload])

        for view in ("status", "snapshot", "party", "quests"):
            check(["client", view, "dev/007"], "getWorkbenchStatus", {**role, "view": view}, **{view: {}})
        for section, tool in (
            ("location", "getLocation"),
            ("appearance", "getAppearance"),
            ("stats", "getCharacterStats"),
            ("skills", "getSkills"),
            ("equipment", "getEquipment"),
            ("inventory", "getInventory"),
            ("players", "getNearbyPlayers"),
            ("monsters", "getNearbyMonsters"),
            ("activity", "getCurrentActivity"),
        ):
            command = ["client", section, "dev/007"]
            scope = "observable" if section in ("location", "appearance", "players", "monsters") else "private"
            fact = {"actor": "Hero", "scope": scope, "status": "ok", section: {"name": None}}
            check(command, tool, role, **role, characterId=7, fact=fact)
            if section not in ("location", "stats", "activity"):
                query = "红色 007"
                check(
                    [*command, "--query", query],
                    tool,
                    {**role, "query": query},
                    **role,
                    characterId=7,
                    fact={**fact, "query": query},
                )
        for kind, tool, query in (
            ("monster", "getMonsterInfo", "蜗牛"),
            ("item", "getItemInfo", "02000000"),
            ("map", "getMapInfo", "魔法密林 北部"),
        ):
            fact = {
                "scope": "reference",
                "source": "local-original-img",
                "status": "ok",
                "kind": kind,
                "query": query,
                "match": "id" if query.isdigit() else "exact",
                "items": [{"id": 2000000, "name": "红色药水"}] if query.isdigit() else [{"id": 100100, "name": query}],
                "complete": True,
                "omitted": 0,
            }
            check(["info", kind, query], tool, {"query": query}, fact=fact)
        check(["job", "list", "dev/007"], "listWorkbenchJobs", role, jobs=[job])
        check(["job", "list", "live/007"], "listWorkbenchJobs", {"role": "live/007"}, jobs=[])
        check(["job", "get", "job-2"], "getWorkbenchJob", {"id": "job-2"}, job=job)
        check(["job", "cancel", "job-1"], "cancelWorkbenchJob", {"id": "job-1"}, job=job)
        for action in ("open", "build", "rebuild", "idle", "close"):
            request = {"action": action}
            command = ["client", action, "dev/007"]
            if action in ("open", "build", "rebuild"):
                command.extend(["--ref", "feature/test", "--skip-ci"])
                request.update(ref="feature/test", skipCi=True)
                if action != "build":
                    command.append("--reuse-image")
                    request.update(reuseImage=True)
            check(command, "submitWorkbenchAction", {**role, "request": request}, job=job, interrupt=None)
        move = {"action": "move", "kind": "map", "target": "101000000"}
        check(["move", "dev/007", "--map", "101000000"], "submitWorkbenchAction", {**role, "request": move}, job=job)
        for request in (
            move,
            {"action": "party-invite", "sceneGeneration": 2, "partyGeneration": 3, "targetId": 42},
            {"action": "bot", "kind": "lpq"},
            {"action": "hunt", "skillId": 1001004},
        ):
            command = ["action", "submit", "dev/007", "--json", json.dumps(request)]
            check(command, "submitWorkbenchAction", {**role, "request": request}, job=job)
        self.assertEqual([json.loads(line) for line in (self.root / "calls").read_text().splitlines()], calls)

    def test_reject_before_dispatch(self):
        self.env.update(BEIDOU_WEB_TOKEN=self.token)
        for request in (
            "[]",
            self.token,
            '{"action":3}',
            '{"action":"hunt","skillId":NaN}',
            '{"action":"hunt","skillId":1e999}',
        ):
            self.invoke(["action", "submit", "dev/name", "--json", request], 2)
        self.invoke(["info", "item", "   "], 2)
        for command in (
            "info monster",
            "info map dev/name 100000000",
            "info item 2000000 --query 红色药水",
            "info submitWorkbenchAction dev/name",
            "info constructor dev/name",
            "client open test/name",
            "client close dev/../x",
            "move dev/name --map",
            "client build dev/name --reuse-image",
            "client stats dev/name --query hp",
            "client location dev/name --query map",
            "client skills dev/name --query",
            "client submitWorkbenchAction dev/name",
            "client constructor dev/name",
        ):
            self.invoke(command.split(), 2)
        self.assertFalse((self.root / "calls").exists())

    def test_fact_unavailable(self):
        for command, code in (
            (["client", "inventory", "dev/007"], "observation_unavailable"),
            (["info", "monster", "蜗牛"], "game_info_unavailable"),
        ):
            response = {"ok": False, "error": {"code": code, "message": self.token}}
            self.env.update(BEIDOU_WEB_TOKEN=self.token, RESPONSE=json.dumps(response))
            result = self.invoke(command, 1)
            self.assertFalse(result.stdout)
            self.assertEqual(json.loads(result.stderr)["error"], code)

    def test_write_failure_never_replayed(self):
        for code, command in (
            ("1", "client open dev/name"),
            ("0", "job cancel job-1"),
        ):
            self.env.update(BEIDOU_WEB_TOKEN=self.token, FAIL=code)
            result = self.invoke(command.split(), 1)
            self.assertFalse(result.stdout)
            self.assertIn("pilot job list", json.loads(result.stderr)["message"])
        self.assertEqual(len((self.root / "calls").read_text().splitlines()), 2)

    def test_rejection_preserves_code_only(self):
        for mode, error in (("error", "invalid_request"), ("business", "target_changed")):
            self.env.update(BEIDOU_WEB_TOKEN=self.token, FAIL=mode)
            result = self.invoke(["job", "cancel", "job-1"], 1)
            self.assertEqual(json.loads(result.stderr)["error"], error)
            self.assertNotIn("未知", result.stderr)
        self.assertEqual(len((self.root / "calls").read_text().splitlines()), 2)

    def test_submit_timeout_and_interrupt(self):
        clock = self.root / "clock.cjs"
        clock.write_text(
            "const timer = global.setTimeout;\n"
            "global.setTimeout = (fn, ms, ...args) => timer(fn, ms === 35000 ? 500 : ms, ...args);\n"
        )
        self.env.update(BEIDOU_WEB_TOKEN=self.token, NODE_OPTIONS="--require=./clock.cjs")
        for mode, error in (("timeout", "mcp_timeout"), ("interrupt", "mcp_interrupted"), ("init", "mcp_unavailable")):
            self.env.update(FAIL=mode)
            result = self.invoke(["client", "idle", "dev/name"], 1)
            self.assertFalse(result.stdout)
            self.assertEqual(json.loads(result.stderr)["error"], error)
            self.assertIn("pilot job list", json.loads(result.stderr)["message"])
        self.assertEqual(len((self.root / "calls").read_text().splitlines()), 2)

    def test_help_without_token_or_runtime(self):
        for command, expected in (
            ("", "workbench"),
            ("", "pilot info monster QUERY"),
            ("info", "pilot info item QUERY"),
            ("info map", "pilot info map QUERY"),
            ("client", "open"),
            ("client open", "--reuse-image"),
            ("client appearance", "ENV/NAME [--query TEXT]"),
        ):
            result = self.invoke([*command.split(), "--help"])
            self.assertIn(expected, result.stdout)
            self.assertFalse(result.stderr)

    def test_search_from_linked_checkout(self):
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
