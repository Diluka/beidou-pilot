import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { once } from "node:events";
import { mkdirSync, readFileSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join } from "node:path";
import { text } from "node:stream/consumers";
import { fileURLToPath } from "node:url";
import test, { type TestContext } from "node:test";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { NextRequest } from "next/server.js";
import { GET as getJob } from "../app/api/jobs/[id]/route.ts";
import { POST as cancelJob } from "../app/api/jobs/[id]/cancel/route.ts";
import { GET as getMcp, POST } from "../app/api/mcp/route.ts";
import { POST as submit } from "../app/api/workbenches/[environment]/[name]/actions/route.ts";
import { GET as listJobs } from "../app/api/workbenches/[environment]/[name]/jobs/route.ts";
import { GET as getCatalog } from "../app/api/workbenches/catalog/route.ts";
import { login, sessionCookie } from "../lib/auth.ts";
import { saveSnapshot } from "../lib/catalog/store.ts";
import type { CatalogRow } from "../lib/catalog/types.ts";
import { handoff, inGame, queued, testRepository } from "./client-fixture.ts";

const token = "test-web-token";
const authorization = `Bearer ${token}`;
const origin = "https://console.example";
const factTools = {
  getLocation: true, getAppearance: true, getCharacterStats: true, getSkills: true, getEquipment: true, getInventory: true,
  getParty: true, getQuests: true, getNearbyPlayers: true, getNearbyMonsters: true, getCurrentActivity: true,
};

function isolatedSession(t: TestContext) {
  const { root, serve } = testRepository(t);
  process.env.BEIDOU_WEB_TOKEN = token;
  process.env.BEIDOU_WEB_SESSION_FILE = join(root, "sessions.json");
  delete process.env.BEIDOU_WEB_TOKEN_FILE;
  return { root, serve, cookie: `${sessionCookie}=${login(token)}` };
}

async function catalog(query: string, headers: HeadersInit) {
  const response = await getCatalog(new NextRequest(`${origin}/api/workbenches/catalog?${query}`, { headers }));
  assert.match(response.headers.get("cache-control") ?? "", /no-store/);
  return response;
}

test("浏览器仅接受会话，MCP 仅接受当前令牌并检查 Origin、报文格式和实际字节数", async (t) => {
  const { cookie } = isolatedSession(t);
  assert.equal((await catalog("environment=dev", { authorization })).status, 401);
  const ping = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" });
  async function post(headers: Record<string, string>, body = ping) {
    const response = await POST(new NextRequest(`${origin}/api/mcp`, {
      method: "POST",
      headers: { accept: "application/json, text/event-stream", "content-type": "application/json", ...headers },
      body,
    }));
    assert.match(response.headers.get("cache-control") ?? "", /no-store/);
    assert.equal(response.headers.has("set-cookie"), false);
    assert.doesNotMatch(await response.text(), new RegExp(token));
    return response.status;
  }
  assert.equal(await post({ cookie }), 401);
  assert.equal(await post({ authorization: "Bearer wrong", cookie }), 401);
  assert.equal(await post({ authorization, origin: "https://other.example" }), 403);
  assert.equal(await post({ authorization, origin }), 200);
  assert.equal((await getMcp(new NextRequest(`${origin}/api/mcp`, { headers: { authorization } }))).status, 405);
  assert.equal(await post({ authorization }, `{${token}`), 400);
  assert.equal(await post({ authorization }, "中".repeat(24000)), 413);
  process.env.BEIDOU_WEB_TOKEN = "rotated-token";
  assert.equal(await post({ authorization }), 401);
  delete process.env.BEIDOU_WEB_TOKEN;
  assert.equal(await post({ authorization }), 503);
});

async function connect(t: TestContext) {
  const server = createServer(async (req, res) => {
    const incoming = new Headers();
    for (const [key, values] of Object.entries(req.headersDistinct)) {
      for (const value of values ?? []) incoming.append(key, value);
    }
    const request = new NextRequest(`http://${req.headers.host}${req.url}`, {
      method: req.method,
      headers: incoming,
      body: req.method === "POST" ? await text(req) : null,
    });
    const response = await (req.method === "GET" ? getMcp(request) : POST(request));
    res.writeHead(response.status, Object.fromEntries(response.headers));
    res.end(await response.text());
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server[Symbol.asyncDispose]());
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  const transport = new StreamableHTTPClientTransport(new URL(`http://127.0.0.1:${address.port}/api/mcp`), {
    requestInit: { headers: { authorization } },
  });
  const client = new Client({ name: "catalog-test", version: "1" });
  t.after(() => client.close());
  await client.connect(transport);
  assert.equal(transport.sessionId, undefined);
  return client;
}

test("SDK 通过无状态 Streamable HTTP 发现读写工具，和浏览器共享档案与严格校验", async (t) => {
  const { cookie } = isolatedSession(t);
  const headers = { cookie };
  const client = await connect(t);
  const { tools } = await client.listTools();
  assert.deepEqual(Object.fromEntries(tools.map(tool => [tool.name, tool.annotations?.readOnlyHint])), {
    searchWorkbenches: true, getWorkbenchStatus: true, listWorkbenchJobs: true, getWorkbenchJob: true,
    ...factTools,
    getMonsterInfo: true, getItemInfo: true, getMapInfo: true,
    submitWorkbenchAction: false, cancelWorkbenchJob: false,
  });
  for (const tool of tools) {
    assert.equal(tool.inputSchema.additionalProperties, false);
    if (!tool.annotations?.readOnlyHint) assert.equal(tool.annotations?.idempotentHint, false);
  }
  assert.deepEqual(tools.find(t => t.name === "searchWorkbenches")?.inputSchema.required, ["environment"]);
  assert.partialDeepStrictEqual(tools.find(t => t.name === "submitWorkbenchAction")?.inputSchema, {
    required: ["role", "request"], properties: { request: { additionalProperties: false, required: ["action"], properties: {
      action: { enum: ["open", "build", "rebuild", "close", "bot-start", "bot", "move", "combat", "hunt", "idle", "supply", "revive",
        "party-invite", "party-leave", "party-disband"] },
    } } },
  });
  const search = (args: Record<string, unknown>) => client.callTool({ name: "searchWorkbenches", arguments: args });
  assert.equal((await catalog("environment=dev", headers)).status, 503);
  const cold = await search({ environment: "dev" });
  assert.equal(cold.isError, true);
  assert.match(JSON.stringify(cold.content), /首次采集/);

  const collectedAt = Date.now();
  const row: CatalogRow = {
    id: "dev/123", name: "123", status: "stopped", freshness: "historical", source: "client",
    characterId: 10, characterName: "测试角色", job: 0, level: 8, mapId: 0, channel: 1,
    observedAt: collectedAt, channelAt: collectedAt, skillsAt: collectedAt, equipmentAt: collectedAt,
    skillsComplete: true, equipmentComplete: true,
    skills: [{ id: 1000, name: null, level: 1 }],
    equipment: [{ id: 1302000, name: null, slot: -11 }, { id: 1000000, name: null, slot: -1 }],
  };
  saveSnapshot("dev", collectedAt, [{ row, binding: null, run: "private-run" }]);
  const detail = { ...row, skillsFreshness: "historical", equipmentFreshness: "historical" };
  const expected = { ok: true, projection: "detail", items: [detail], total: 1, unknownCount: 0, collectedAt };
  const result = await search({ environment: "dev", name: "123", job: 0, limit: 5 });
  assert.deepEqual(result.structuredContent, expected);
  assert.deepEqual(result.content, [{ type: "text", text: JSON.stringify(result.structuredContent) }]);
  assert.deepEqual(await (await catalog("environment=dev&name=123&job=0&limit=5", headers)).json(), expected);
  const list = { ...expected, projection: "summary", items: [{ ...detail, skills: [], equipment: [row.equipment[0]] }] };
  assert.deepEqual((await search({ environment: "dev" })).structuredContent, list);
  assert.deepEqual(await (await catalog("environment=dev", headers)).json(), list);
  assert.deepEqual((await search({ environment: "dev", job: 1 })).structuredContent, { ...list, items: [], total: 0 });
  assert.equal((await search({})).isError, true);
  for (const args of [{ job: "0" }, { minLevel: 8, maxLevel: 3 }, { extra: true }, { limit: 101 }]) {
    assert.equal((await search({ environment: "dev", ...args })).isError, true);
  }
  for (const suffix of ["&job=", "&job=0xff", "&extra=true", "&limit=101", "&environment=live", "&minLevel=8&maxLevel=3"]) {
    assert.equal((await catalog(`environment=dev${suffix}`, headers)).status, 400);
  }
});

test("MCP 不指定角色就能查原版图鉴，区分无匹配和资料不可用", async t => {
  const { root } = isolatedSession(t);
  execFileSync("git", ["init", "-q"], { cwd: root });
  const cli = fileURLToPath(new URL("../../cli", import.meta.url));
  symlinkSync(cli, join(root, "cli"), "dir");
  const client = await connect(t);
  const call = (name: string, args: Record<string, unknown>) => client.callTool({ name, arguments: args });
  const missing = await call("getMonsterInfo", { query: "蜗牛" });
  assert.equal(missing.isError, true);
  assert.partialDeepStrictEqual(missing.structuredContent, { error: { code: "game_info_unavailable" } });
  assert.ok(!JSON.stringify(missing).includes(root));
  const config = join(root, "private/workbenches/config");
  mkdirSync(config, { recursive: true });
  writeFileSync(join(config, "resources.json"), JSON.stringify({ game_data: "../Data" }));
  execFileSync("python3", ["-B", "-c", `
from pathlib import Path
from test.img_fixture import write_img
import sys
data = Path(sys.argv[1])
write_img(data/'String/Mob.img', {'100101': {'name':'蓝蜗牛'}})
write_img(data/'Mob/0100101.img', {'info':{'level':2,'maxHP':15,'script':'not-public'}})
write_img(data/'String/MonsterBook.img', {'100101':{'episode':'图鉴记载','map':{'0':0},'reward':{'0':2000003}}})
write_img(data/'String/Consume.img', {'2000003':{'name':'蓝色药水'}})
write_img(data/'Item/Consume/0200.img', {'02000003':{'info':{'price':100},'spec':{'mp':100}}})
write_img(data/'String/Eqp.img', {'Eqp':{'Weapon':{'1372016':{'name':'凤凰短杖'}}}})
write_img(data/'Character/Weapon/01372016.img', {'info':{'reqJob':2,'reqLevel':78,'incMAD':93,'attackSpeed':6,'tuc':7}})
write_img(data/'String/Map.img', {'island':{'0':{'mapName':'入口'}}})
write_img(data/'Map/Map/Map0/000000000.img', {'life':{'0':{'type':'m','id':'100101'}}})
  `, join(root, "private/workbenches/Data")], { cwd: cli });
  for (const [name, kind, query, item] of [
    ["getMonsterInfo", "monster", "蓝蜗牛", { id: 100101, name: "蓝蜗牛", level: 2, maxHp: 15,
      book: { description: "图鉴记载", maps: [{ id: 0, name: "入口" }], rewards: [{ id: 2000003, name: "蓝色药水" }] } }],
    ["getItemInfo", "item", "2000003", { id: 2000003, name: "蓝色药水", category: "consume", basePrice: 100, effects: { mp: 100 } }],
    ["getItemInfo", "item", "1372016", { id: 1372016, name: "凤凰短杖", category: "equipment", attackSpeed: 6, upgradeSlots: 7,
      requirements: { level: 78, jobMask: 2 }, stats: { magicAttack: 93 } }],
    ["getMapInfo", "map", "0", { id: 0, name: "入口", monsters: [{ id: 100101, name: "蓝蜗牛" }], npcs: [] }],
  ] as const) {
    const result = await call(name, { query });
    assert.deepEqual(result.structuredContent, { ok: true, fact: { scope: "reference", source: "local-original-img", status: "ok",
      kind, query, match: kind === "monster" ? "exact" : "id", complete: true, omitted: 0, items: [item] } });
    assert.deepEqual(result.content, [{ type: "text", text: JSON.stringify(result.structuredContent) }]);
    for (const bad of [{}, { query, role: "dev/probe" }, { query, actor: "路人" }, { query: " " }, { query: "a".repeat(65) }]) {
      assert.equal((await call(name, bad)).isError, true);
    }
  }
  assert.partialDeepStrictEqual((await call("getMonsterInfo", { query: "不存在" })).structuredContent,
    { ok: true, fact: { match: "none", items: [] } });
});

test("MCP 按角色只读指定现场分区，按导演规则过滤并区分外观和私有属性", async (t) => {
  const { serve } = isolatedSession(t);
  const client = await connect(t);
  const role = "dev/probe", actor = "小北";
  const visible = { id: 1302000, name: "短剑", slot: -11, part: "武器" };
  const weapon = { ...visible, attributes: { weapon_attack: 17 } };
  const skill = { id: 1000, name: "蜗牛投掷术", level: 3 };
  const potion = { id: 2000000, name: "红色药水" };
  const stacks = [{ ...potion, slot: 1, quantity: 2 }, { ...potion, slot: 2, quantity: 3 }];
  const capacities = { 1: 24, 2: 24, 3: 24, 4: 24, 5: 24 };
  const member = { name: actor, level: 8, self: true, leader: true };
  const quest = { id: 1001, name: "新手训练" }, player = { name: "小舟", level: null };
  const target = { id: 100100, name: "蜗牛" };
  const sections = new Map<string, object>([
    ["location", { map_id: 0, map_name: "村庄", channel: 2 }],
    ["stats", { hp: 100, job: 0, level: 8, debug: "private-diagnostic" }],
    ["appearance", { complete: true, items: [weapon] }],
    ["equipment", { complete: true, items: [weapon] }],
    ["skills", { complete: true, items: [skill, { id: 1001, name: "团队治疗", level: 1 }] }],
    ["inventory", { complete: true, items: stacks, capacities }],
    ["party", { role: "leader", id: 42, members: [{ ...member, character_id: 7 }] }],
    ["quests", { accepted: [{ ...quest, progress: "private" }], available: [{ id: 1002, name: "训练结束" }], incomplete: false }],
    ["players", { complete: true, items: [{ ...player, character_id: 23 }, { name: "路人", level: 4 }] }],
    ["monsters", { complete: true, items: [{ ...target, count: 2, oid: 23 }, { id: 100101, name: "蓝蜗牛", count: 3 }] }],
    ["activity", { kind: "hunt", phase: "fight", target: { ...target, oid: 23 }, request_id: "private" }],
  ]);
  const requests = await serve("probe", request => {
    assert.equal(request.action, "facts");
    const [section] = request.sections;
    return { ok: true, data: { character_id: 7, name: actor, [section]: sections.get(section), debug: "private-diagnostic" } };
  });
  const list = { complete: true, omitted: 0 };
  for (const [name, section, scope, data, args] of [
    ["getLocation", "location", "observable", { mapId: 0, mapName: "村庄", channel: 2 }, {}],
    ["getCharacterStats", "stats", "private", { hp: 100 }, {}],
    ["getAppearance", "appearance", "observable", { ...list, items: [visible] }, { query: "武器" }],
    ["getEquipment", "equipment", "private", { ...list, items: [weapon] }, {}],
    ["getSkills", "skills", "private", { ...list, items: [skill] }, { query: "蜗牛" }],
    ["getInventory", "inventory", "private", { ...list, items: stacks, capacities, totals: [{ ...potion, quantity: 5 }] }, { query: "2000000" }],
    ["getParty", "party", "private", { role: "leader", members: [member] }, {}],
    ["getQuests", "quests", "private", { accepted: [quest], available: [], incomplete: false, omitted: 0 }, { query: "1001" }],
    ["getNearbyPlayers", "players", "observable", { ...list, items: [player] }, { query: "舟" }],
    ["getNearbyMonsters", "monsters", "observable", { ...list, items: [{ ...target, count: 2 }] }, { query: "100100" }],
    ["getCurrentActivity", "activity", "private", { kind: "hunt", phase: "fight", target }, {}],
  ] as const) {
    const result = await client.callTool({ name, arguments: { role, ...args } });
    assert.deepEqual(result.structuredContent, { ok: true, role, characterId: 7, fact: { actor, scope, status: "ok", ...args, [section]: data } }, name);
    assert.deepEqual(result.content, [{ type: "text", text: JSON.stringify(result.structuredContent) }]);
    assert.deepEqual(requests.splice(0), [{ action: "facts", sections: [section] }]);
  }
});

test("MCP 拒绝越界查询，身份不符、缺失读数或客户端失败均不泄漏诊断", async (t) => {
  const { serve } = isolatedSession(t);
  const client = await connect(t);
  const role = "dev/probe";
  const requests = await serve("probe", () => ({ ok: true, data: {
    character_id: 8, name: "private-other", location: { map_id: 42, channel: 2 }, stats: { hp: 100 },
  } }));
  const { tools } = await client.listTools();
  for (const name of Object.keys(factTools)) {
    const inputSchema = tools.find(tool => tool.name === name)?.inputSchema;
    assert.ok(inputSchema, name);
    const searchable = !["getLocation", "getCharacterStats", "getParty", "getCurrentActivity"].includes(name);
    assert.deepEqual(inputSchema.required, ["role"]);
    assert.deepEqual(Object.keys(inputSchema.properties ?? {}).sort(), searchable ? ["query", "role"] : ["role"]);
    if (searchable) assert.partialDeepStrictEqual(inputSchema.properties?.query, { type: "string", maxLength: 64 });
    for (const args of [{ actor: "小北" }, { query: searchable ? "x".repeat(65) : "x" }]) {
      assert.equal((await client.callTool({ name, arguments: { role, ...args } })).isError, true, name);
    }
  }
  assert.deepEqual(requests, []);
  await serve("missing", () => ({ ok: true, data: { character_id: 7, name: "小北", skills: null } }));
  await serve("failed", () => ({ ok: false, error: { code: "failed", message: "private-diagnostic" } }));
  for (const [name, target] of [["getLocation", role], ["getCharacterStats", role], ["getSkills", "dev/missing"], ["getInventory", "dev/failed"],
    ["getParty", "dev/missing"], ["getCurrentActivity", "dev/failed"], ["getQuests", role]]) {
    const result = await client.callTool({ name, arguments: { role: target } });
    assert.equal(result.isError, true);
    assert.partialDeepStrictEqual(result.structuredContent, { ok: false, error: { code: "observation_unavailable" } });
    assert.doesNotMatch(JSON.stringify(result), /private-/);
  }
});

test("MCP 只接收结构化动作，现场读数与业务错误不暴露宿主诊断", async (t) => {
  const { serve } = isolatedSession(t);
  const client = await connect(t);
  const role = "dev/probe";
  const action = (args: Record<string, unknown>) => client.callTool({ name: "submitWorkbenchAction", arguments: { role, ...args } });
  for (const args of [
    { request: { action: "cli", commandLine: "status" } }, { request: { action: "click", x: 10, y: 20 } },
    { request: { action: "gacha" } },
    { request: { action: "open", source: "web" } }, { request: { action: "open" }, source: "web" },
    { request: { action: "open", skipCi: "false" } },
  ]) assert.equal((await action(args)).isError, true);
  const invalid = await action({ request: { action: "hunt", skillId: 123, areaSkillId: 123 } });
  assert.equal(invalid.isError, true);
  assert.deepEqual(invalid.structuredContent, { ok: false, error: { code: "invalid_action", message: "单体与群攻不能指定同一个技能 ID。" } });
  assert.deepEqual(invalid.content, [{ type: "text", text: JSON.stringify(invalid.structuredContent) }]);
  const view = (args: Record<string, unknown>) => client.callTool({ name: "getWorkbenchStatus", arguments: { role, ...args } });
  assert.equal((await view({ view: "logs" })).isError, true);
  assert.partialDeepStrictEqual((await view({ role: "dev/../probe" })).structuredContent, { ok: false, error: { code: "invalid_role" } });
  await serve("probe", ({ action }) => {
    if (action === "status") return { ok: true, bot: { ready: false, reason: "private-diagnostic" }, targets: null,
      data: { stage: "STARTING", running: true, instance_id: "i", run_id: inGame().data.run_id, debug: "private-diagnostic" } };
    if (action === "quests") return { ok: true, data: { accepted: [], available: [], incomplete: false } };
    if (action === "party") return { ok: true, data: { instance_id: "i", character_id: 7, role: "none", party_id: null,
      leader_id: null, map_id: 42, scene_generation: 1, party_generation: 2, members: [], players: [], players_complete: true } };
    assert.equal(action, "snapshot");
    return { ok: false, error: { code: "snapshot_failed", message: "private-diagnostic" } };
  });
  const status = await view({});
  assert.partialDeepStrictEqual(status.structuredContent, { ok: true, status: { stage: "STARTING" } });
  assert.doesNotMatch(JSON.stringify(status), /private-diagnostic|stderr|spawn/);
  assert.partialDeepStrictEqual((await view({ view: "party" })).structuredContent, { ok: true, party: { sceneGeneration: 1, partyGeneration: 2 } });
  assert.deepEqual((await view({ view: "quests" })).structuredContent, { ok: true, quests: { accepted: [], available: [], incomplete: false } });
  const failed = await view({ view: "snapshot" });
  assert.equal(failed.isError, true);
  assert.partialDeepStrictEqual(failed.structuredContent, { ok: false, error: { code: "observation_unavailable" } });
  assert.doesNotMatch(JSON.stringify(failed), /private-diagnostic/);
});

test("Web 与 MCP 共用工作台占用、作业历史和定向取消，Agent 不取得原始输出", async (t) => {
  const { cookie, root, serve } = isolatedSession(t);
  const client = await connect(t);
  mkdirSync(join(root, "workbenches"));
  const requestId = "1234567890abcdef1234567890abcdef";
  const nextId = "b".repeat(32);
  const releaseMove = Promise.withResolvers<void>();
  let transferring = false;
  const requests = await serve("probe", async (request, progress) => {
    if (request.action === "status") return transferring ? handoff() : inGame();
    if (request.action === "idle") return transferring ? queued("c".repeat(32), nextId)
      : { ok: true, data: { status: "idle", message: "已停止", target_request_id: requestId } };
    if (request.action === "move") {
      if (request.target === "43") return queued(nextId);
      progress({ requestId });
      await releaseMove.promise;
      return { ok: false, error: { code: "superseded", message: "private-result" } };
    }
    progress({ requestId });
    return { ok: true, data: { status: "accepted", message: "private-result", request_id: requestId } };
  });
  writeFileSync(join(root, "workbenches/workbench"), `#!/bin/sh
echo 'private-diagnostic' >&2
echo "$*" >> actions
case "$*" in
  'dev/probe open')
    i=0
    while [ ! -f release ] && [ "$i" -lt 500 ]; do sleep 0.01; i=$((i+1)); done
    echo '{"ok":true,"command":"open","data":{"ready":true,"stage":"IN_GAME"}}';;
  *) exit 1;;
esac
`, { mode: 0o700 });

  const role = "dev/probe";
  const context = { params: Promise.resolve({ environment: "dev", name: "probe" }) };
  const web = (path: string, body?: object) => new NextRequest(`${origin}/api/${path}`, {
    headers: { cookie, origin, "content-type": "application/json" }, method: body ? "POST" : "GET", body: JSON.stringify(body),
  });
  const post = (action: string) => submit(web(`workbenches/${role}/actions`, { action }), context);
  const detail = async (id: string) => (await getJob(web(`jobs/${id}`), { params: Promise.resolve({ id }) })).json();
  const call = async (name: string, args: Record<string, unknown>) => {
    const result = await client.callTool({ name, arguments: args });
    assert.doesNotMatch(JSON.stringify(result), /private-diagnostic|private-result|"output"/);
    assert.ok(result.structuredContent);
    assert.deepEqual(result.content, [{ type: "text", text: JSON.stringify(result.structuredContent) }]);
    return result.structuredContent;
  };
  const agentSubmit = (action: string) => call("submitWorkbenchAction", { role, request: { action } });
  const opened = await post("open");
  assert.equal(opened.status, 202);
  const { job: opening } = await opened.json();
  try {
    assert.partialDeepStrictEqual(await agentSubmit("close"), { ok: false, error: { code: "job_conflict" } });
    assert.partialDeepStrictEqual(await call("cancelWorkbenchJob", { id: opening.id }), { ok: false, error: { code: "not_cancellable" } });
  } finally {
    writeFileSync(join(root, "release"), "");
  }
  await t.waitFor(async () => assert.equal((await detail(opening.id)).job.status, "succeeded"), { timeout: 5000 });
  assert.match((await detail(opening.id)).job.output, /private-diagnostic/);
  assert.partialDeepStrictEqual(await call("getWorkbenchJob", { id: opening.id }), { job: { status: "succeeded" } });

  for (const source of ["agent", "web"]) {
    const submitted = source === "agent" ? await agentSubmit("hunt") : await (await post("hunt")).json();
    assert.partialDeepStrictEqual(submitted, { ok: true, job: { source, role, action: "hunt" } });
    const id = submitted.job.id;
    await t.waitFor(async () => assert.equal((await detail(id)).job.canCancel, true), { timeout: 5000 });
    assert.match((await detail(id)).job.output, /private-result/);
    assert.partialDeepStrictEqual(await call("getWorkbenchJob", { id }), { ok: true, job: { id, source, status: "accepted", canCancel: true } });
    assert.equal((await client.callTool({ name: "cancelWorkbenchJob", arguments: { id, source: "web" } })).isError, true);
    const cancelled = source === "agent"
      ? await (await cancelJob(web(`jobs/${id}/cancel`, {}), { params: Promise.resolve({ id }) })).json()
      : await call("cancelWorkbenchJob", { id });
    assert.partialDeepStrictEqual(cancelled, { ok: true, job: { source: source === "agent" ? "web" : "agent", targetJobId: id } });
    await t.waitFor(async () => assert.equal((await detail(id)).job.status, "cancelled"), { timeout: 5000 });
    assert.partialDeepStrictEqual(await call("getWorkbenchJob", { id }), { job: { status: "cancelled", canCancel: false } });
  }
  const first = await (await submit(web(`workbenches/${role}/actions`, { action: "move", kind: "map", target: "42" }), context)).json();
  try {
    await t.waitFor(async () => assert.equal((await detail(first.job.id)).job.canCancel, true), { timeout: 5000 });
    transferring = true;
    assert.partialDeepStrictEqual(await call("getWorkbenchStatus", { role }), {
      status: { bot: { canReceive: true, ready: false, reason: "command_handoff" }, targets: null },
    });
    const next = await call("submitWorkbenchAction", { role, request: { action: "move", kind: "map", target: "43" } });
    assert.partialDeepStrictEqual(next, { ok: true, job: { action: "move", source: "agent" } });
    assert.ok(typeof next === "object" && "job" in next && next.job && typeof next.job === "object" &&
      "id" in next.job && typeof next.job.id === "string");
    const id = next.job.id;
    await t.waitFor(async () => assert.equal((await detail(id)).job.status, "deferred"), { timeout: 5000 });
    assert.partialDeepStrictEqual(await call("getWorkbenchJob", { id }), { job: { status: "deferred", canCancel: true, requestId: nextId } });
    assert.partialDeepStrictEqual(await call("cancelWorkbenchJob", { id: first.job.id }), { ok: false, error: { code: "not_cancellable" } });
    assert.partialDeepStrictEqual(await agentSubmit("close"), { ok: false, error: { code: "job_conflict" } });
    const stop = await (await cancelJob(web(`jobs/${id}/cancel`, {}), { params: Promise.resolve({ id }) })).json();
    await t.waitFor(async () => assert.equal((await detail(stop.job.id)).job.status, "deferred"), { timeout: 5000 });
    assert.partialDeepStrictEqual(await call("getWorkbenchJob", { id }), { job: { status: "deferred", canCancel: false } });
  } finally {
    releaseMove.resolve();
  }
  await t.waitFor(async () => assert.equal((await detail(first.job.id)).job.status, "superseded"), { timeout: 5000 });
  const history = await call("listWorkbenchJobs", { role });
  assert.deepEqual(history, await (await listJobs(web(`workbenches/${role}/jobs`), context)).json());
  assert.equal(readFileSync(join(root, "actions"), "utf8").trim(), "dev/probe open");
  const pair = [{ action: "hunt" }, { action: "run" }, { action: "idle", ifRequestId: requestId }];
  assert.deepEqual(requests.filter(r => r.action !== "status"), [...pair, ...pair,
    { action: "move", kind: "map", target: "42" }, { action: "move", kind: "map", target: "43" },
    { action: "run" }, { action: "idle", ifRequestId: nextId },
  ]);

  await t.test("时空裂缝报名绑定主控和默认有效期，MCP 状态只展示已确认的关号", async t => {
    const state = inGame();
    const requests = await serve("lpq", ({ action }) => action === "status"
      ? { ...state, bot: { ...state.bot, lpq: { level: 5, leader: "private-result" } } }
      : { ok: true, data: { status: "accepted", message: "已受理", request_id: requestId } });
    const role = "dev/lpq";
    const request = { action: "bot", kind: "lpq" };
    const content = await call("submitWorkbenchAction", { role, request });
    assert.ok(typeof content === "object" && "job" in content);
    const job = content.job;
    assert.ok(job && typeof job === "object" && "id" in job && typeof job.id === "string");
    const { id } = job;
    await t.waitFor(async () => assert.equal((await detail(id)).job.status, "accepted"), { timeout: 5000 });
    assert.partialDeepStrictEqual(await call("getWorkbenchJob", { id }), {
      job: { label: "机器人 lpq", source: "agent", status: "accepted", requestId },
    });
    assert.deepEqual(requests, [{ action: "status" }, { ...request, sessionId: state.bot.receiver.sessionId, ttl: 10 }]);
    assert.partialDeepStrictEqual(await call("getWorkbenchStatus", { role, view: "status" }), {
      status: { bot: { lpq: { level: 5 } } },
    });
  });

  await t.test("MCP 将跟随目标和有效期传给客户端，并返回受理请求号", async t => {
    const requestId = "f".repeat(32);
    const requests = await serve("follow", ({ action }) => {
      if (action === "status") return inGame();
      return { ok: true, data: { status: "accepted", message: "已受理", request_id: requestId } };
    });
    const request = { action: "bot", kind: "follow", target: "队长", ttl: 60 };
    const content = await call("submitWorkbenchAction", { role: "dev/follow", request });
    assert.ok(typeof content === "object" && "job" in content);
    const job = content.job;
    assert.ok(job && typeof job === "object" && "id" in job && typeof job.id === "string");
    const { id } = job;
    await t.waitFor(async () => assert.equal((await detail(id)).job.status, "accepted"), { timeout: 5000 });
    assert.partialDeepStrictEqual(await call("getWorkbenchJob", { id }), {
      ok: true, job: { action: "bot", source: "agent", status: "accepted", requestId },
    });
    assert.deepEqual(requests, [{ action: "status" }, { ...request, sessionId: inGame().bot.receiver.sessionId }]);
  });
});
