import assert from "node:assert/strict";
import test from "node:test";
import type { HuntSample } from "../lib/hunt-analysis.ts";
import { previewHunt, readPreview } from "../lib/coop/preview/index.ts";

const start = 1_750_000_000_000;
function role(id: number, seconds = 60, fields: (second: number) => Partial<HuntSample> = () => ({})) {
  const samples = Array.from({ length: seconds + 1 }, (_, i): HuntSample => ({
    schema: 1, run: `${String(id).repeat(32)}:1`, seq: i + 1, elapsed_ms: i * 1000, ts_ms: start + i * 1000,
    character_id: id, map_id: 42, scene_generation: id, party_id: 3, party_generation: id + 10, roster: "t1-11223344",
    level: 12, job: 100, equipment: "a", skill_profile: "b", phase: "fight", mode: "coordinated", scope: "e:1",
    policy: "fixed", participant_count: 2, positioning: false, terrain_version: "t1-abcdef12", platform: id, x: 50, y: id * 100,
    platforms: i ? undefined : [[1, 0, 100, 100, 3], [2, 0, 100, 200, 3]], edges: i ? undefined : [[1, 2], [2, 1]],
    mobs: [[1, 123, 4]], exp: i, reward_exp: 4 * i, ...fields(i),
  }));
  return { name: String.fromCharCode(64 + id), characterId: id, samples };
}

test("共同 120 秒 A +120、B +180；多出的 60 秒、贡献奖励不重复入账", () => {
  const a = role(1, 180, i => ({ exp: i > 120 ? i * 10 : i }));
  const b = role(2, 120, i => ({ exp: Math.floor(i * 1.5) }));
  const result = previewHunt([a, b], start + 180_000, "fixed", start);
  const [free, fixed, trial] = result.reports;
  assert.equal(fixed.perMinute, 150);
  assert.equal(fixed.coveredMs, 120_000);
  assert.equal(fixed.missingMs, 60_000);
  assert.deepEqual(fixed.members.map(m => m.exp), [120, 180]);
  assert.equal(free.exp, null);
  assert.equal(trial.perMinute, null);
  assert.equal(result.decision, "hold");
});

test("真实墙钟只有秒精度；剔除两侧不确定增量，不把 60 个同秒间隔当作 60 秒共同时间", () => {
  const team = [1, 2].map(id => role(id, 61, i => ({
    wall_precision_ms: 1000, exp: i === 0 ? 0 : i === 61 ? 50_000 : 10_000 + i,
  })));
  const fixed = previewHunt(team, start + 61_000, "fixed", start).reports[1];
  assert.equal(fixed.coveredMs, 60_000);
  assert.equal(fixed.missingMs, 1000);
  assert.equal(fixed.exp, 118);
  assert.equal(fixed.perMinute, 118);
  for (const m of team) m.samples.pop();
  const r = previewHunt(team, start + 60_000, "fixed", start);
  assert.equal(r.reports[1].coveredMs, 59_000);
  assert.equal(r.reports[1].perMinute, null);
  assert.equal(r.decision, "hold");
});

test("异步首尾只取完整增量；半秒错位不可摊分，断档不桥接", () => {
  const a = role(1, 62);
  const b = role(2, 62, i => ({ ts_ms: start + 1000 * i + (i === 0 || i === 62 ? 250 : 0), exp: i === 0 ? 0 : i + 100 }));
  const compare = () => previewHunt([a, b], start + 63_000, "fixed", start).reports[1];
  assert.equal(compare().perMinute, 120);
  b.samples[35].gap = true;
  assert.equal(compare().coveredMs, 59_000);
  assert.equal(compare().perMinute, null);
  for (const p of b.samples) p.ts_ms += 500;
  assert.equal(compare().exp, null);
});

test("两侧同时断流仍报告缺口；不能从低覆盖或历史补传触发试行", async () => {
  const team = [role(1, 120), role(2, 120)];
  for (const m of team) m.samples.splice(31, 59);
  const r = previewHunt(team, start + 120_000, "fixed", start);
  assert.equal(r.reports[1].missingMs, 60_000);
  assert.equal(r.reports[1].coveredMs, 60_000);
  assert.equal(r.decision, "hold");

  const members = [role(1), role(2)];
  const trial = await readPreview({ async eval(environment, _script, keys) {
    assert.equal(environment, "dev");
    const m = members.find(m => keys[0] === `telemetry:${m.name}:samples`)!;
    const rows = m.samples.map(p => [`${p.ts_ms}-0`, JSON.stringify(p), m.name === "A" ? "0" : "1"]);
    return ["", rows.at(-1)![0], rows.length, ...rows];
  } }, "dev", members, start + 60_000, "fixed", start);
  assert.equal(trial.reports[1].perMinute, 120);
  assert.equal(trial.decision, "hold");
  assert.equal(Object.keys(trial.platforms).length, 0);
});

test("三端可见同一批怪不相加；同 X 不同层整台分工，预演不改原始观察", () => {
  const a = role(1), b = role(2);
  const before = structuredClone([a, b]);
  const result = previewHunt([a, b], start + 60_000, "fixed", start);
  assert.equal(result.decision, "trial");
  assert.equal(result.platforms.A.platforms, "1:0:100");
  assert.equal(result.platforms.B.platforms, "2:0:100");
  assert.deepEqual([a, b], before);
  const three = [1, 2, 3].map(id => role(id, 60, () => ({ participant_count: 3 })));
  assert.equal(previewHunt(three, start + 60_000, "fixed", start).reports[1].peakVisible, 4);
  assert.equal(previewHunt(three.slice(0, 2), start + 60_000, "fixed", start).reports[1].exp, null);
});

test("装备、技能、职业、跨级、名册与场景变化只保留匹配当前画像的完整段", () => {
  for (const patch of [{ equipment: "x" }, { skill_profile: "x" }, { job: 0 }, { level: 11 },
    { scene_generation: 7 }, { roster: "x" }, { party_generation: 9 }, { scope: "previous" }]) {
    const b = role(2, 90, i => i < 31 ? patch : {});
    const r = previewHunt([role(1, 90), b], start + 90_000, "fixed", start);
    assert.equal(r.reports[1].coveredMs, 59_000);
    assert.equal(r.decision, "hold");
  }
  const a = role(1), b = role(2);
  assert.equal(previewHunt([{ ...a, sessionId: "old" }, b], start + 60_000, "fixed", start).reports[1].exp, null);
  delete a.samples[60].terrain_version;
  assert.match(previewHunt([a, b], start + 60_000, "fixed", start).reason, /地形版本/);
});

test("一人升级后，旧画像十分钟不抵扣新画像覆盖；新画像内短暂缺失仍算缺口", () => {
  const team = [1, 2].map(id => role(id, 721, i => ({ wall_precision_ms: 1000,
    level: id === 1 && i >= 601 ? 13 : 12, exp: id === 1 && i >= 601 ? i - 601 : i })));
  const compare = () => previewHunt(team, start + 721_000, "fixed", start);
  const fixed = compare().reports[1];
  assert.equal(fixed.coveredMs, 119_000);
  assert.equal(fixed.missingMs, 1000);
  assert.equal(fixed.handoffMs, 0);
  assert.equal(compare().decision, "trial");
  delete team[1].samples[681].equipment;
  const broken = compare().reports[1];
  assert.equal(broken.coveredMs, 116_000);
  assert.equal(broken.missingMs, 4000);
});

test("几何单向、仅去无回均不分配第二层；有向往返与转移代价分别实测", () => {
  const a = role(1);
  const b = role(2, 60, i => ({ platform: i === 9 ? undefined : i < 10 ? 2 : 1, rope: i === 9, phase: i < 8 ? "wait" : "fight" }));
  const compare = () => previewHunt([a, b], start + 60_000, "fixed", start);
  assert.equal(compare().decision, "hold");
  b.samples[20].platform = 2;
  a.samples[0].edges = [[1, 2]];
  assert.equal(compare().decision, "hold");
  a.samples[0].edges.push([2, 1]);
  const r = compare();
  assert.equal(r.decision, "trial");
  const m = r.reports[1].members[1];
  assert.equal(m.transferMs, 4000);
  assert.equal(m.transfers, 3);
  assert.equal(m.ropeMs, 1000);
  assert.equal(m.waitMs, 8000);
});

test("仅有一个长台时按落点顺序分成闭区间，不出现空档和重叠", () => {
  const a = role(1), b = role(2, 60, () => ({ platform: 1, x: 10 }));
  a.samples[0].platforms = [[1, -100, 99, 100, 2]];
  a.samples[0].edges = [];
  const r = previewHunt([a, b], start + 60_000, "fixed", start);
  assert.equal(r.platforms.A.platforms, "1:0:99");
  assert.equal(r.platforms.B.platforms, "1:-100:-1");
});

function play(gain: number, seconds: number, lag = 0) {
  const team = [1, 2].map(id => role(id, 61 + seconds, i => i <= 60 + lag ? {} : {
    policy: "experience", scope: "e:2", zone: `${id}:0:100`, positioning: i < 63 + lag,
    exp: 60 + Math.floor((i - 61 - lag) * gain / 62),
  }));
  return previewHunt(team, start + (61 + seconds) * 1000, "experience", start + 61_000);
}

test("平台试行保持、改善门槛与回退：交接不计经验，入区计成本，覆盖不够等至两分钟", () => {
  assert.equal(play(80, 59).decision, "hold");
  assert.equal(play(68, 62).decision, "rollback");
  assert.equal(play(69, 62).decision, "adopt");
  const costly = play(69, 72, 10);
  assert.equal(costly.reports[2].handoffMs, 10_000);
  assert.equal(costly.reports[2].members[0].positioningMs, 2000);
  assert.equal(costly.decision, "rollback");
  assert.equal(play(115, 119, 65).decision, "hold");
  assert.equal(play(115, 120, 65).decision, "rollback");
});

test("固定→自由→固定→平台：中间一分钟自由行动不计入等宽交接，不把下降 10% 误判为改善", () => {
  const team = [1, 2].map(id => role(id, 243, i => {
    if (i <= 60) return {};
    if (i <= 121) return { policy: "free", mode: "party", scope: undefined, participant_count: undefined, exp: 60 };
    if (i <= 182) return { scope: "e:2", exp: i - 62 };
    return { policy: "experience", scope: "e:3", zone: `${id}:0:100`, exp: 120 + Math.floor((i - 183) * 0.9) };
  }));
  const r = previewHunt(team, start + 243_000, "experience", start + 183_000);
  assert.equal(r.reports[1].handoffMs, 0);
  assert.equal(r.reports[1].perMinute, 120);
  assert.equal(r.reports[2].perMinute, 108);
  assert.equal(r.decision, "rollback");
});

test("已采纳后第 121 秒只有一人短暂停顿，保留原方案，不重启试行时钟", () => {
  const team = [1, 2].map(id => role(id, 183, i => i <= 60 ? {} : {
    policy: "experience", scope: "e:2", zone: `${id}:0:100`, exp: 60 + (i - 61) * 2,
    phase: i === 182 && id === 1 ? "paused" : "fight",
  }));
  for (const [i, expected] of ["adopt", "hold", "adopt"].entries()) {
    const subset = team.map(m => ({ ...m, samples: m.samples.slice(0, 182 + i) }));
    const r = previewHunt(subset, start + (181 + i) * 1000, "experience", start + 61_000, false);
    assert.equal(r.decision, expected);
    assert.equal(r.recommended, "experience");
  }
});

test("可比的自由行动胜出，不能把等待签收的部分采用当成自由行动", () => {
  const team = [1, 2].map(id => role(id, 121, i => i <= 60 ? {} : {
    policy: "free", mode: "party", scope: undefined, participant_count: undefined, exp: 2 * i - 60,
  }));
  assert.equal(previewHunt(team, start + 121_000, "free", start + 61_000).recommended, "free");
  delete team[0].samples[100].policy;
  assert.equal(previewHunt(team, start + 121_000, "free", start + 61_000).reports[0].coveredMs, 58_000);
});
