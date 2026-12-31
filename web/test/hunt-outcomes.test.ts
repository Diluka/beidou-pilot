import assert from "node:assert/strict";
import test from "node:test";
import type { Assist, HuntSample } from "../lib/hunt-analysis.ts";
import { isHuntSample } from "../lib/hunt-log.ts";
import { auditHunts } from "../lib/coop/analytics/outcomes.ts";

function point(seq: number, extra: Partial<HuntSample> = {}): HuntSample {
  return { schema: 1, run: `${"a".repeat(32)}:1`, character_id: 12, map_id: 6, scene_generation: 2,
    mode: "party", party_id: 1, party_generation: 8, roster: "r", level: 20, phase: "fight", seq,
    ts_ms: 10000 + seq * 1000, wall_precision_ms: 1000, elapsed_ms: seq * 1000, exp: 5 * seq, mp: 100 - seq,
    max_mp: 300, hp: 120, max_hp: 150, buff_stats: ["ACC"], platform: 1, ...extra };
}
const session = "b".repeat(32);
const assist: Assist = { cast: 1, elapsed_ms: 2150, skill: 2301002, kind: "restore_hp", target: 50,
  status: "submitted", target_session: session, target_party_generation: 4, target_scene: 9,
  before_ms: 12050, before_seq: 200, hp_before: 100, missing_hp: 80, mp_cost: 24 };
const after: Assist = { ...assist, hunting_before: true, hunting_after: true, after_ms: 13600, after_seq: 201, hp_after: 170, status: "observed" };
const actor = [point(3, { assists: [assist, { ...assist, target: 51 }] }), point(4, { assists: [after] })];
const receiver = [1, 2, 3, 4].map(i => point(i, { character_id: 50, scene_generation: 9, party_generation: 4,
  run: `${session}:1`, potions: i < 3 ? 9 : 8, hp: i < 3 ? 100 : 170, max_hp: 180, buff_stats: i < 2 ? [] : ["ACC"] }));

test("双目标施放、重传、同期用药和净恢复均不增加可归因收益", () => {
  assert.ok([...actor, ...receiver].every(isHuntSample));
  const [a, b] = auditHunts([[...actor, ...actor], receiver]);
  assert.equal(a.submittedCasts, 1);
  assert.equal(a.targetCount, 2);
  assert.equal(a.mpNet, -1);
  assert.equal(a.assists[0].readback.hpDelta, 70);
  assert.equal(a.assists[0].prediction.roomHp, 80);
  assert.equal(a.assists[0].receiver.reason, "concurrent_inventory_drop");
  assert.equal(a.assists[0].attributedHp, null);
  assert.equal(a.assists[0].overflowHp, null);
  assert.equal(a.assists[0].savedPotions, null);
  assert.equal(a.assists[1].result, "unknown");
  assert.doesNotMatch(JSON.stringify(a), /bbbbbbbb/);
  assert.equal(b.buffCoveredMs, 3000);
  assert.deepEqual(b.buffs, [{ stat: "ACC", bothEndsMs: 2000 }]);
});

test("协作交接不抹去同轮回读，交接区间仍不累计资源或经验", () => {
  const [r] = auditHunts([[{ ...actor[0], policy: "free" }, { ...actor[1], phase: "paused" }], receiver]);
  assert.equal(r.assists[0].result, "observed");
  assert.equal(r.unmatched, 0);
  assert.equal(r.mpNet, null);
});

test("角色换场、断样、升级与目标重连不串联", () => {
  for (const issue of [{ gap: true }, { level: 21 }, { seq: 6 }, { party_generation: 10 }]) {
    const [a] = auditHunts([[actor[0], { ...actor[1], ...issue }], receiver]);
    assert.equal(a.unmatched, 1);
    assert.equal(a.assists[0].result, "unknown");
    assert.equal(a.mpNet, null);
  }
  assert.equal(auditHunts([actor, receiver.slice(1)])[0].assists[0].receiver.reason, "outside_round");
  assert.equal(auditHunts([actor, receiver.map(p => ({ ...p, scene_generation: 10 }))])[0].assists[0].receiver.reason,
    "identity_unverified");
  assert.equal(auditHunts([actor, receiver.filter(p => p.seq !== 2)])[0].assists[0].receiver.reason, "receiver_gap");
  const late = actor.map(p => ({ ...p, ts_ms: p.ts_ms + 100000 }));
  assert.equal(auditHunts([late, receiver])[0].assists[0].receiver.reason, "clock_mismatch");
  const idle = point(4, { assists: [{ ...after, hunting_after: false }] });
  assert.equal(auditHunts([[actor[0], idle], receiver])[0].assists[0].receiver.reason, "receiver_activity_unverified");
  const failed = point(4, { assists: [{ ...assist, status: "unknown", rejected: "busy" }] });
  assert.equal(auditHunts([[actor[0], failed], receiver])[0].assists[0].receiver.reason, "busy");
});

test("候选时耗、实际回到原平台和经验独立；版本变化不认领", () => {
  const p = point(1, { order_version: 3, verdict: { elapsed_ms: 970, version: 2, mode: "select", reason: "redistribute", platform: 2,
    left: -20, covered: 1, remaining: 1, support: 0, out_ms: 5100, back_ms: 4800, to: 3, to_left: 12.5,
    new_covered: 0, new_remaining: 2, new_support: 0, new_out_ms: 300, new_back_ms: 800, gain_ms: 7377.4972059563 } });
  assert.ok(isHuntSample(p));
  const [r] = auditHunts([[p, point(2, { platform: 3, order_version: 3 }), point(3)]]);
  const keep = point(1, { ...p, verdict: { ...p.verdict!, reason: "keep_cost" } });
  assert.equal(auditHunts([[keep, point(2, { order_version: 3 })]])[0].decisions[0].reason, null);
  assert.equal(auditHunts([[keep, point(2, { order_version: 4 })]])[0].decisions[0].reason, "order_changed");
  assert.equal(r.decisions[0].observed?.exp, 5);
  assert.equal(r.returns[0].elapsedMs, 2000);
  assert.equal(auditHunts([[{ ...p, order_version: 4 }, point(2)]])[0].decisions[0].observed, null);
  assert.equal(auditHunts([[p, point(2, { platform: 3 }), point(4)]])[0].returnCount, 0);
  for (const bad of [{ verdict: { ...p.verdict, gain_ms: "50" } }, { buff_stats: ["ACC", "ACC"] },
    { assists: [{ ...assist, extra: true }] }, { assists: Array(17).fill(assist) }]) {
    assert.ok(!isHuntSample({ ...point(3), ...bad }));
  }
});
