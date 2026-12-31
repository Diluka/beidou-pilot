import assert from "node:assert/strict";
import { once } from "node:events";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { text } from "node:stream/consumers";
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

const token = "test-web-token";
const authorization = `Bearer ${token}`;
const origin = "https://console.example";

function isolatedSession(t: TestContext) {
  const previous = process.env;
  const dir = mkdtempSync(join(tmpdir(), "beidou-catalog-mcp-"));
  process.env = { ...previous, BEIDOU_REPOSITORY_ROOT: dir, BEIDOU_WEB_TOKEN: token, BEIDOU_WEB_SESSION_FILE: join(dir, "sessions.json") };
  delete process.env.BEIDOU_WEB_TOKEN_FILE;
  t.after(() => {
    process.env = previous;
    rmSync(dir, { recursive: true, force: true });
  });
  return { root: dir, cookie: `${sessionCookie}=${login(token)}` };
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
    search_workbenches: true, get_workbench_status: true, list_workbench_jobs: true, get_workbench_job: true,
    submit_workbench_action: false, cancel_workbench_job: false,
  });
  for (const tool of tools) {
    assert.equal(tool.inputSchema.additionalProperties, false);
    if (!tool.annotations?.readOnlyHint) assert.equal(tool.annotations?.idempotentHint, false);
  }
  assert.deepEqual(tools.find(t => t.name === "search_workbenches")?.inputSchema.required, ["environment"]);
  assert.partialDeepStrictEqual(tools.find(t => t.name === "submit_workbench_action")?.inputSchema, {
    required: ["role", "request"], properties: { request: { additionalProperties: false, required: ["action"], properties: {
      action: { enum: ["open", "build", "rebuild", "close", "bot", "move", "combat", "hunt", "idle", "supply", "revive",
        "party-invite", "party-leave", "party-disband"] },
    } } },
  });
  const search = (args: Record<string, unknown>) => client.callTool({ name: "search_workbenches", arguments: args });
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

test("MCP 只接收结构化动作，现场读数与业务错误不暴露宿主诊断", async (t) => {
  const { root } = isolatedSession(t);
  const client = await connect(t);
  const role = "dev/probe";
  const action = (args: Record<string, unknown>) => client.callTool({ name: "submit_workbench_action", arguments: { role, ...args } });
  for (const args of [
    { request: { action: "cli", commandLine: "status" } }, { request: { action: "click", x: 10, y: 20 } },
    { request: { action: "open", source: "web" } }, { request: { action: "open" }, source: "web" },
    { request: { action: "open", skipCi: "false" } },
  ]) assert.equal((await action(args)).isError, true);
  const invalid = await action({ request: { action: "hunt", skillId: 123, areaSkillId: 123 } });
  assert.equal(invalid.isError, true);
  assert.deepEqual(invalid.structuredContent, { ok: false, error: { code: "invalid_action", message: "单体与群攻不能指定同一个技能 ID。" } });
  assert.deepEqual(invalid.content, [{ type: "text", text: JSON.stringify(invalid.structuredContent) }]);
  const view = (args: Record<string, unknown>) => client.callTool({ name: "get_workbench_status", arguments: { role, ...args } });
  assert.equal((await view({ view: "logs" })).isError, true);
  assert.partialDeepStrictEqual((await view({ role: "dev/../probe" })).structuredContent, { ok: false, error: { code: "invalid_role" } });
  mkdirSync(join(root, "workbenches"));
  writeFileSync(join(root, "workbenches/workbench"), `#!/bin/sh
echo 'private-diagnostic' >&2
case "$*" in
  'dev/probe status') echo '{"ok":true,"data":{"stage":"STARTING","running":true,"debug":"private-diagnostic"}}';;
  'dev/probe quick quests') echo '{"ok":true,"data":{"accepted":[],"available":[],"incomplete":false}}';;
  'dev/probe quick party list') echo '{"ok":true,"data":{"instance_id":"i","character_id":7,"role":"none","party_id":null,"leader_id":null,"map_id":42,"scene_generation":1,"party_generation":2,"members":[],"players":[],"players_complete":true}}';;
  *) echo 'private-diagnostic'; exit 1;;
esac
`, { mode: 0o700 });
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
  const { cookie, root } = isolatedSession(t);
  const client = await connect(t);
  mkdirSync(join(root, "workbenches"));
  const bot = join(root, "private/workbenches/dev/probe/bot");
  mkdirSync(join(bot, "queue/done"), { recursive: true });
  mkdirSync(join(bot, "queue/rejected"), { recursive: true });
  writeFileSync(join(bot, "state.json"), JSON.stringify({ mode: "agent", session_id: "session", ts_ms: Date.now(), coordination: { character_id: 7 } }));
  writeFileSync(join(bot, "targets.json"), JSON.stringify({ map_id: 42, character_id: 7, platforms: [] }));
  const requestId = "1234567890abcdef1234567890abcdef";
  const receiver = "a".repeat(32);
  const nextId = "b".repeat(32);
  writeFileSync(join(root, "workbenches/workbench"), `#!/bin/sh
  echo 'private-diagnostic' >&2
  case "$*" in
  'dev/probe status') echo '{"ok":true,"data":{"stage":"IN_GAME","running":true,"run_id":"r","instance_id":"i","character":{"id":7,"hp":100},"map_id":42,"native_values_valid":true}}'; exit 0;;
  'dev/probe script status')
    if [ -f handoff ]; then
      echo '{"ok":true,"data":{"run_id":"r","instance_id":"i","ready":true,"character_id":7,"command_session_id":"${receiver}","map_id":42,"scene_generation":9,"scripts":[{"id":"${receiver}","status":"completed","control_released":true,"module_root":"/opt/beidou-pilot/bot","modules":[{"name":"lib.agent.manager"}]}]}}'
    else
      echo '{"ok":true,"data":{"run_id":"r","instance_id":"i","scripts":[{"id":"session","status":"running","control_released":false,"module_root":"/opt/beidou-pilot/bot","modules":[{"name":"lib.agent.manager"}]}]}}'
    fi; exit 0;;
esac
echo "$*" >> actions
case "$*" in
  'dev/probe open')
    i=0
    while [ ! -f release ] && [ "$i" -lt 500 ]; do sleep 0.01; i=$((i+1)); done
    echo '{"ok":true,"command":"open","data":{"ready":true,"stage":"IN_GAME"}}';;
  'dev/probe quick hunt') echo '{"ok":true,"data":{"status":"accepted","message":"private-result","request_id":"${requestId}"}}';;
  'dev/probe quick idle --if-request-id ${requestId}') echo '{"ok":true,"data":{"status":"idle","message":"已停止","target_request_id":"${requestId}"}}';;
  'dev/probe quick move map 42')
    echo 'BEIDOU_REQUEST_ID=${requestId}' >&2
    i=0
    while [ ! -f release-move ] && [ "$i" -lt 500 ]; do sleep 0.01; i=$((i+1)); done
    echo '{"ok":false,"error":{"code":"superseded","message":"private-result"}}'; exit 1;;
  'dev/probe quick move map 43') echo '{"ok":true,"data":{"status":"queued","message":"private-result","request_id":"${nextId}"}}';;
  'dev/probe quick idle --if-request-id ${nextId}') echo '{"ok":true,"data":{"status":"queued","message":"private-result","target_request_id":"${nextId}","request_id":"${"c".repeat(32)}"}}';;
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
  const agentSubmit = (action: string) => call("submit_workbench_action", { role, request: { action } });
  const opened = await post("open");
  assert.equal(opened.status, 202);
  const { job: opening } = await opened.json();
  try {
    assert.partialDeepStrictEqual(await agentSubmit("close"), { ok: false, error: { code: "job_conflict" } });
    assert.partialDeepStrictEqual(await call("cancel_workbench_job", { id: opening.id }), { ok: false, error: { code: "not_cancellable" } });
  } finally {
    writeFileSync(join(root, "release"), "");
  }
  await t.waitFor(async () => assert.equal((await detail(opening.id)).job.status, "succeeded"), { timeout: 5000 });

  for (const source of ["agent", "web"]) {
    const submitted = source === "agent" ? await agentSubmit("hunt") : await (await post("hunt")).json();
    assert.partialDeepStrictEqual(submitted, { ok: true, job: { source, role, action: "hunt" } });
    const id = submitted.job.id;
    await t.waitFor(async () => assert.equal((await detail(id)).job.canCancel, true), { timeout: 5000 });
    assert.match((await detail(id)).job.output, /private-diagnostic/);
    assert.partialDeepStrictEqual(await call("get_workbench_job", { id }), { ok: true, job: { id, source, status: "accepted", canCancel: true } });
    assert.equal((await client.callTool({ name: "cancel_workbench_job", arguments: { id, source: "web" } })).isError, true);
    const cancelled = source === "agent"
      ? await (await cancelJob(web(`jobs/${id}/cancel`, {}), { params: Promise.resolve({ id }) })).json()
      : await call("cancel_workbench_job", { id });
    assert.partialDeepStrictEqual(cancelled, { ok: true, job: { source: source === "agent" ? "web" : "agent", targetJobId: id } });
    await t.waitFor(async () => assert.equal((await detail(id)).job.status, "cancelled"), { timeout: 5000 });
    assert.partialDeepStrictEqual(await call("get_workbench_job", { id }), { job: { status: "cancelled", canCancel: false } });
  }
  const first = await (await submit(web(`workbenches/${role}/actions`, { action: "move", kind: "map", target: "42" }), context)).json();
  try {
    await t.waitFor(async () => assert.equal((await detail(first.job.id)).job.canCancel, true), { timeout: 5000 });
    writeFileSync(join(root, "handoff"), "");
    assert.partialDeepStrictEqual(await call("get_workbench_status", { role }), {
      status: { bot: { canReceive: true, ready: false, reason: "command_handoff" }, targets: null },
    });
    const next = await call("submit_workbench_action", { role, request: { action: "move", kind: "map", target: "43" } });
    assert.partialDeepStrictEqual(next, { ok: true, job: { action: "move", source: "agent" } });
    assert.ok(typeof next === "object" && "job" in next && next.job && typeof next.job === "object" &&
      "id" in next.job && typeof next.job.id === "string");
    const id = next.job.id;
    await t.waitFor(async () => assert.equal((await detail(id)).job.status, "deferred"), { timeout: 5000 });
    assert.partialDeepStrictEqual(await call("get_workbench_job", { id }), { job: { status: "deferred", canCancel: true, requestId: nextId } });
    assert.partialDeepStrictEqual(await call("cancel_workbench_job", { id: first.job.id }), { ok: false, error: { code: "not_cancellable" } });
    assert.partialDeepStrictEqual(await agentSubmit("close"), { ok: false, error: { code: "job_conflict" } });
    const stop = await (await cancelJob(web(`jobs/${id}/cancel`, {}), { params: Promise.resolve({ id }) })).json();
    await t.waitFor(async () => assert.equal((await detail(stop.job.id)).job.status, "deferred"), { timeout: 5000 });
    assert.partialDeepStrictEqual(await call("get_workbench_job", { id }), { job: { status: "deferred", canCancel: false } });
  } finally {
    writeFileSync(join(root, "release-move"), "");
  }
  await t.waitFor(async () => assert.equal((await detail(first.job.id)).job.status, "superseded"), { timeout: 5000 });
  const history = await call("list_workbench_jobs", { role });
  assert.deepEqual(history, await (await listJobs(web(`workbenches/${role}/jobs`), context)).json());
  assert.deepEqual(readFileSync(join(root, "actions"), "utf8").trim().split("\n"), [
    "dev/probe open", "dev/probe quick hunt", `dev/probe quick idle --if-request-id ${requestId}`,
    "dev/probe quick hunt", `dev/probe quick idle --if-request-id ${requestId}`,
    "dev/probe quick move map 42", "dev/probe quick move map 43", `dev/probe quick idle --if-request-id ${nextId}`,
  ]);
});
