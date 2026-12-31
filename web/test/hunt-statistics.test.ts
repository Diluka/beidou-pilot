import assert from "node:assert/strict";
import test from "node:test";
import type { HuntSample } from "../lib/hunt-analysis.ts";
import { summarizeHunt } from "../lib/hunt-statistics.ts";

const start = 1_750_000_000_000;
function sample(seq: number, fields: Partial<HuntSample> = {}): HuntSample {
  const elapsed_ms = (seq - 1) * 1000;
  return {
    schema: 1, run: "session:7", seq, elapsed_ms, ts_ms: start + elapsed_ms,
    character_id: 7, map_id: 42, scene_generation: 1, ...fields,
  };
}

const missing = { value: null, coveredMs: 0, perMinute: null };

test("从日志中段起算，重复序号和结束标记不增加样本、时长或收益", () => {
  const a = sample(8, { level: 8, exp: 100, mode: "solo", phase: "travel" });
  const b = sample(9, { level: 8, exp: 130, mode: "solo", phase: "fight" });
  const end = sample(10, { end_reason: "cancelled" });
  const r = summarizeHunt([a, b, a, b, end], end.ts_ms);
  assert.equal(r.id, a.run);
  assert.equal(r.status, "ended");
  assert.equal(r.endReason, "cancelled");
  assert.equal(r.partial, true);
  assert.equal(r.samples, 2);
  assert.equal(r.startMs, a.ts_ms);
  assert.equal(r.lastMs, end.ts_ms);
  assert.equal(r.lastPhase, "fight");
  assert.equal(r.lastMode, "solo");
  assert.equal(r.level, 8);
  assert.equal(r.durationMs, 1000);
  assert.equal(r.gaps, 0);
  assert.equal(r.phases.travel, 1000);
  assert.deepEqual(r.exp, { value: 30, coveredMs: 1000, perMinute: null });
  assert.deepEqual(r.trend, [{ elapsedMs: 7000, exp: 0 }, { elapsedMs: 8000, exp: 30 }]);
  assert.equal(summarizeHunt([end], end.ts_ms).samples, 0);
});

test("无终止标记仅按末点判新鲜，单点不能推定收益为零", () => {
  const points = [sample(1, { level: 1, exp: 0 })];
  const r = summarizeHunt(points, start + 5000);
  assert.equal(r.status, "recent");
  assert.equal(r.partial, false);
  assert.deepEqual(r.exp, missing);
  assert.deepEqual(r.ammo, missing);
  assert.equal(summarizeHunt(points, start + 5001).status, "stale");
  assert.equal(summarizeHunt(points, start - 1).status, "stale");
});

test("按指标覆盖时长折算每分钟，零增量也算有效，库存补充不抵消下降", () => {
  const points = Array.from({ length: 121 }, (_, i) => sample(i + 1, {
    mode: "solo", level: 10, exp: 2 * i, mesos: i <= 60 ? 100 - i : undefined,
    reward_seq: i < 60 ? 0 : undefined, reward_exp: 0, ammo: 100 - i % 2, potions: 2,
    attacks: i, combat_task: "fight-1",
  }));
  const r = summarizeHunt(points, start + 120_000);
  assert.deepEqual(r.exp, { value: 240, coveredMs: 120_000, perMinute: 120 });
  assert.deepEqual(r.modes.solo.exp, r.exp);
  assert.deepEqual(r.mesos, { value: -60, coveredMs: 60_000, perMinute: -60 });
  assert.deepEqual(r.rewards, { value: 0, coveredMs: 59_000, perMinute: null });
  assert.deepEqual(r.rewardExp, { value: 0, coveredMs: 120_000, perMinute: 0 });
  assert.deepEqual(r.ammo, { value: 60, coveredMs: 120_000, perMinute: 30 });
  assert.deepEqual(r.potions, { value: 0, coveredMs: 120_000, perMinute: 0 });
  assert.deepEqual(r.attacks, { value: 120, coveredMs: 120_000, perMinute: 60 });
});

test("升级、未知等级、计数回退和任务切换只影响相应指标", () => {
  const r = summarizeHunt([
    sample(1, { level: 10, exp: 95, attacks: 6, combat_task: "a", reward_seq: 6, reward_exp: 100 }),
    sample(2, { level: 11, exp: 5, attacks: 7, combat_task: "a", reward_seq: 8, reward_exp: 140 }),
    sample(3, { level: 11, exp: 2, attacks: 9, combat_task: "b", reward_seq: 1, reward_exp: 20 }),
    sample(4, { level: 11, exp: 9, attacks: 0, combat_task: "b", reward_exp: 30 }),
    sample(5, { exp: 40, attacks: 8 }),
    sample(6, { exp: 60, attacks: 10 }),
  ], start + 5000);
  assert.equal(r.coveredMs, 5000);
  assert.deepEqual(r.exp, { value: 7, coveredMs: 1000, perMinute: null });
  assert.deepEqual(r.attacks, { value: 1, coveredMs: 1000, perMinute: null });
  assert.deepEqual(r.rewards, { value: 2, coveredMs: 1000, perMinute: null });
  assert.deepEqual(r.rewardExp, { value: 50, coveredMs: 2000, perMinute: null });
  assert.deepEqual(r.trend.map(p => p.exp), [0, null, null, 7, null, null]);
});

test("HP/MP 只计上限不变的相邻下降，恢复、回药与上限变化不冒充消耗", () => {
  const r = summarizeHunt([
    sample(1, { hp: 100, mp: 50, max_hp: 200, max_mp: 100 }),
    sample(2, { hp: 80, mp: 60, max_hp: 200, max_mp: 100 }),
    sample(3, { hp: 120, mp: 40, max_hp: 200, max_mp: 100 }),
    sample(4, { hp: 50, mp: 40, max_hp: 250, max_mp: 100 }),
    sample(5, { hp: 30, mp: 30, max_hp: 250, max_mp: 100 }),
  ], start + 4000);
  assert.deepEqual(r.hp, { value: 40, coveredMs: 3000, perMinute: null });
  assert.deepEqual(r.mp, { value: 30, coveredMs: 4000, perMinute: null });
  const unknown = summarizeHunt([
    sample(1, { hp: 100, mp: 40 }),
    sample(2, { hp: 80, mp: 30 }),
  ], start + 1000);
  assert.deepEqual(unknown.hp, missing);
  assert.deepEqual(unknown.mp, missing);
  const partial = summarizeHunt([
    sample(1, { hp: 100, mp: 40, max_hp: 200, max_mp: 100 }),
    sample(2, { hp: 80, max_hp: 200, max_mp: 100 }),
    sample(3, { hp: 60, mp: 30, max_hp: 200, max_mp: 100 }),
  ], start + 2000);
  assert.deepEqual(partial.hp, { value: 40, coveredMs: 2000, perMinute: null });
  assert.deepEqual(partial.mp, missing);
});

test("原始毫秒分配上一阶段；换队模式切断，按模式汇总", () => {
  const rows: Partial<HuntSample>[] = [
    { phase: "fight", elapsed_ms: 0, ts_ms: start },
    { phase: "travel", elapsed_ms: 800, ts_ms: start, rope: true },
    { phase: "wait", elapsed_ms: 3300 },
    { phase: "paused", elapsed_ms: 4500 },
    { elapsed_ms: 5800 }, { elapsed_ms: 7000 },
    { mode: "party", elapsed_ms: 8000 }, { mode: "party", elapsed_ms: 9000 },
  ];
  const points = rows.map((row, i) => sample(i + 1, { level: 3, exp: i, mode: "solo", ...row }));
  const r = summarizeHunt(points, start + 9000);
  assert.deepEqual(r.phases, { fight: 800, travel: 2500, wait: 1200, paused: 1300, unknown: 2200 });
  assert.equal(r.ropeMs, 2500);
  assert.equal(r.modes.solo.durationMs, 7000);
  assert.equal(r.modes.solo.exp.value, 5);
  assert.equal(r.modes.party.durationMs, 1000);
  assert.equal(r.modes.party.exp.value, 1);
  assert.equal(r.durationMs, 9000);
  assert.equal(r.coveredMs, 8000);
  assert.equal(r.gapMs, 1000);
});

test("无效区间断开轨迹、转移和收益，恢复后不补差额", () => {
  const before = sample(2, { x: 1, y: 1, platform: 1, exp: 1, level: 1 });
  const breaks: Partial<HuntSample>[] = [
    { seq: 4 }, { gap: true }, { elapsed_ms: 3501 }, { elapsed_ms: 1000 }, { elapsed_ms: 900 },
    { ts_ms: start }, { party_id: 3 }, { party_generation: 2 }, { scope: "a" },
    { mode: "coordinated" }, { job: 0 }, { weapon: 123 },
  ];
  for (const change of breaks) {
    const after = { ...before, seq: 3, elapsed_ms: 2000, ts_ms: start + 2000, exp: 50, platform: 2, ...change };
    const next = { ...after, seq: after.seq + 1, elapsed_ms: after.elapsed_ms + 1000, gap: false, exp: 55 };
    const r = summarizeHunt([before, after, next], next.ts_ms);
    assert.equal(r.gaps, 1);
    assert.equal(r.gapMs, Math.max(0, after.elapsed_ms - 1000));
    assert.equal(r.coveredMs, 1000);
    assert.equal(r.exp.value, 5);
    assert.deepEqual(r.transfers, []);
    assert.deepEqual(r.track.map(p => p.breakBefore), [true, true, false]);
  }
});

test("驻留要求相邻同台，转移含离地时间，不跨缺口或定位缺失", () => {
  const points = [1, 1, undefined, 2, 1, 2, undefined, 3, undefined, 4].map((platform, i) =>
    sample(i + 1, { x: i === 8 ? undefined : i, y: 0, platform, gap: i === 7, level: 2, exp: 10 * i }));
  const r = summarizeHunt(points, start + 9000);
  assert.deepEqual(r.transfers, [
    { from: 1, to: 2, count: 2, elapsedMs: 3000 }, { from: 2, to: 1, count: 1, elapsedMs: 1000 },
  ]);
  assert.equal(r.platforms[0].dwellMs, 1000);
  assert.equal(r.platforms[0].avgVisible, null);
  assert.equal(r.platforms[0].exp.value, 10);
  assert.deepEqual(r.platforms[1].exp, missing);
  assert.equal(r.track.at(-1)?.breakBefore, true);
});

test("完整怪物快照按模板跨台合计，空快照计入均值，静态刷点不充当可见数", () => {
  const r = summarizeHunt([
    sample(1, { mobs: [[1, 10, 2], [2, 10, 3], [0, 10, 1], [1, 11, 2]] }),
    sample(2, { platforms: [[1, -1, 3, 1, 7], [3, 20, 40, 5, 4]] }),
    sample(3, { mobs: [] }),
  ], start + 2000);
  assert.equal(r.mobSamples, 2);
  assert.deepEqual(r.monsters, [{ templateId: 10, avgVisible: 3, peak: 6 }, { templateId: 11, avgVisible: 1, peak: 2 }]);
  assert.deepEqual(r.platforms.map(p => [p.id, p.spawns, p.avgVisible]), [[1, 7, 2], [2, null, 1.5], [3, 4, 0]]);
});

test("整拍无法定位的活怪只进入怪物观察，不会把平台的平均数量拉低", () => {
  const unknown = sample(1, { platforms: [[1, 0, 200, 10, 2]], mobs: [[0, 10, 4]] });
  assert.equal(summarizeHunt([unknown], start).platforms[0].avgVisible, null);
  const r = summarizeHunt([unknown, sample(2, { mobs: [[1, 10, 4]] })], start + 1000);
  assert.equal(r.platforms[0].avgVisible, 4);
  assert.equal(r.mobSamples, 2);
  assert.equal(r.monsters[0].avgVisible, 4);
});

test("长记录按全量计数，仅返回近期轨迹、有界排名和不跨缺口的稀疏趋势", () => {
  const points = Array.from({ length: 4000 }, (_, i) => sample(i + 1, {
    level: 1, exp: i, x: i, y: i, platform: i + 1, skill: i + 1, mobs: [[0, i + 1, 1]], gap: i === 2,
  }));
  const r = summarizeHunt(points, points[3999].ts_ms);
  assert.equal(r.exp.value, 3998);
  assert.equal(r.track.length, 180);
  assert.equal(r.track[0].x, 3820);
  assert.equal(r.track[0].breakBefore, true);
  assert.equal(r.platforms.length, 256);
  assert.equal(r.monsters.length, 32);
  assert.equal(r.transfers.length, 32);
  assert.equal(r.skills.length, 32);
  assert.ok(r.trend.length <= 180);
  assert.equal(r.trend[1].exp, null);
  assert.equal(r.trend.at(-1)?.exp, 3998);
});
