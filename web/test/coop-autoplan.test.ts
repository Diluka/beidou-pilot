import assert from "node:assert/strict";
import test from "node:test";
import type { HuntHeatCell, HuntSample } from "../lib/hunt-analysis.ts";
import { previewHunt, readPreview, type AutoInput } from "../lib/coop/preview/index.ts";

const start = 1_750_000_000_000, now = start + 60_000, version = "t1-11223354";
function cell(id: number, exp = 30, x = 0, ms = 60_000): HuntHeatCell {
  return [id, x, x + 100, 30_000, exp, 30_000, 6, 30_000, 60_000, ms, ms, ms, 30_000, 60_000];
}

function team(count = 2, active = false, gains: number[] = []) {
  const platforms: HuntSample["platforms"] = Array.from({ length: count + 1 }, (_, i) => [i + 1, 0, 299, i * 100, 2]);
  return Array.from({ length: count }, (_, j) => {
    const id = j + 1;
    const samples = Array.from({ length: 61 }, (_, s): HuntSample => ({
      schema: 1, run: `${String(id).repeat(32)}:1`, seq: s + 1, elapsed_ms: s * 1000, ts_ms: start + s * 1000,
      character_id: id, map_id: 42, scene_generation: id, party_id: 3, party_generation: 5, roster: "t1-44332211",
      level: 12, job: 100, equipment: "a", skill_profile: "b", phase: "fight", mode: "coordinated",
      scope: active ? "e:2" : "e:1", policy: active ? "experience" : "fixed", zone: active ? `${id}:0:99` : undefined,
      participant_count: count, positioning: false, terrain_version: version, platform: id, x: 50, hp_margin: 50,
      platforms: s ? undefined : platforms, edges: s ? undefined : [[1, 3], [3, 1]], mobs: [[1, 123, 4]],
      exp: Math.floor(s * (gains[j] ?? 60) / 60),
      heat: s < 60 ? undefined : { from_ms: 0, to_ms: 60_000, other_players: "seen", party_relation: "unknown",
        exp_sharing: "unknown", cells: [cell(id)] },
    }));
    return { name: String.fromCharCode(65 + j), characterId: id, samples };
  });
}

function fixed(group = team()) { return previewHunt(group, now, "fixed", start, false, {}); }
const first = fixed();
const input: AutoInput = { profile: first.auto?.profile, platforms: first.platforms, baseline: first.reports[1] };
function issued(group = team(2, true), trial = false, since = start) {
  return previewHunt(group, now, "experience", since, trial, input);
}

test("冷启动 2～6 人按本端实收格错开，不叠加多端怪物；输入顺序不影响分工", () => {
  for (let n = 2; n <= 6; n++) {
    const group = team(n), before = structuredClone(group);
    const r = fixed(group);
    assert.equal(r.decision, "trial");
    assert.equal(r.reports[1].peakVisible, 4);
    assert.equal(r.reports[1].perMinute, n * 60);
    assert.deepEqual(r.auto?.members.map(m => m.zone), group.map(m => `${m.characterId}:0:99`));
    assert.deepEqual(group, before);
    assert.deepEqual(fixed(group.reverse()).auto, r.auto);
  }
  for (const n of [1, 7]) assert.equal(fixed(team(n)).decision, "hold");
  assert.equal(fixed(team(2, false, [120, 120])).decision, "hold");
  const zero = team(2, false, [0, 0]);
  for (const m of zero) m.samples[60].heat!.cells = [cell(m.characterId, 0)];
  assert.equal(fixed(zero).decision, "trial");
});

test("同层同格两人观察不变成两份责任；让有替代选项者让位，不按成员顺序抢占", () => {
  const group = team();
  for (const p of group[1].samples) p.platform = 1;
  group[1].samples[60].heat!.cells = [cell(1, 50)];
  const a = group[0].samples[60].heat!;
  a.cells = [cell(1, 60), cell(1, 45, 99)];
  assert.equal(fixed(group).decision, "hold"); // 闭区间仍有一个点重叠
  a.cells[1] = cell(1, 45, 100);
  const r = fixed(group);
  assert.equal(r.platforms.A.platforms, "1:100:199");
  assert.equal(r.platforms.B.platforms, "1:0:99");
  assert.equal(r.auto?.members[1].exp, 50);
});

test("实收高于密度偏好；HP 下降按自己的分母排除风险，未知与陈旧不能当成安全", () => {
  const group = team(), last = group[0].samples[60];
  const busy = cell(1, 30), better = cell(1, 45, 100);
  busy[13] = 900_000;
  last.heat!.cells = [busy, better];
  assert.equal(fixed(group).platforms.A.platforms, "1:100:199");
  better[5] = 10_000; better[6] = 100; // 100 × 5000 / 10000 = 50，达到余量
  assert.equal(fixed(group).platforms.A.platforms, "1:0:99");
  for (const [index, value] of [[3, 9999], [5, 0], [11, 30_000], [12, 0], [13, 0]]) {
    const c = cell(1, 90); c[index] = value;
    last.heat!.cells = [c];
    assert.equal(fixed(group).decision, "hold");
  }
  last.heat!.cells = [cell(1)];
  delete last.hp_margin;
  assert.equal(fixed(group).decision, "hold");
});

test("跨平台需要本人两向实测和几何；30 秒 35 EXP 抵得过 2 秒往返但抵不过 6 秒", () => {
  const group = team(2, true), a = group[0].samples;
  a[60].heat!.cells.push(cell(3, 35));
  assert.equal(issued(group).decision, "adopt");
  for (let i = 10; i <= 40; i++) a[i].platform = 3;
  a[0].edges = [[1, 3]];
  assert.equal(issued(group).decision, "adopt");
  a[0].edges.push([3, 1]);
  const r = issued(group);
  assert.equal(r.decision, "trial");
  assert.equal(r.auto?.members[0].travelMs, 2000);
  assert.deepEqual(r.auto?.changed, ["A"]);
  assert.equal(r.platforms.B.platforms, "2:0:99");
  for (const i of [8, 9, 41, 42]) a[i].rope = true;
  assert.equal(issued(group).decision, "adopt");
});

test("当前仍有高产出则保持；冷却或实际等待一整桶，允许局部移往近期活跃且有实收的格", () => {
  const group = team(2, true), a = group[0].samples;
  const hot = cell(1, 60), alternative = cell(1, 45, 100);
  a[60].heat!.cells = [hot, alternative];
  assert.equal(issued(group).decision, "adopt");
  hot[13] = 0;
  const r = issued(group);
  assert.equal(r.decision, "trial");
  assert.deepEqual(r.auto?.changed, ["A"]);
  assert.equal(issued(group).auto?.key, r.auto?.key);
  alternative[13] = 0;
  assert.equal(issued(group).decision, "adopt");
  hot[13] = alternative[13] = 20_000;
  for (let i = 0; i < 30; i++) a[i].phase = "wait";
  assert.equal(issued(group).auto?.members[0].waitMs, 30_000);
  assert.deepEqual(issued(group).auto?.changed, ["A"]);
});

test("冻结已测基线：120/分 → 132/分刚好采纳；少一点、交接多一秒或一人停滞均退回", () => {
  assert.equal(issued(team(2, true, [66, 66]), true).decision, "adopt");
  assert.equal(issued(team(2, true, [66, 65]), true).decision, "rollback");
  assert.equal(issued(team(2, true, [66, 66]), true, start - 1000).decision, "rollback");
  assert.equal(issued(team(2, true, [150, 0]), true).decision, "rollback");
  const group = team(2, true);
  group[0].samples[60].heat!.cells[0][6] = 300;
  assert.equal(issued(group, true).auto?.unsafe, true);
});

test("缺证不签发，试行有期限；当前方案须本端确认，在场条件变化切断旧基线", () => {
  const group = team(2, true), a = group[0].samples;
  a[60].zone = "1:100:199";
  assert.equal(issued(group).decision, "hold");
  a[60].zone = "1:0:99";
  a[60].heat!.party_relation = "mixed";
  assert.equal(issued(group, true).auto?.unsafe, true);
  delete a[60].heat;
  assert.equal(issued(group, true, start - 59_000).decision, "hold");
  assert.equal(issued(group, true, start - 60_000).decision, "rollback");
  const initial = team();
  const samples = initial[0].samples;
  samples[30].heat = { ...samples[60].heat!, other_players: "none", to_ms: 30_000, cells: [] };
  assert.equal(fixed(initial).decision, "hold");
});

test("最新一拍实时、热力来自补传时不能试行", async () => {
  const group = team();
  for (const m of group) {
    m.samples[59].heat = { ...m.samples[60].heat!, to_ms: 59_000, cells: [cell(m.characterId, 30, 0, 59_000)] };
    delete m.samples[60].heat;
  }
  const result = await readPreview({ async eval(_environment, _script, keys) {
    const m = group.find(m => keys[0] === `telemetry:${m.name}:samples`)!;
    const rows = m.samples.map(p => [`${p.ts_ms}-0`, JSON.stringify(p), m.name === "A" && p.heat ? "0" : "1"]);
    return ["", rows.at(-1)![0], rows.length, ...rows];
  } }, "dev", group, now, "fixed", start, false, {});
  assert.equal(result.decision, "hold");
  assert.match(result.reason, /补传/);
});
