import assert from "node:assert/strict";
import test from "node:test";
import type { HuntSample } from "../lib/hunt-analysis.ts";
import { sessionMember, summarizeSession, type SessionRound, type SessionSelection } from "../lib/hunt-session.ts";

const base = 1_800_000_000_000;
function samples(id: string, seconds: number, start = 0, step = 1000) {
  return Array.from({ length: seconds + 1 }, (_, i): HuntSample => {
    const at_ms = base + start + i * step;
    return { schema: 1, run: id, seq: i + 1, ts_ms: at_ms, elapsed_ms: i * step,
      character_id: 1, scene_generation: 1, map_id: 10, mode: "solo", phase: i < 2 ? "travel" : "fight",
      level: 10, exp: i * 10, hp: 1000 - i * 2, max_hp: 1000, mp: 1000 - i * 3, max_mp: 1000,
      potions: 2000 - i, combat_task: id, attacks: i, mesos: 5 * i, ammo: 2000 - i, reward_seq: i, reward_exp: 20 * i,
      x: i, y: 0, platform: i < 3 ? 1 : 2, mobs: [[1, 100, i + 1]],
      combat: { at_ms, last_seq: i, after_seq: Math.max(i - 1, 0),
        events: i ? [[i, at_ms - 250, 12, i * 10, 1, 0, 1, 0]] : [] } };
  });
}

function round(points: HuntSample[]): SessionRound {
  const id = points[0].run;
  return { option: { id, startMs: points[0].ts_ms, lastMs: points.at(-1)!.ts_ms, mapId: 10, status: "ended" },
    members: [sessionMember("dev/A", id, points)] };
}

function inspect(rounds: SessionRound[], query: SessionSelection = {}) {
  return summarizeSession(rounds, undefined, ["dev/A"], 1, base, query)!;
}

test("任意毫秒选区：出手按事件时刻，收益、消耗、转移仅算完整相邻点，前一等长同口径", () => {
  const { summary, timeline } = inspect([round(samples("one", 10))],
    { from: base + 4500, to: base + 8750, compare: "before" });
  const report = summary.members[0].report!;
  assert.equal(summary.coveredMs, 4250);
  assert.equal(summary.damage, 350);
  assert.equal(report.combat?.attempts, 5);
  assert.equal(report.combat?.skills[0].dph, 70);
  assert.deepEqual(report.exp, { value: 30, coveredMs: 3000, perMinute: null });
  assert.deepEqual([report.hp, report.mp, report.potions, report.ammo, report.attacks, report.mesos, report.rewards,
    report.rewardExp].map(m => m.value), [6, 9, 3, 3, 3, 15, 3, 60]);
  assert.deepEqual(report.track.map(p => p.x), [5, 6, 7, 8]);
  assert.deepEqual(report.transfers, []);
  assert.equal(report.phases.fight, 3000);
  assert.equal(report.monsters[0].avgVisible, 7.5);
  assert.equal(timeline.baseline?.damage, 100);
  assert.equal(timeline.baseline?.aggregate?.transfers[0].count, 1);
  assert.equal(timeline.bins?.[0].potionsPerMinute, 60);
  assert.equal(timeline.bins?.[0].ammoPerMinute, 60);
  assert.equal(timeline.bins?.[0].dps, summary.dps);
  const short = inspect([round(samples("one", 3))], { from: base + 1749, to: base + 1750 });
  assert.equal(short.summary.damage, 20);
  assert.equal(short.summary.aggregate?.exp.value, null);
  assert.equal(short.summary.aggregate?.samples, 0);
});

test("弹药趋势独立累计库存下降，补入不冲减，缺样不补差，成员按各自覆盖折算后合计", () => {
  const a = samples("a", 15), b = samples("b", 15);
  const inventory = [100, 96, 120, 118, undefined, 50, 50, 50, 50, 50, 50];
  a.forEach((point, i) => { point.ammo = inventory[i]; });
  b.forEach((point, i) => { point.ammo = i <= 5 ? 100 - i : undefined; });
  const team = round(a);
  team.members.push(sessionMember("dev/B", "b", b));
  const { summary, timeline } = summarizeSession([team], undefined, ["dev/A", "dev/B"], 2, base, {})!;
  assert.deepEqual(summary.members[0].report?.ammo, { value: 6, coveredMs: 8000, perMinute: null });
  assert.deepEqual(timeline.overview[0].members.map(m => m.ammoPerMinute), [120, 60]);
  assert.deepEqual(timeline.overview.map(bin => bin.ammoPerMinute), [180, 0, null]);
  assert.equal(timeline.segments[0].ammoPerMinute, 105);
  assert.equal(timeline.overview[2].potionsPerMinute, 120);
});

test("重叠时间不重复，跨任务不补差，暂停导致的短缺口在趋势中留白", () => {
  const a = samples("first", 6), b = samples("second", 5, 4000);
  a[2].phase = "paused";
  const { summary, timeline } = inspect([round(a), round(b)]);
  assert.equal(summary.coveredMs, 7000);
  assert.equal(summary.damage, 10 + 40 + 50 + 60 + 30 + 40 + 50);
  assert.equal(summary.aggregate?.combat.attempts, 7);
  assert.equal(summary.aggregate?.exp.value, 70);
  assert.equal(summary.aggregate?.hp.value, 14);
  assert.equal(summary.aggregate?.potions.value, 7);
  assert.equal(summary.aggregate?.transfers.length, 1);
  assert.deepEqual(timeline.overview.map(b => [b.startMs - base, b.lastMs - base, b.expPerMinute]),
    [[0, 1000, 600], [1000, 3000, null], [3000, 8000, 600], [8000, 9000, 600]]);
  assert.equal(timeline.overview[1].members[0].dps, null);
  assert.equal(timeline.overview[1].ammoPerMinute, null);
});

test("跨桶差分按结束点只计一次；极长或碎片化记录限制桶数", () => {
  const points = samples("offset", 8, 0, 1500);
  points.forEach((point, i) => { point.exp = i < 4 ? 0 : 90; });
  const { timeline } = inspect([round(points)]);
  assert.deepEqual(timeline.overview.map(b => b.expPerMinute), [0, 1200, 0]);
  const long = samples("long", 1800);
  const recent = inspect([round(long)], { minutes: 15, compare: "before" });
  assert.equal(recent.timeline.overview.length, 180);
  assert.equal(recent.timeline.bins?.length, 180);
  assert.equal(recent.timeline.baseline?.coveredMs, 900000);
  long.forEach((p, i) => { if (i % 4 === 2) p.gap = true; });
  const fragmented = inspect([round(long)]);
  assert.ok(fragmented.timeline.overview.length <= 180);
  assert.ok(fragmented.timeline.overview.every(b => b.dps === null));
  assert.equal(fragmented.summary.coveredMs, 1350000);
});

test("后轮可填补前轮内部空档，重叠部分保留前轮事件并按时间归位", () => {
  const a = samples("first", 8), b = samples("second", 4, 2000);
  a[3].phase = a[4].phase = "paused";
  const { summary, timeline } = inspect([round(a), round(b)]);
  assert.equal(summary.coveredMs, 8000);
  assert.equal(summary.damage, 10 + 20 + 10 + 20 + 30 + 60 + 70 + 80);
  assert.equal(summary.aggregate?.combat.attempts, 8);
  assert.equal(summary.aggregate?.exp.value, 80);
  assert.deepEqual(timeline.overview.map(bin => bin.dps), [18, 70]);
  assert.deepEqual(summary.members[0].report?.track.map(p => p.x), [0, 1, 2, 0, 1, 2, 3, 5, 6, 7, 8]);
});

test("实测全 MISS 与仅未判定成员合计为已知零，摘要和速率桶都不分配贡献", () => {
  const a = samples("a", 1), b = samples("b", 1);
  a[1].combat!.events = [[1, base + 500, 0, 0, 0, 1, 1, 0]];
  b[1].combat!.events = [[1, base + 500, -1, 0, 0, 0, -1, 0]];
  const one = round(a);
  one.members.push(sessionMember("dev/B", "b", b));
  const { summary, timeline } = summarizeSession([one], undefined, ["dev/A", "dev/B"], 2, base, {})!;
  assert.equal(summary.damage, 0);
  assert.equal(summary.dps, 0);
  assert.equal(summary.aggregate?.combat.dps, 0);
  assert.equal(summary.complete, false);
  assert.match(summary.reason!, /未判定/);
  assert.deepEqual(summary.members.map(m => m.share), [null, null]);
  assert.equal(timeline.overview[0].dps, 0);
  assert.deepEqual(timeline.overview[0].members.map(m => m.dps), [0, null]);
});

test("桶与选区交界的同毫秒事件按基线分配，前一等长对照保留空档范围", () => {
  const points = samples("boundary", 10);
  points[5].combat!.events[0][1] = base + 5000;
  points[6].combat!.events[0][1] = base + 5000;
  const { timeline } = inspect([round(points)]);
  assert.deepEqual(timeline.overview.map(bin => bin.dps), [30, 80]);
  points[1].phase = "paused";
  const { summary, timeline: selected } = inspect([round(points)], { from: base + 5000, to: base + 10000, compare: "before" });
  assert.equal(summary.damage, 400);
  assert.equal(selected.baseline?.startMs, base);
  assert.equal(selected.baseline?.lastMs, base + 5000);
  assert.equal(selected.baseline?.coveredMs, 3000);
  assert.equal(selected.baseline?.damage, 120);
});

test("缺样角色不补零，跨段不分摊伤害；各项按独立有效值与时长合计", () => {
  const a = samples("one", 60), b = samples("two", 60);
  for (const [i, p] of b.entries()) {
    p.exp = undefined;
    if (i < 10) p.potions = undefined;
    p.mp = Number.NaN;
  }
  const first = round(a);
  first.members.push(sessionMember("dev/B", "two", b));
  const roles = ["dev/A", "dev/B"];
  const { summary, timeline } = summarizeSession([first], undefined, roles, 2, base, {})!;
  assert.deepEqual(summary.aggregate?.exp, { value: 600, perMinute: 600, coveredMs: 60000 });
  assert.deepEqual(summary.aggregate?.potions, { value: 110, perMinute: 60, coveredMs: 50000 });
  assert.deepEqual(summary.aggregate?.mp, { value: 180, perMinute: 180, coveredMs: 60000 });
  assert.equal(summary.aggregate?.modes.solo.exp.coveredMs, 60000);
  assert.equal(summary.aggregate?.trend.at(-1)?.exp, 600);
  assert.equal(timeline.overview[0].members[1].expPerMinute, null);
  assert.equal(timeline.overview[0].expPerMinute, 600);
  const second = round(samples("three", 10, 62000));
  const partial = summarizeSession([first, second], undefined, roles, 2, base, {})!;
  assert.equal(partial.summary.coveredMs, 70000);
  assert.equal(partial.summary.observed, 2);
  assert.equal(partial.summary.complete, false);
  assert.deepEqual(partial.summary.members.map(m => m.share), [null, null]);
  assert.equal(partial.timeline.overview.at(-1)?.members[1].dps, null);
});
