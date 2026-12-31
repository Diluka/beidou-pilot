import assert from "node:assert/strict";
import test from "node:test";
import type { HuntAttack, HuntSample } from "../lib/hunt-analysis.ts";
import { isHuntSample, readHuntHistory } from "../lib/hunt-log.ts";
import { summarizeParty } from "../lib/hunt-party-statistics.ts";
import { summarizeHunt } from "../lib/hunt-statistics.ts";

const base = 1_750_000_000_000;
function sample(character_id: number, second: number, last_seq: number, events: HuntAttack[] = [], offset = 0): HuntSample {
  const at_ms = base + second * 1000 + offset;
  return {
    schema: 1, run: "b".repeat(32) + ":1", seq: second + 1, ts_ms: base + second * 1000, wall_precision_ms: 1000,
    elapsed_ms: second * 1000, character_id, map_id: 42, scene_generation: character_id,
    phase: "travel", mode: "party", party_id: 5, party_members: [1, 2], level: 30, exp: 10 * second,
    combat: { at_ms, after_seq: last_seq - events.length, last_seq, events },
  };
}

function party(a: HuntSample[], b: HuntSample[]) {
  return summarizeParty([{ role: "dev/a", id: "A", samples: a }, { role: "dev/b", id: "B", samples: b }], 2, base + 15000);
}

test("共同 10 秒含走位，十次普攻五中、三 MISS、两空；乙单独 5 秒不进对照", () => {
  const a = [sample(1, 0, 0)], b = [sample(2, 0, 0)];
  for (let i = 1; i <= 15; i++) {
    const time = base + i * 1000 - 100;
    if (i <= 10) a.push(sample(1, i, i, [[i, time, 0, i <= 5 ? 200 : 0, +(i <= 5), +(i > 5 && i <= 8), +(i <= 8), 0]]));
    b.push(sample(2, i, i, [[i, time, 123, 150, 1, 0, 1, 0]]));
  }
  const r = party([...a, a[10]], b);
  assert.equal(r.complete, true);
  assert.equal(r.coveredMs, 10000);
  assert.equal(r.damage, 2500);
  assert.equal(r.dps, 250);
  assert.equal(r.expPerMinute, null);
  assert.deepEqual(r.members.map(m => [m.share, m.report?.id, m.report?.combat?.dps, m.report?.exp.value]),
    [[0.4, "A", 100, 100], [0.6, "B", 150, 100]]);
  assert.deepEqual(r.members[0].report?.combat?.skills, [{ skillId: 0, attempts: 10, effective: 5, empty: 2, allMiss: 3,
    unknown: 0, hits: 5, misses: 3, unknownSegments: 0, damage: 1000, dph: 200, hitRate: 0.625, effectiveRate: 0.5 }]);
  assert.doesNotMatch(JSON.stringify(r), /bbbbbbbb|after_seq|at_ms/);
  assert.equal(summarizeHunt(b, base).combat?.damage, 2250);
});

test("群攻按出手和段分别累计；混合未知不误判为全 MISS，未解析不进有效率分母", () => {
  const a = [sample(1, 0, 0), sample(1, 1, 4, [
    [1, base, 12, 400, 2, 1, 2, 0], [2, base + 100, 12, 0, 0, 1, 1, 1],
    [3, base + 200, -1, 0, 0, 0, -1, 0], [4, base + 200, 13, 100, 1, 0, 1, 1],
  ])];
  const r = party(a, [sample(2, 0, 0), sample(2, 1, 0)]);
  assert.equal(r.complete, false);
  assert.equal(r.damage, 500);
  assert.equal(r.members[0].share, null);
  const c = r.members[0].report!.combat!;
  assert.deepEqual(c.skills[0], { skillId: 12, attempts: 2, effective: 1, empty: 0, allMiss: 0, unknown: 1,
    hits: 2, misses: 2, unknownSegments: 1, damage: 400, dph: 200, hitRate: 0.5, effectiveRate: 1 });
  assert.equal(c.skills[1].effectiveRate, null);
  assert.equal(c.skills[2].effective, 1);
  assert.equal(c.unknown, 2);
  assert.equal(c.unknownSegments, 2);
});

test("无出手和全 MISS 都是实测零，旧样本、仅未知、缺员和无共同窗口有别", () => {
  const a = [sample(1, 0, 0), sample(1, 1, 0)];
  const b = [sample(2, 0, 0), sample(2, 1, 1, [[1, base + 100, 0, 0, 0, 1, 1, 0]])];
  const r = party(a, b);
  assert.equal(r.damage, 0);
  assert.equal(r.dps, 0);
  assert.deepEqual(r.members.map(m => [m.share, m.report?.combat?.hitRate, m.report?.combat?.effectiveRate]),
    [[null, null, null], [null, 0, 0]]);
  const old = b.map(p => ({ ...p, combat: undefined }));
  const full = summarizeHunt(old, base);
  assert.equal(full.exp.value, 10);
  assert.equal(full.combat?.coveredMs, 0);
  assert.equal(full.combat?.dps, null);
  const partial = party(a, old);
  assert.equal(partial.observed, 1);
  assert.equal(partial.complete, false);
  assert.equal(partial.members[1].report, null);
  assert.match(partial.reason!, /缺样/);
  const unknown = party([sample(1, 0, 0), sample(1, 1, 1, [[1, base + 1, -1, 0, 0, 0, -1, 0]])], []);
  assert.equal(unknown.damage, null);
  assert.equal(unknown.members[0].report?.combat?.dps, null);
  assert.equal(party(a, [sample(2, 1, 0), sample(2, 2, 0)]).damage, null);
  assert.equal(party([], []).coveredMs, 0);
});

test("毫秒边界按事件筛选；跨界经验不摊派，短交集没有完整采样点仍有战斗结果", () => {
  const a = [sample(1, 0, 0), sample(1, 2, 4, [
    [1, base + 199, 0, 1000, 1, 0, 1, 0], [2, base + 201, 0, 40, 1, 0, 1, 0],
    [3, base + 1200, 0, 60, 1, 0, 1, 0], [4, base + 1201, 0, 2000, 1, 0, 1, 0],
  ])];
  a[1].seq = 2;
  const r = party(a, [sample(2, 0, 0, [], 200), sample(2, 1, 0, [], 200)]);
  assert.equal(r.startMs, base + 200);
  assert.equal(r.lastMs, base + 1200);
  assert.equal(r.damage, 100);
  assert.equal(r.dps, 100);
  assert.equal(r.members[0].report?.exp.value, null);
  assert.equal(r.members[0].report?.combat?.attempts, 2);
  assert.equal(r.members[1].report?.exp.value, 10);
});

test("起止边界与本人基线同毫秒时，用序号区分上一拍已读和下一拍新增", () => {
  const a = [sample(1, 0, 0), sample(1, 1, 1, [[1, base + 1000, 0, 1, 1, 0, 1, 0]]),
    sample(1, 2, 3, [[2, base + 1000, 0, 2, 1, 0, 1, 0], [3, base + 2000, 0, 4, 1, 0, 1, 0]]),
    sample(1, 3, 4, [[4, base + 2000, 0, 8, 1, 0, 1, 0]])];
  assert.equal(party(a, [sample(2, 1, 0), sample(2, 2, 0)]).damage, 6);
  assert.equal(summarizeHunt(a, base).combat?.damage, 15);
});

test("断档、重放和身份变化切断覆盖；共同窗口内部不跨缺口算收益和伤害", () => {
  const a = Array.from({ length: 5 }, (_, i) => sample(1, i, i, i ? [[i, base + i * 1000 - 1, 0, 10, 1, 0, 1, 0]] : []));
  for (const patch of [{ gap: true }, { party_members: [1, 3] }, { map_id: 4 }, { scene_generation: 3 },
    { phase: "paused" as const }, { combat: sample(1, 1, 2).combat }]) {
    assert.equal(summarizeHunt([a[0], { ...a[1], ...patch }], base).combat?.coveredMs, 0);
  }
  const replay = [a[0], a[1], { ...a[2], combat: sample(1, 2, 0).combat },
    sample(1, 3, 1, [[1, base + 2100, 0, 10, 1, 0, 1, 0]])];
  assert.equal(summarizeHunt(replay, base).combat?.damage, 10);
  const b = Array.from({ length: 5 }, (_, i) => ({ ...sample(2, i, 0), gap: i === 2 }));
  const r = party(a, b);
  assert.equal(r.coveredMs, 3000);
  assert.equal(r.damage, 30);
  assert.equal(r.dps, 10);
  assert.match(r.reason!, /缺口/);
  assert.deepEqual(r.members.map(m => m.report?.exp.value), [30, 30]);
  assert.equal(party(a, []).members[0].share, null);
});

test("实收按同窗内每人各自完整观测折算，保留边界覆盖提示", () => {
  const a = Array.from({ length: 62 }, (_, i) => sample(1, i, 0));
  const b = Array.from({ length: 62 }, (_, i) => sample(2, i, 0, [], 375));
  const r = party(a, b);
  assert.equal(r.coveredMs, 60625);
  assert.equal(r.expPerMinute, 1200);
  assert.equal(r.members[0].report?.exp.coveredMs, 60000);
  assert.match(r.reason!, /最短覆盖 60 秒/);
});

test("校验本人名册和攻击紧凑行；历史去重升序至终止，按脱敏 ID 取轮次", async () => {
  const a = sample(1, 0, 0), b = sample(1, 1, 1, [[1, base + 100, 0, 30, 1, 0, 1, 0]]);
  assert.ok(isHuntSample(a));
  assert.ok(isHuntSample(b));
  for (const party_members of [[], [2], [2, 1], [1, 1], [1, 2, 3, 4, 5, 6, 7]]) {
    assert.equal(isHuntSample({ ...b, party_members }), false);
  }
  for (const patch of [{ after_seq: 1 }, { events: {} }, { events: [[1]] }, { private: true },
    { events: [[2, base, 0, 1, 1, 0, 1, 0]] }, { events: [[1, base, 0, 1, 0, 1, 1, 0]] },
    { events: [[1, base, 0, 0, 0, 0, 1, 0]] }, { events: [[1, base, 0, 0, 0, 1, -1, 0]] }]) {
    assert.equal(isHuntSample({ ...b, combat: { ...b.combat, ...patch } }), false);
  }
  const end = { ...sample(1, 2, 1), combat: undefined, end_reason: "cancelled" };
  const history = await readHuntHistory(import.meta.dirname, "dev", "test", base, {
    samples: [b, a, b, end, sample(1, 3, 1)], live: new Set(),
  });
  const [report] = history.analysis.runs;
  assert.deepEqual(history.rounds.get(report.id), [a, b, end]);
  assert.equal(report.combat?.damage, 30);
  assert.equal(report.status, "ended");
  assert.notEqual(report.id, a.run);
});
