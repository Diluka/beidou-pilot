import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { Worker } from "node:worker_threads";
import { NextRequest } from "next/server.js";
import { GET } from "../app/api/fleet/[environment]/llm-logs/route.ts";
import { login, sessionCookie } from "../lib/auth.ts";
import { readChatLog, registerChatLog } from "../lib/coop/chat-log-reader.ts";

test("日志查询先认证，限定分区和单个轮次，详情仅从选定分区返回且禁止缓存", { concurrency: false }, async t => {
  const env = process.env;
  process.env = { ...env, BEIDOU_WEB_TOKEN: randomUUID() };
  delete process.env.BEIDOU_WEB_TOKEN_FILE;
  delete process.env.BEIDOU_WEB_SESSION_FILE;
  t.after(() => { process.env = env; });
  const session = login(process.env.BEIDOU_WEB_TOKEN);
  assert.ok(session);
  function get(environment: string, query = "", cookie = session) {
    const request = new NextRequest(`https://console.example/api/fleet/${environment}/llm-logs${query}`, {
      headers: { cookie: `${sessionCookie}=${cookie}` },
    });
    return GET(request, { params: Promise.resolve({ environment }) });
  }
  const id = randomUUID();
  assert.equal((await get("dev", `?id=${id}`, "")).status, 401);
  assert.equal((await get("dev", `?session=${id}`, "")).status, 401);
  assert.equal((await get("test", "?id=bad", "")).status, 401);
  assert.equal((await get("test")).status, 400);
  for (const query of ["?id=", "?id=bad", `?id=${id}&id=${id}`, "?session=", `?session=bad&id=${id}`, `?session=${id}&session=${id}`]) {
    assert.equal((await get("dev", query)).status, 400);
  }
  const worker = new Worker(`
    const { parentPort, workerData } = require("node:worker_threads");
    parentPort.on("message", ({ event, reply, id, sessionId }) => {
      if (event !== "chat.log") throw new Error(event);
      reply.postMessage({ rows: [], detail: id === workerData ? { id } : undefined,
        session: sessionId === workerData ? { id: sessionId, messages: [] } : undefined });
      reply.close();
    });`, { eval: true, workerData: id });
  t.after(async () => { await worker.terminate(); });
  registerChatLog("dev", worker, "test-model");
  const ready = { ok: true, mode: "ready", model: "test-model", rows: [] };
  const [list, detail, missing, disabled] = await Promise.all([
    get("dev"), get("dev", `?id=${id}`), get("dev", `?id=${randomUUID()}`), get("live", `?id=${id}`),
  ]);
  for (const response of [list, detail, missing, disabled]) {
    assert.equal(response.status, 200);
    assert.match(response.headers.get("cache-control") ?? "", /no-store/);
  }
  assert.deepEqual(await list.json(), ready);
  assert.deepEqual(await detail.json(), { ...ready, detail: { id } });
  assert.deepEqual(await missing.json(), ready);
  assert.deepEqual(await disabled.json(), { ok: true, mode: "disabled", rows: [] });
  assert.deepEqual(await (await get("dev", `?session=${id}`)).json(), { ...ready, session: { id, messages: [] } });
  assert.deepEqual(await (await get("live", `?session=${id}`)).json(), { ok: true, mode: "disabled", rows: [] });
});

test("协调器未回复时查询超时降级，不阻塞后续请求", { timeout: 5000, concurrency: false }, async t => {
  const worker = new Worker(`
    const { parentPort } = require("node:worker_threads");
    parentPort.on("message", ({ reply }) => {
      reply.on("close", () => parentPort.close());
    });`, { eval: true });
  t.after(async () => { await worker.terminate(); });
  const done = once(worker, "exit");
  registerChatLog("dev", worker, "local-test");
  assert.deepEqual(await readChatLog("dev"), { mode: "waiting", model: "local-test", rows: [] });
  assert.deepEqual(await done, [0]);
});

test("持锁协调器通过独立端口提供日志，未持锁和退出时返回等待状态", { concurrency: false }, async () => {
  const root = mkdtempSync(join(tmpdir(), "chat-log-"));
  const chat = { model: "local-test", baseURL: "http://localhost.invalid", apiKey: "not-for-display" };
  const workers = new Map<Worker, Promise<unknown[]>>();
  const broadcasts: unknown[] = [];
  function start() {
    const worker = new Worker(new URL("../lib/fleet/worker.ts", import.meta.url), {
      workerData: { root, environment: "dev", chat },
    });
    workers.set(worker, once(worker, "exit"));
    worker.on("message", message => broadcasts.push(message));
    registerChatLog("dev", worker, chat.model);
    return worker;
  }
  try {
    const owner = start();
    const ready = { mode: "ready", model: chat.model, rows: [] };
    const waiting = { mode: "waiting", model: chat.model, rows: [] };
    assert.deepEqual(await readChatLog("dev", randomUUID()), ready);
    const standby = start();
    assert.deepEqual(await readChatLog("dev"), waiting);
    registerChatLog("dev", owner, chat.model);
    standby.postMessage("stop");
    await workers.get(standby);
    assert.deepEqual(await readChatLog("dev"), ready);
    owner.postMessage("stop");
    await workers.get(owner);
    assert.deepEqual(await readChatLog("dev"), waiting);
    assert.deepEqual(broadcasts, []);
  } finally {
    for (const worker of workers.keys()) worker.postMessage("stop");
    await Promise.all(workers.values());
    rmSync(root, { recursive: true, force: true });
  }
});
