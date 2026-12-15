import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { watchCoopView } from "../app/use-coop-view.ts";
import { parseView, readHuntView, refreshHuntView, subscribeView, viewDelta, type ViewUpdate } from "../lib/coop/views.ts";
import { summarizeHunt } from "../lib/hunt-statistics.ts";
import type { HuntAnalysis } from "../lib/hunt-analysis.ts";

const hunt = { environment: "dev", workbench: "A", view: "hunt" } as const;
const fleet = { environment: "dev", view: "fleet" } as const;
const sample = { schema: 1, run: `${"b".repeat(32)}:1`, seq: 1, ts_ms: 1000, elapsed_ms: 0, character_id: 42,
  map_id: 10, scene_generation: 7, phase: "fight", mode: "solo", exp: 0 } as const;
const report = { ...summarizeHunt([sample], 1000), id: "round" };
const analysis: HuntAnalysis = { role: "dev/A", skipped: 0, truncated: false, runs: [report], validForMs: 2000 };

class Browser extends EventEmitter {
  connected = false;
  connect() { this.connected = true; this.emit("connect"); }
  disconnect(reason = "transport close") { this.connected = false; this.emit("disconnect", reason); }
}

test("只接收环境级协调器或单角色分析，拒绝房间和额外作用域", () => {
  assert.deepEqual(parseView(hunt), hunt);
  assert.deepEqual(parseView(fleet), fleet);
  for (const value of [null, [], { ...hunt, environment: "test" }, { ...hunt, workbench: "../live/A" },
    { ...hunt, room: "bot:dev:B" }, { ...fleet, workbench: "A" }, { ...fleet, view: "hunt" }, { ...fleet, view: "admin" }]) {
    assert.equal(parseView(value), null);
  }
});

test("双端共享同一版脱敏投影，文件降级可读，取消后不再收到更新", async t => {
  const root = mkdtempSync(join(tmpdir(), "coop-views-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const folder = join(root, "private/workbenches/dev/A/bot");
  mkdirSync(folder, { recursive: true });
  writeFileSync(join(folder, "hunt.jsonl"), JSON.stringify(sample) + "\n");
  const a: ViewUpdate[] = [], b: ViewUpdate[] = [];
  let signal: () => void;
  const first = new Promise<void>(resolve => { signal = resolve; });
  const stopA = subscribeView(hunt, update => a.push(update), root);
  const stopB = subscribeView(hunt, update => { b.push(update); signal(); }, root);
  t.after(stopA);
  t.after(stopB);
  await first;
  assert.equal(a[0], b[0]);
  const snapshot = await readHuntView("dev", "A");
  assert.equal(snapshot.version, 1);
  assert.equal(snapshot.data.source, "file");
  assert.equal(snapshot.data.runs[0].characterId, 42);
  assert.doesNotMatch(JSON.stringify(a[0]), /bbbbbbbb|private\//);
  stopA();
  const second = new Promise<void>(resolve => { signal = resolve; });
  refreshHuntView("dev/A");
  await second;
  assert.equal(a.length, 1);
  assert.equal(b[1].version, 2);
  assert.ok(b[1].view === "hunt");
  assert.deepEqual(b[1].order, [snapshot.data.runs[0].id]);
  assert.deepEqual(b[1].data.runs, []);
  stopB();
  refreshHuntView("dev/A");
  assert.equal(b.length, 2);
});

test("首屏对齐后只接受同角色连续版本，保留历史、跳版回源、重连先同步，撤销后清空", async t => {
  t.mock.timers.enable({ apis: ["Date", "setTimeout"], now: 1000 });
  const socket = new Browser();
  let version = 1, requests = 0, subscriptions = 0;
  t.mock.method(globalThis, "fetch", async () => {
    requests++;
    return Response.json({ ok: true, version, generatedAt: Date.now(), serverAt: Date.now(), analysis });
  });
  const results: (HuntAnalysis | string)[] = [];
  socket.on("view.subscribe", identity => { assert.deepEqual(identity, hunt); subscriptions++; });
  const stop = watchCoopView(hunt, socket, result => {
    if (typeof result === "string" || "role" in result) results.push(result);
  });
  t.after(stop);
  socket.connect();
  assert.equal(subscriptions, 0);
  await setImmediate();
  assert.equal(subscriptions, 1);
  const initial = { ...hunt, version: 1, generatedAt: 1000, data: analysis };
  const newer = { ...analysis, runs: [{ ...report, id: "new" }, report] };
  const delta = viewDelta(initial, { ...initial, version: 2, data: newer });
  socket.emit("view.updated", { ...delta, workbench: "B" });
  socket.emit("view.updated", { ...delta, environment: "live" });
  assert.equal(results.length, 1);
  t.mock.timers.tick(1200);
  socket.emit("view.updated", delta);
  assert.deepEqual(results.at(-1), { ...newer, validForMs: 800 });
  socket.emit("view.updated", { ...delta, generatedAt: 2200 });
  t.mock.timers.tick(800);
  assert.deepEqual(results.at(-1), { ...newer, validForMs: 0 });
  t.mock.timers.tick(3000);
  assert.equal(requests, 1);
  version = 4;
  socket.emit("view.updated", { ...delta, version });
  await setImmediate();
  assert.equal(requests, 2);
  assert.deepEqual(results.at(-1), analysis);
  socket.disconnect();
  await setImmediate();
  assert.equal(requests, 3);
  socket.connect();
  assert.equal(subscriptions, 1);
  await setImmediate();
  assert.equal(requests, 4);
  assert.equal(subscriptions, 2);
  socket.disconnect("io server disconnect");
  socket.emit("view.updated", { ...delta, version: 5 });
  t.mock.timers.tick(15000);
  assert.match(String(results.at(-1)), /撤销/);
  assert.equal(requests, 4);
});

test("断流时稳定状态按原截止撤下，超时回源遇登录失效便停止", async t => {
  t.mock.timers.enable({ apis: ["Date", "setTimeout"], now: 100 });
  const socket = new Browser();
  let result: unknown;
  let requests = 0;
  t.mock.method(globalThis, "fetch", async () => ++requests === 1
    ? Response.json({ ok: true, generatedAt: 8000, serverAt: 8400, version: 1,
      fleet: { environment: "dev", service: "online", validForMs: 1500, groups: [], bots: [] } })
    : new Response(null, { status: 401 }));
  const stop = watchCoopView(fleet, socket, value => { result = value; });
  t.after(stop);
  socket.connect();
  await setImmediate();
  t.mock.timers.tick(1099);
  assert.equal(typeof result, "object");
  t.mock.timers.tick(1);
  assert.match(String(result), /过期/);
  t.mock.timers.tick(1900);
  await setImmediate();
  assert.match(String(result), /重新登录/);
  assert.equal(socket.connected, false);
  t.mock.timers.tick(30000);
  assert.equal(requests, 2);
});

test("重连时中止旧回源，旧进程迟到的高版本和收起后的推送不能覆盖新首屏", async t => {
  const socket = new Browser();
  let count = 0, subscriptions = 0, cancellations = 0;
  let finish!: (response: Response) => void;
  let pendingSignal: AbortSignal | null | undefined;
  const late = new Promise<Response>(resolve => { finish = resolve; });
  const response = (version: number) => Response.json({ ok: true, version, serverAt: 1000, generatedAt: 1000, analysis });
  t.mock.method(globalThis, "fetch", async (_url: string, options: RequestInit) => {
    if (++count !== 2) return response(count === 1 ? 23 : 0);
    pendingSignal = options.signal;
    return late;
  });
  socket.on("view.subscribe", () => subscriptions++);
  socket.on("view.unsubscribe", () => cancellations++);
  let renders = 0;
  const stop = watchCoopView(hunt, socket, () => renders++);
  t.after(stop);
  socket.connect();
  await setImmediate();
  socket.disconnect();
  socket.connect();
  await setImmediate();
  assert.equal(pendingSignal?.aborted, true);
  assert.equal(subscriptions, 2);
  finish(response(24));
  await setImmediate();
  assert.equal(renders, 2);
  socket.emit("view.updated", { ...hunt, version: 1, generatedAt: 1100, data: analysis });
  assert.equal(renders, 3);
  stop();
  assert.equal(cancellations, 1);
  socket.emit("view.updated", { ...hunt, version: 2, generatedAt: 1200, data: analysis });
  assert.equal(renders, 3);
});
