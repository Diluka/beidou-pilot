import assert from "node:assert/strict";
import test from "node:test";
import type { HuntHeatCell, HuntSample } from "../lib/hunt-analysis.ts";
import { previewHunt, readPreview, type AutoInput } from "../lib/coop/preview/index.ts";

const start = 1_750_000_000_000, now = start + 60_000, version = "t1-11223344";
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
      scope: active ? "e:2" : "e:1", policy: active ? "experience" : "fixed", zone: active ? `${id}:0:299` : undefined,
      participant_count: count, positioning: false, terrain_version: version, platform: id, x: 50, hp: 200, hp_margin: 50,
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
    assert.deepEqual(r.auto?.members.map(m => m.anchor), group.map(m => `${m.characterId}:0:99`));
    assert.deepEqual(r.auto?.members.map(m => m.zone), group.map(m => `${m.characterId}:0:299`));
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
  assert.equal(r.platforms.A.platforms, "1:100:299");
  assert.equal(r.auto?.members[0].exp, 45); // 切分后不计让给 B 的格
  assert.equal(r.platforms.B.platforms, "1:0:99");
  assert.equal(r.auto?.members[1].exp, 50);
  a.cells[1][4] = 10;
  assert.equal(fixed(group).decision, "hold"); // 不能拿已让出的收益支撑新的试行
});

test("实测锚点扩到整台，锚点变动不换区；收益用已覆盖格总实收除以总时长", () => {
  const group = team();
  const a = group[0].samples[60].heat!;
  const left = cell(1, 20), middle = cell(1, 30, 100), right = cell(1, 90, 200);
  left[3] = left[5] = 10_000;
  right[3] = right[5] = 1000;
  a.cells = [left, middle, right];
  const first = fixed(group);
  assert.equal(first.auto?.members[0].anchor, "1:0:99");
  assert.equal(first.auto?.members[0].zone, "1:0:299");
  assert.equal(first.auto?.members[0].exp, 50);
  assert.equal(first.auto?.members[0].expMs, 40_000);
  middle[4] = 75;
  const shifted = fixed(group);
  assert.equal(shifted.auto?.members[0].anchor, "1:100:199");
  assert.equal(shifted.auto?.key, first.auto?.key);
  const active = team(2, true);
  active[0].samples[60].heat!.cells = a.cells;
  assert.equal(issued(active).decision, "adopt");
  left[6] = 100;
  assert.equal(issued(active).auto?.unsafe, true); // 不是锚点的格也须检查
});

test("实收高于密度偏好；HP 下降按自己的分母排除风险，未知与陈旧不能当成安全", () => {
  const group = team(), last = group[0].samples[60];
  const busy = cell(1, 30), better = cell(1, 45, 100);
  busy[8] = busy[13] = 900_000;
  last.heat!.cells = [busy, better];
  const wide = fixed(group);
  assert.equal(wide.platforms.A.platforms, "1:0:299");
  assert.equal(wide.auto?.members[0].exp, 75);
  assert.equal(wide.auto?.members[0].expMs, 60_000);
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
  assert.equal(r.platforms.B.platforms, "2:0:299");
  for (const i of [8, 9, 41, 42]) a[i].rope = true;
  assert.equal(issued(group).decision, "adopt");
});

test("当前仍有高产出则保持；冷却或实际等待一整桶，允许局部移往近期活跃且有实收的格", () => {
  const group = team(2, true), a = group[0].samples;
  a[20].platform = 3;
  const hot = cell(1, 60), alternative = cell(3, 45, 100);
  a[60].heat!.cells = [hot, alternative];
  assert.equal(issued(group).decision, "adopt");
  hot[13] = 0;
  hot[12] = 0;
  assert.equal(issued(group).decision, "adopt"); // 未覆盖不算清空
  hot[12] = 30_000;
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

test("限定责任区后，只用本人同条件、同模式的旧站位配合最新密度；不挪用旧热度或覆盖新承压", async () => {
  const group = team(2, true);
  const a = group[0].samples, b = group[1].samples;
  const next = cell(3, 0, 100, 120_000);
  next[3] = next[5] = next[6] = next[9] = next[10] = 0;
  for (const samples of [a, b]) {
    for (const p of samples) { p.elapsed_ms += 60_000; p.seq += 60; }
    const latest = samples[60].heat!;
    latest.to_ms = 120_000;
    latest.cells = [cell(samples[60].platform!, 30, 0, 120_000)];
  }
  a[20].platform = 3;
  a[60].heat!.cells.push(next);
  const old = { ...a[0], ts_ms: start - 1000, elapsed_ms: 59_000, seq: 60, scope: "e:1", policy: "fixed" as const,
    zone: undefined, heat: { ...a[60].heat!, to_ms: 59_000, cells: [cell(3, 60, 100, 59_000)] } };
  a.unshift(old);
  assert.equal(issued(group).auto?.members[0].prior, true);
  assert.deepEqual(issued(group).auto?.changed, ["A"]);
  const replay = (generation: number) => readPreview({ async eval(_environment, _script, keys) {
    const m = group.find(m => keys[0] === `telemetry:${m.name}:samples`)!;
    const rows = m.samples.map(p => [`${p.ts_ms}-0`, JSON.stringify(p), "1"]);
    return ["", rows.at(-1)![0], rows.length, ...rows];
  } }, "dev", group, now, "experience", start, false, { ...input, advisory: true },
  { since: start - 2000, next: { epoch: "e", generation } });
  assert.deepEqual((await replay(1)).auto?.changed, ["A"]);
  assert.deepEqual((await replay(2)).auto?.changed, []); // 上一模式的末拍晚于切换，不能借用
  next[13] = 0;
  assert.equal(issued(group).decision, "adopt");
  next[13] = 40_000;
  next[5] = 10_000; next[6] = 100; next[10] = 120_000;
  assert.equal(issued(group).decision, "adopt");
  next[5] = next[6] = next[10] = 0;
  old.heat.other_players = "none";
  assert.notEqual(issued(group).decision, "trial");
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

test("建议区外的实收仍可验收，但不计入建议区，也不凭区外热点重分", () => {
  const group = team(2, true, [66, 66]);
  const a = group[0].samples;
  for (const p of a) p.platform = 3;
  a[60].heat!.cells = [cell(3, 100)];
  const preview = (trial = true) => previewHunt(group, now, "experience", start, trial, { ...input, advisory: true });
  assert.equal(issued(group, true).decision, "hold");
  const result = preview();
  assert.equal(result.decision, "adopt");
  assert.equal(result.reports[2].exp, 132);
  assert.deepEqual(result.platforms, input.platforms);
  assert.equal(result.auto?.members[0].expMs, 0);
  assert.deepEqual(preview(false).auto?.changed, []);
  a[60].exp = 65;
  assert.equal(preview().decision, "rollback");
  delete a[30].exp;
  assert.equal(preview().decision, "hold");
  a[60].heat!.cells.push(cell(1));
  a[60].heat!.cells[1][6] = 300;
  assert.equal(preview().auto?.unsafe, true);
});

test("留在区外时区内站位和往返分开判断，未测往返不记为零也不覆盖他人实测", () => {
  const group = team(2, true);
  for (const { samples } of group) {
    samples[0].edges = [[1, 3], [3, 1], [2, 3], [3, 2]];
    for (const p of samples.slice(30)) p.platform = 3;
  }
  const preview = () => previewHunt(group, now, "experience", start, false, { ...input, advisory: true });
  const oneWay = preview();
  assert.equal(oneWay.decision, "adopt");
  assert.match(oneWay.reason, /双向通行/);
  assert.doesNotMatch(oneWay.reason, /站位证据不足/);
  assert.deepEqual(oneWay.auto?.members.map(m => [m.expMs, m.hpMs, m.travelMs]), [[30000, 30000, null], [30000, 30000, null]]);
  group[0].samples[60].heat!.cells = [cell(3)];
  group[1].samples[10].platform = 3;
  const mixed = preview();
  assert.match(mixed.reason, /站位证据不足/);
  assert.deepEqual(mixed.auto?.members.map(m => m.travelMs), [null, 2000]);
});

test("任一端已确认的生命风险优先于他端缺证，名单换序或一端悬空也须退出", () => {
  const group = team(2, true), [a, b] = group;
  a.samples[60].rope = true;
  b.samples[60].heat!.cells[0][6] = 300;
  for (const order of [[a, b], [b, a]]) {
    const r = issued(order);
    assert.equal(r.auto?.unsafe, true);
    assert.equal(r.decision, "rollback");
    assert.match(r.reason, /B/);
  }
  delete a.samples[60].heat;
  assert.equal(issued(group).auto?.unsafe, true);
  b.samples[60].hp_margin = 0;
  delete b.samples[60].heat;
  assert.equal(issued(group).auto?.unsafe, true);
});

test("缺证不签发，试行有期限；当前方案须本端确认，在场条件变化切断旧基线", () => {
  const group = team(2, true), a = group[0].samples;
  a[60].zone = "1:100:199";
  assert.equal(issued(group).decision, "hold");
  a[60].zone = "1:0:299";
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

test("采纳后低于原速率一成或原有进展停滞时建议重探；实收未知不当作零", () => {
  const adopted = issued().reports[2];
  const compare = (group: ReturnType<typeof team>) => previewHunt(group, now, "experience", start, false, { ...input, adopted });
  assert.equal(compare(team(2, true, [54, 55])).decision, "adopt");
  const slow = compare(team(2, true, [54, 54]));
  assert.equal(slow.auto?.declined, true);
  assert.equal(slow.recommended, "fixed");
  const idle = team(2, true, [0, 150]);
  for (let i = 0; i < 30; i++) idle[0].samples[i].phase = "wait";
  assert.equal(compare(idle).auto?.declined, true);
  idle[0].samples[20].platform = 3;
  idle[0].samples[60].heat!.cells.push(cell(3, 40, 100));
  assert.equal(compare(idle).decision, "trial");
  assert.equal(compare(idle).auto?.declined, true);
  assert.equal(issued(team(2, true, [0, 0])).auto?.declined, true);
  delete idle[0].samples[30].exp;
  assert.equal(compare(idle).decision, "hold");
});

test("只用本人的边界经验判断是否停滞，另一端的墙钟边界增量不能替其证明进展", () => {
  const group = team(2, true, [120, 0]);
  for (const m of group) {
    const p = m.samples[60];
    m.samples.push({ ...p, ts_ms: now + 1000, elapsed_ms: 61_000, seq: 62, exp: m.name === "A" ? 122 : 0 });
    for (const point of m.samples) {
      point.wall_precision_ms = 1000;
      if (m.name === "B") point.phase = "wait";
    }
  }
  const compare = () => previewHunt(group, now + 1000, "experience", start, false, { ...input, adopted: first.reports[1] });
  const r = compare();
  assert.equal(r.reports[2].boundaryExp, 4);
  assert.equal(r.auto?.declined, true);
  group[1].samples[61].exp = 1;
  assert.equal(compare().decision, "adopt");
});

test("六端热力错峰更新允许至多两次发布间隔，最新一拍实时也不用补传热力", async () => {
  async function replay(age: number, backfill = false) {
    const group = team(6);
    for (const m of group) {
      const s = m.name === "A" ? 60 - age : 60 - m.characterId;
      m.samples[s].heat = { ...m.samples[60].heat!, to_ms: s * 1000, cells: [cell(m.characterId, 30, 0, s * 1000)] };
      delete m.samples[60].heat;
    }
    return readPreview({ async eval(_environment, _script, keys) {
      const m = group.find(m => keys[0] === `telemetry:${m.name}:samples`)!;
      const rows = m.samples.map(p => [`${p.ts_ms}-0`, JSON.stringify(p), backfill && m.name === "A" && p.heat ? "0" : "1"]);
      return ["", rows.at(-1)![0], rows.length, ...rows];
    } }, "dev", group, now, "fixed", start, false, {});
  }
  assert.equal((await replay(10)).decision, "trial");
  assert.equal((await replay(11)).decision, "hold");
  assert.match((await replay(1, true)).reason, /补传/);
});
