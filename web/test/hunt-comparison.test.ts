import assert from "node:assert/strict";
import test from "node:test";
import { compareHunts } from "../lib/coop/analytics/comparison.ts";
import type { HuntSample } from "../lib/hunt-analysis.ts";

const start = 1_750_000_000_000;
function role(id: number, seconds = 60, fields: Partial<HuntSample> = {}) {
  const samples = Array.from({ length: seconds + 1 }, (_, i): HuntSample => ({
    schema: 1, run: `${String(id).repeat(32)}:1`, seq: i + 1, elapsed_ms: i * 1000 + id * 50, ts_ms: start + i * 1000,
    character_id: id, scene_generation: id, map_id: 42, party_id: 7, party_generation: id + 10, roster: "t1-11223344",
    level: 10 + id, job: id * 100, equipment: `eq${id}`, skill_profile: `s${id}`, terrain_version: "t1-abcdef12",
    mode: "party", policy: "free", phase: "fight", exp: i * id, reward_exp: i * 1000, ...fields,
  }));
  return { name: `role${id}`, samples };
}

const fixed = { mode: "coordinated", policy: "fixed", scope: "a:1", participant_count: 2, positioning: false } as const;

test("选中二至六人，按本端画像和共同时间统计实收；不要求本地代次、装备或单调时钟相等", () => {
  const all = Array.from({ length: 6 }, (_, i) => role(i + 1));
  for (let n = 2; n <= 6; n++) {
    const result = compareHunts(all.slice(0, n));
    assert.equal(result.aggregation, "所选成员合计");
    assert.equal(result.reason, null);
    const [free] = result.reports;
    assert.equal(free.coveredMs, 60_000);
    assert.equal(free.exp, 60 * n * (n + 1) / 2);
    assert.equal(free.perMinute, free.exp);
    assert.deepEqual(free.members.map(m => m.perMinute), Array.from({ length: n }, (_, i) => 60 * (i + 1)));
  }
});

test("乱序、重传、终止行及单端多观察不增加共同实收，不修改日志", () => {
  const a = role(1, 120, fixed), b = role(2, 100, fixed);
  b.samples[61] = { ...b.samples[61], end_reason: "cancelled" };
  b.samples.push(...b.samples.slice(0, 32));
  b.samples.reverse();
  const before = structuredClone(b);
  const report = compareHunts([a, b]).reports[1];
  assert.deepEqual(b, before);
  assert.equal(report.coveredMs, 60_000);
  assert.equal(report.missingMs, 60_000);
  assert.match(report.reason!, /覆盖不足/);
  assert.deepEqual(report.members.map(m => [m.exp, m.coveredMs]), [[60, 60_000], [120, 60_000]]);
  assert.equal(report.exp, 180);
});

test("秒精度将边界经验逐人另列；不足一分钟不折算，实测零和未知区分", () => {
  const team = [1, 2].map(id => role(id, 60, { wall_precision_ms: 1000, exp: 100 }));
  for (const m of team) {
    m.samples[0].exp = 0;
    m.samples[60].exp = 120;
  }
  const [free, other] = compareHunts(team).reports;
  assert.equal(free.coveredMs, 59_000);
  assert.equal(free.missingMs, 1000);
  assert.equal(free.exp, 0);
  assert.equal(free.perMinute, null);
  assert.match(free.reason!, /60 秒/);
  assert.deepEqual(free.members.map(m => [m.boundaryExp, m.perMinute]), [[120, null], [120, null]]);
  assert.equal(free.boundaryExp, 240);
  assert.equal(other.exp, null);
});

test("分战术独立计时，交接不补差额，入区只扣共同到位时间", () => {
  const team = [role(1, 122), role(2, 122)];
  for (const { samples } of team) {
    for (const p of samples.slice(61)) Object.assign(p, fixed);
    for (const p of samples.slice(92)) p.scope = "a:2";
    samples[61].positioning = true;
  }
  const [free, assigned] = compareHunts(team).reports;
  assert.equal(free.exp, 180);
  assert.equal(assigned.exp, 180);
  assert.equal(assigned.handoffMs, 1000);
  assert.equal(assigned.coveredMs, 60_000);
  assert.equal(assigned.settledMs, 59_000);
  assert.match(assigned.reason!, /到位时间不足/);
});

test("升级前的观察显式列出；断档、暂停和缺字段不补差额", () => {
  const a = role(1, 10), b = role(2, 10);
  for (const p of b.samples.slice(0, 2)) p.level = 11;
  b.samples[4].gap = true;
  b.samples[6].phase = "paused";
  delete b.samples[8].equipment;
  const result = compareHunts([a, b]);
  assert.equal(result.profileSinceMs, start + 2000);
  assert.deepEqual(result.excludedSamples, [{ name: a.name, samples: 2 }, { name: b.name, samples: 2 }]);
  // Only 2→3, 4→5 and 9→10 are continuous in both logs.
  assert.equal(result.reports[0].coveredMs, 3000);
  assert.equal(result.reports[0].missingMs, 5000);
  assert.equal(result.reports[0].exp, 9);
});

test("人数、角色、队伍、名册、地形与当前画像缺证时拒绝", () => {
  const a = role(1);
  assert.match(compareHunts([a]).reason!, /2 至 6/);
  assert.match(compareHunts(Array.from({ length: 7 }, () => a)).reason!, /2 至 6/);
  assert.match(compareHunts([a, a]).reason!, /工作台/);
  assert.match(compareHunts([a, { ...a, name: "duplicate" }]).reason!, /角色重复/);
  assert.match(compareHunts([a, { name: "empty", samples: [] }]).reason!, /缺少本轮/);
  const cases: [Partial<HuntSample>, RegExp][] = [
    [{ mode: "solo" }, /入队/], [{ map_id: 7 }, /地图/], [{ party_id: 8 }, /队号/], [{ roster: "other" }, /名册/],
    [{ roster: undefined }, /名册/], [{ skill_profile: undefined }, /画像/], [{ terrain_version: "t1-00000000" }, /地形/],
  ];
  for (const [fields, reason] of cases) assert.match(compareHunts([a, role(2, 60, fields)]).reason!, reason);
});

test("同人数不同分配、参与者数量不符、墙钟错位均无共同增量；各自责任区可不同", () => {
  const a = role(1, 60, fixed);
  for (const fields of [{ scope: "b:1" }, { participant_count: 3 }]) {
    const result = compareHunts([a, role(2, 60, { ...fixed, ...fields })]);
    assert.match(result.reason!, /共同有效区间/);
    assert.match(result.reports[1].reason!, /分配/);
    assert.equal(result.reports[1].exp, null);
  }
  const b = role(2, 60, fixed);
  for (const p of b.samples) p.ts_ms += 500;
  assert.equal(compareHunts([a, b]).reports[1].coveredMs, 0);
  const team = [1, 2].map(id => role(id, 60, { ...fixed, policy: "experience", zone: `${id}:0:100` }));
  assert.deepEqual(compareHunts(team).reports.map(r => r.exp), [null, null, 180]);
});
