import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
import { createAnalytics, readHuntSnapshot, readRollingStats, readTelemetry, readTelemetryWindow } from "../lib/coop/analytics/index.ts";
import { advance, hour, sumMetric, type Progress } from "../lib/coop/analytics/intervals.ts";
import type { CoopMessage } from "../lib/coop/protocol.ts";
import { CoopStore, StoreError } from "../lib/coop/store.ts";
import type { HuntSample } from "../lib/hunt-analysis.ts";
import { isHuntSample, readHuntAnalysis } from "../lib/hunt-log.ts";
import { summarizeHunt } from "../lib/hunt-statistics.ts";

const empty: Progress = { ranges: [], until: 0, missing: false };
const epoch = 1_800_000_000_000;
function point(seq: number, start = epoch): HuntSample {
  return { schema: 1, run: "b".repeat(32) + ":1", seq, ts_ms: start + (seq - 1) * 1000, elapsed_ms: (seq - 1) * 1000,
    character_id: 7, map_id: 42, scene_generation: 3, level: 35, exp: 10 + seq * 2, weapon: 10, job: 320,
    phase: seq % 2 ? "fight" : "wait", mode: "solo", reward_exp: seq * 3, reward_seq: seq, mesos: 100 - seq % 80,
    terrain_version: "t1-123456ab", platform: 2, x: 10, y: 20, mobs: [[2, 12345, 3]] };
}
function message(name: string, samples: HuntSample[]): CoopMessage<"telemetry.samples"> {
  return { v: 1, messageId: `test-${samples[0].seq}`, sequence: samples[0].seq, context: {}, observedAt: Date.now(),
    source: { environment: "dev", workbench: name, runId: "outer", characterId: 7, instanceId: "i", sessionId: "b".repeat(32) },
    payload: { samples } };
}
function fixture(t: TestContext) {
  const root = mkdtempSync(join(tmpdir(), "analytics-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const bot = join(root, "private/workbenches/dev/a/bot");
  mkdirSync(bot, { recursive: true });
  return { root, bot };
}

test("热力可跨一个发布间隔，不能延长实时状态或让补传触发换区", async () => {
  const sample = point(6);
  sample.heat = { from_ms: 0, to_ms: 5000, other_players: "none", party_relation: "unknown", exp_sharing: "unknown", cells: [] };
  const id = `${sample.ts_ms}-0`;
  async function window(age: number, current: boolean) {
    const store = { eval: async () => ["", id, 1, [id, JSON.stringify(sample), current ? "1" : "0"]] };
    return readTelemetryWindow(store, "dev", "a", sample.ts_ms + age);
  }
  const result = await window(6000, true);
  assert.equal(result.live.size, 0);
  assert.equal(result.heatLive.size, 1);
  assert.equal((await window(10_001, true)).heatLive.size, 0);
  assert.equal((await window(100, false)).heatLive.size, 0);
});

test("乱序补点替换缺口；游标和有效分母不受重复、跨级、时钟倒退或未知指标污染", () => {
  const points = Array.from({ length: 66 }, (_, i) => point(i + 1));
  points[1].ts_ms = epoch - 1;
  points[2].level = 34;
  delete points[3].reward_exp;
  points[4].gap = true;
  points[7].exp = points[6].exp;
  const first = advance("a", [points[0], ...points.slice(2, 10)], empty, [], epoch);
  assert.equal(first.cursor, 1);
  assert.deepEqual(first.progress.ranges, [[1, 1], [3, 10]]);
  const second = advance("a", [points[1], points[1], ...points.slice(8)], first.progress, points.slice(0, 10), epoch);
  assert.equal(second.cursor, 66);
  const duplicate = advance("a", points, second.progress, [], epoch);
  assert.deepEqual(duplicate.buckets, []);
  assert.deepEqual(duplicate.samples, []);
  const offline = summarizeHunt(points, epoch);
  for (const width of [10000, 60000, 3600000]) {
    const buckets = [...first.buckets, ...second.buckets].filter(b => b.key.includes(`:${width}:`));
    for (const field of ["exp", "rewardExp", "rewards", "mesos", "ammo"] as const) {
      assert.deepEqual(sumMetric(buckets, field), offline[field]);
    }
    assert.equal(buckets.reduce((n, b) => n + (b.totals.fight ?? 0), 0), offline.phases.fight);
  }
});

test("事件时间固定到期；地形不兼容不合并，过期区间不能复活", () => {
  const [a, b] = [point(1), point(2)];
  const at = epoch + 2 * hour + 10_000;
  const result = advance("a", [a, b], empty, [], at);
  assert.deepEqual(result.buckets.map(b => b.until), [epoch + 60_000 + 48 * hour, epoch + 721 * hour]);
  assert.equal(sumMetric(result.buckets, "exp").perMinute, null);
  assert.deepEqual(advance("a", [a, b], empty, [], epoch + 721 * hour).buckets, []);
  b.terrain_version = "t1-11111111";
  assert.equal(sumMetric(advance("a", [a, b], empty, [], epoch).buckets, "exp").value, null);
  assert.equal(summarizeHunt([a, b], epoch).coveredMs, 0);
  assert.equal(isHuntSample({ ...b, participant_count: 3 }), false);
  assert.equal(isHuntSample({ ...b, wall_precision_ms: 1000 }), true);
  assert.equal(isHuntSample({ ...b, wall_precision_ms: 1 }), false);
  assert.equal(isHuntSample({ ...b, mode: "coordinated", party_id: 1, scope: "x", participant_count: 3 }), true);
  assert.equal(isHuntSample({ ...b, edges: [[1, 256]], policy: "free", zone: "5:-999:1" }), true);
  for (const extra of [{ edges: [[0, 1]] }, { edges: new Array(513).fill([1, 2]) }, { zone: "bad" }, { policy: ["free"] }]) {
    assert.equal(isHuntSample({ ...b, ...extra }), false);
  }
});

test("两代文件与网络重叠只算一次；错角色分轮，损坏行和底层故障明确标出", async t => {
  const { root, bot } = fixture(t);
  const rows = [1, 2, 3, 4].map(n => point(n));
  const lines = (samples: HuntSample[]) => samples.map(p => JSON.stringify(p) + "\n").join("");
  writeFileSync(join(bot, "hunt.1.jsonl"), lines(rows.slice(0, 2)) + "{bad\n");
  writeFileSync(join(bot, "hunt.jsonl"), lines(rows.slice(2)) + "{");
  const offline = await readHuntAnalysis(root, "dev", "a", epoch + 4000);
  const merged = await readHuntAnalysis(root, "dev", "a", epoch + 4000,
    { samples: [...rows, { ...rows[0], character_id: 9 }], live: new Set() });
  assert.deepEqual(merged.runs[0], { ...offline.runs[0], status: "stale" });
  assert.equal(merged.runs[1].characterId, 9);
  assert.equal(merged.skipped, 2);
  assert.equal(merged.validForMs, 0);
  assert.doesNotMatch(JSON.stringify(merged), /bbbbbbbb|private\//);
  const analytics = createAnalytics({ eval: async () => { throw new StoreError("full"); } }, root);
  t.after(analytics.close);
  await assert.rejects(analytics.ingest(message("a", rows)), StoreError);
  const fallback = await readHuntSnapshot(root, "dev", "a");
  assert.equal(fallback.source, "file");
  assert.equal(fallback.gap, true);
  assert.deepEqual(fallback.runs[0].exp, offline.runs[0].exp);
});

// Opt-in: only use a disposable, private socket, never a configured Web store.
const isolated = process.env.BEIDOU_TEST_ANALYTICS_SOCKET;
function storage(t: TestContext) {
  const old = process.env.BEIDOU_REDIS_SOCKET;
  process.env.BEIDOU_REDIS_SOCKET = isolated;
  const store = new CoopStore();
  t.after(() => {
    store.close();
    if (old === undefined) delete process.env.BEIDOU_REDIS_SOCKET;
    else process.env.BEIDOU_REDIS_SOCKET = old;
  });
  return store;
}

test("隔离 Redis：提交后丢 ACK、进程重启、迟到、历史补传、跨区和到期", { skip: !isolated }, async t => {
  const store = storage(t);
  const { root } = fixture(t);
  const start = Date.now() - 60_000;
  const name = `r${start}`;
  const points = Array.from({ length: 61 }, (_, i) => point(i + 1, start));
  const first = createAnalytics(store, root);
  const initial = message(name, [points[0], ...points.slice(2)]);
  assert.equal((await first.ingest(initial)).cursor, 1);
  const key = `${points[0].run}:7:42:3`;
  assert.deepEqual(await first.cursors(initial.source), { [key]: 1 });
  assert.deepEqual(await first.cursors({ ...initial.source, characterId: undefined }), {});
  assert.deepEqual(await first.cursors({ ...initial.source, characterId: 8 }), {});
  assert.deepEqual(await first.cursors({ ...initial.source, environment: "live" }), {});
  assert.equal((await readRollingStats(store, "dev", name, points[0], 10000, 7)).gap, true);
  first.close();
  store.close();
  const again = createAnalytics(store, root);
  t.after(again.close);
  const notifications: string[] = [];
  const unsubscribe = again.subscribe(role => notifications.push(role));
  assert.equal((await again.ingest(initial)).cursor, 1);
  assert.deepEqual(await again.ingest(message(name, [points[1]])), { ok: true, cursor: 61, committed: [2] });
  assert.deepEqual(await again.cursors(initial.source), { [key]: 61 });
  unsubscribe();
  await again.ingest({ ...initial, source: { ...initial.source, runId: "another" } });
  assert.deepEqual(notifications, [`dev/${name}`]);
  assert.deepEqual(await readTelemetry(store, "dev", name), points);
  assert.deepEqual(await readTelemetry(store, "live", name), []);
  const analysis = await readHuntSnapshot(root, "dev", name);
  assert.equal(analysis.source, "redis");
  assert.equal(analysis.gap, false);
  assert.deepEqual(analysis.runs[0].exp, { coveredMs: 60000, value: 120, perMinute: 120 });
  for (const width of [10000, 60000, 3600000] as const) {
    const stats = await readRollingStats(store, "dev", name, points[0], width, 7, start + 60000);
    assert.equal(stats.gap, false);
    assert.deepEqual(stats.metrics.exp, analysis.runs[0].exp);
    assert.deepEqual(stats.metrics.rewardExp, analysis.runs[0].rewardExp);
    assert.deepEqual(stats.metrics.ammo, analysis.runs[0].ammo);
    assert.equal(stats.totals.wait, analysis.runs[0].phases.wait);
  }
  const expected = advance(name, points, empty, [], Date.now()).buckets;
  for (const b of expected) {
    const stored = await store.eval("dev", "return {redis.call('PEXPIRETIME',KEYS[1]),redis.call('HGET',KEYS[1],'exp')}", [b.key], []);
    assert.deepEqual(stored, [b.until, String(b.totals.exp)]);
  }
  const old = message(`${name}-old`, points);
  old.source = { environment: "dev", workbench: `${name}-old`, runId: "old" };
  await again.ingest(old);
  assert.equal((await again.snapshot("dev", `${name}-old`)).validForMs, 0);
  for (let i = 1; i <= 14; i++) {
    await again.ingest(message(name, [{ ...point(1, start + i * 1000), map_id: 100 + i }]));
  }
  const watermarks = await again.cursors(initial.source);
  assert.equal(Object.keys(watermarks).length, 12);
  assert.equal(watermarks[key], 61);
  assert.equal(watermarks[`${points[0].run}:7:103:3`], undefined);
  assert.equal(watermarks[`${points[0].run}:7:104:3`], 1);
  assert.deepEqual(await readTelemetry(store, "dev", name, Date.now() + 2 * hour), []);
});

test("隔离 Redis：冷读共享同一截止，分页中到来的补传只进下次增量，空库不沿用缓存", { skip: !isolated }, async t => {
  const store = storage(t);
  const { root } = fixture(t);
  const analytics = createAnalytics(store, root);
  t.after(analytics.close);
  const start = Date.now() - 300_000;
  const name = `cold${start}`;
  for (let i = 0; i < 3; i++) {
    await analytics.ingest(message(name, Array.from({ length: 64 }, (_, j) => point(64 * i + j + 1, start))));
  }
  let calls = 0, restart = false;
  const reader: Pick<CoopStore, "eval"> = {
    async eval(env, script, keys, args) {
      const result = await store.eval(env, script, restart ? [`telemetry:empty${start}:samples`] : keys, args);
      if (++calls === 1) await analytics.ingest(message(name, [point(193, start)]));
      return result;
    },
  };
  const read = () => readTelemetry(reader, "dev", name);
  const [left, right] = await Promise.all([read(), read()]);
  assert.equal(calls, 2);
  assert.equal(left.length, 192);
  assert.deepEqual(left, right);
  assert.equal((await read()).length, 193);
  assert.equal(calls, 3);
  assert.equal((await read()).length, 193);
  assert.equal(calls, 4);
  restart = true;
  assert.deepEqual(await read(), []);
});

test("隔离压测：20 路 1 Hz、两小时集中补传、容量淘汰与游标", { skip: !isolated || !process.env.BEIDOU_ANALYTICS_LOAD }, async t => {
  const store = storage(t);
  const { root } = fixture(t);
  const analytics = createAnalytics(store, root);
  t.after(analytics.close);
  const start = Date.now() - 7_190_000;
  const roles = Array.from({ length: 20 }, (_, i) => `load${start}-${i}`);
  let gaps = 0;
  for (let seq = 1; seq <= 7190;) {
    const size = Math.min(seq <= 120 ? 1 : 64, 7191 - seq);
    const batch = Array.from({ length: size }, (_, i) => point(seq + i, start));
    await Promise.all(roles.map(async role => {
      const ack = await analytics.ingest(message(role, batch));
      if (ack.cursor !== seq + size - 1) gaps++;
    }));
    seq += size;
  }
  assert.equal(gaps, 0);
  const cold = Date.now();
  const reports = await Promise.all(roles.map(name => analytics.snapshot("dev", name)));
  assert.ok(reports.every(report => report.runs[0].samples === 7190 && !report.gap));
  const warm = Date.now();
  await Promise.all(roles.map(name => readTelemetry(store, "dev", name)));
  const viewed = Date.now();
  await Promise.all(roles.map(name => analytics.snapshot("dev", name)));
  t.diagnostic(`20 roles: cold snapshot ${warm - cold}ms; warm windows ${viewed - warm}ms; warm snapshot ${Date.now() - viewed}ms`);
  const name = roles[0];
  for (let seq = 7191; seq <= 10001; seq += 64) {
    const batch = Array.from({ length: Math.min(64, 10002 - seq) }, (_, i) => ({ ...point(seq + i), ts_ms: Date.now() }));
    assert.equal((await analytics.ingest(message(name, batch))).cursor, batch.at(-1)!.seq);
  }
  const samples = await readTelemetry(store, "dev", name);
  assert.equal(samples.length, 10000);
  assert.equal(samples[0].seq, 2);
  assert.equal((await analytics.ingest(message(name, [point(1, start)]))).cursor, 10001);
  t.diagnostic(`20 × 7190 + 2811 points; cursor gaps=${gaps}; Node maxRSS=${process.resourceUsage().maxRSS} KiB`);
});
