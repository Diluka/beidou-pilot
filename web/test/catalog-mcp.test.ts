import assert from "node:assert/strict";
import { once } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { text } from "node:stream/consumers";
import test, { type TestContext } from "node:test";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { NextRequest } from "next/server.js";
import { GET as getMcp, POST } from "../app/api/mcp/route.ts";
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
  process.env = { ...previous, BEIDOU_WEB_TOKEN: token, BEIDOU_WEB_SESSION_FILE: join(dir, "sessions.json") };
  delete process.env.BEIDOU_WEB_TOKEN_FILE;
  t.after(() => {
    process.env = previous;
    rmSync(dir, { recursive: true, force: true });
  });
  return `${sessionCookie}=${login(token)}`;
}

function catalog(query: string, headers: HeadersInit) {
  const response = getCatalog(new NextRequest(`${origin}/api/workbenches/catalog?${query}`, { headers }));
  assert.match(response.headers.get("cache-control") ?? "", /no-store/);
  return response;
}

test("浏览器仅接受会话，MCP 仅接受当前令牌并检查 Origin、报文格式和实际字节数", async (t) => {
  const cookie = isolatedSession(t);
  assert.equal(catalog("environment=dev", { authorization }).status, 401);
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

test("SDK 通过无状态 Streamable HTTP 发现并调用唯一只读工具，和浏览器共享档案与严格校验", async (t) => {
  const headers = { cookie: isolatedSession(t) };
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
  const { tools } = await client.listTools();
  assert.deepEqual(tools.map(tool => tool.name), ["search_workbenches"]);
  assert.equal(tools[0].annotations?.readOnlyHint, true);
  assert.deepEqual(tools[0].inputSchema.required, ["environment"]);
  const search = (args: Record<string, unknown>) => client.callTool({ name: "search_workbenches", arguments: args });
  assert.equal(catalog("environment=dev", headers).status, 503);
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
  assert.deepEqual(await catalog("environment=dev&name=123&job=0&limit=5", headers).json(), expected);
  const list = { ...expected, projection: "summary", items: [{ ...detail, skills: [], equipment: [row.equipment[0]] }] };
  assert.deepEqual((await search({ environment: "dev" })).structuredContent, list);
  assert.deepEqual(await catalog("environment=dev", headers).json(), list);
  assert.deepEqual((await search({ environment: "dev", job: 1 })).structuredContent, { ...list, items: [], total: 0 });
  assert.equal((await search({})).isError, true);
  for (const args of [{ job: "0" }, { minLevel: 8, maxLevel: 3 }, { extra: true }, { limit: 101 }]) {
    assert.equal((await search({ environment: "dev", ...args })).isError, true);
  }
  for (const suffix of ["&job=", "&job=0xff", "&extra=true", "&limit=101", "&environment=live", "&minLevel=8&maxLevel=3"]) {
    assert.equal(catalog(`environment=dev${suffix}`, headers).status, 400);
  }
});
