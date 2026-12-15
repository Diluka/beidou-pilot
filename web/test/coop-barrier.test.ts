import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  barrierOpen, contextFor, MissionEngine, SimulatedExecutor, solution,
  type Fact, type Member, type Mission, type Ready,
} from "../lib/coop/mission/index.ts";

const start = 1800000000000;
const split: Member[] = [1, 2].map(characterId => ({
  characterId, mapId: 40 + characterId, sceneGeneration: 1, viewId: `v${characterId}`, groupId: `g${characterId}`,
  source: { environment: "dev", characterId, workbench: characterId === 1 ? "A" : "B", runId: "r", instanceId: "i", sessionId: "s" },
}));
const gathered = split.map(v => ({ ...v, mapId: 99, sceneGeneration: 2, groupId: "team", viewId: `joined${v.characterId}`,
  scene: { sceneId: "c3", world: "w", channel: 3, instanceEvidence: "fixture", expiresAt: start + 5000 } }));
const spec = { missionId: "m1", partyRef: "P", partyId: 7, rosterVersion: 1, stageId: "puzzle",
  required: [1, 2], subjects: ["red", "blue"], members: split };

function clue(m: Mission, id: number, subject: string, value: number, sequence = 1, observedAt = start): Fact {
  const member = m.members[id - 1];
  return { v: 1, messageId: `fact${sequence}`, source: member.source!, sequence, context: contextFor(m, member),
    observedAt, expiresAt: observedAt + 3000, payload: { kind: "puzzle.clue", basis: "direct", subject, value,
      mapId: member.mapId, sceneGeneration: member.sceneGeneration } };
}
function position(m: Mission, id: number, ready = true, sequence = 1, observedAt = start): Ready {
  const member = m.members[id - 1];
  return { v: 1, messageId: `pos${sequence}`, source: member.source!, sequence, context: contextFor(m, member),
    observedAt, expiresAt: observedAt + 500, payload: { barrierId: "puzzle", ready,
      mapId: member.mapId, sceneGeneration: member.sceneGeneration } };
}
function share(e: MissionEngine, m: Mission, fact: Fact) {
  return e.promote(e.fact(m, fact), fact.source, fact.messageId);
}
function gather(e: MissionEngine, m: Mission, red = 3) {
  m = share(e, m, clue(m, 1, "red", red));
  m = share(e, m, clue(m, 2, "blue", 7));
  m = e.regroup(m, gathered);
  m = e.ready(m, position(m, 1));
  return e.ready(m, position(m, 2));
}

test("m1/puzzle/2: red=3 blue=7, A steps off and returns; one competing grant, one call after lost reply", t => {
  const dir = mkdtempSync(join(tmpdir(), "barrier-"));
  const clock = () => start;
  const open = () => new MissionEngine(join(dir, "mission.sqlite"), "dev", clock);
  const recipient = () => new SimulatedExecutor(join(dir, "recipient.sqlite"), clock);
  let e = open(), local = recipient();
  t.after(() => { e.close(); local.close(); rmSync(dir, { recursive: true }); });
  let m = gather(e, e.retry(e.start(e.create(spec), split)));
  assert.deepEqual([m.missionId, m.stageId, m.attempt, solution(m, start)], ["m1", "puzzle", 2, [3, 7]]);
  const deadline = start + 400;
  m = e.ready(m, position(m, 1, false, 2));
  assert.equal(barrierOpen(m, start), false);
  assert.throws(() => e.claim(m, 1, [3, 7], deadline), /not_ready/);
  assert.throws(() => e.ready(m, position(m, 1)), /stale_sequence/);
  m = e.ready(m, position(m, 1, true, 3));
  const competing = m;
  m = e.claim(m, 1, [3, 7], deadline);
  assert.throws(() => e.claim(competing, 2, [3, 7], deadline), /version_conflict/);
  assert.throws(() => e.claim(m, 2, [3, 7], deadline), /occupied/);
  const { token, operationId } = m.permit!;
  assert.throws(() => e.submit(m, 2, token), /stale_permit/);
  m = e.submit(m, 1, token);
  const op = m.operations[0];
  assert.equal(op.operationId, operationId);
  assert.equal(local.submit(op), true);
  e.close(); local.close();
  e = open(); local = recipient();
  m = e.read("m1");
  assert.deepEqual([m.status, m.operations[0].result, m.operations[0].operationId, m.permit],
    ["reconciling", "unknown", operationId, undefined]);
  assert.throws(() => e.retry(m), /RECONCILE/);
  assert.throws(() => e.start(m, gathered), /RECONCILE/);
  assert.throws(() => e.finish(m, "cancelled"), /RECONCILE/);
  assert.equal(local.submit(op), false);
  assert.equal(local.count(op), 1);
  assert.throws(() => e.resolve(m, operationId, "success", { observedAt: start - 1, basis: "old" }), /missing_evidence/);
  const proof = { observedAt: start, basis: "stage changed" };
  m = e.resolve(m, operationId, "success", proof);
  assert.throws(() => e.resolve(m, operationId, "failure", proof), /stale_operation/);
  m = e.finish(e.start(m, gathered), "completed");
  e.close(); e = open();
  assert.deepEqual(e.read("m1"), m);
  assert.equal(local.count(op), 1);
});

test("source-local evidence needs explicit promotion; contradictory clues block until expiry", t => {
  let now = start;
  const e = new MissionEngine(":memory:", "dev", () => now);
  t.after(() => e.close());
  let m = e.start(e.create(spec), split);
  const a = clue(m, 1, "red", 3);
  const b = { ...clue(m, 2, "red", 9), expiresAt: start + 99 };
  m = e.fact(e.fact(m, a), b);
  assert.deepEqual(m.facts.map(f => [f.context.sceneId, f.payload.value]), [["v1", 3], ["v2", 9]]);
  assert.throws(() => solution(m, now), /missing_fact/);
  m = e.promote(e.promote(m, a.source, a.messageId), b.source, b.messageId);
  m = share(e, m, clue(m, 2, "blue", 7, 2));
  const inferred = clue(m, 1, "red", 8, 2);
  inferred.payload.basis = "inferred";
  m = e.fact(m, inferred);
  assert.throws(() => e.promote(m, inferred.source, inferred.messageId), /not_shareable/);
  m = e.regroup(m, gathered);
  m = e.ready(e.ready(m, position(m, 1)), position(m, 2));
  assert.throws(() => e.claim(m, 1, [3, 7], now + 100), /conflicting_facts/);
  now += 99;
  assert.deepEqual(solution(m, now), [3, 7]);
  assert.throws(() => e.claim(m, 1, [9, 7], now + 100), /wrong_answer/);
  m = e.claim(m, 1, [3, 7], now + 100);
  const first = m.permit!;
  now += 100;
  assert.throws(() => e.submit(m, 1, first.token), /stale_permit/);
  m = e.claim(m, 2, [3, 7], now + 100);
  assert.ok(m.permit!.token > first.token);
  assert.throws(() => e.release(m, 1, first.token), /stale_permit/);
  const second = m.permit!;
  m = e.ready(m, position(m, 1, false, 2, now));
  assert.throws(() => e.submit(m, 2, second.token), /stale_permit/);
  now = start + 500;
  m = e.ready(m, position(m, 1, true, 3, now));
  assert.equal(barrierOpen(m, now), false);
  assert.throws(() => e.claim(m, 2, [3, 7], now + 500), /not_ready/);
  assert.throws(() => e.ready(m, position(m, 2)), /expired/);
  now = start + 3000;
  assert.throws(() => solution(m, now), /missing_fact/);
});

test("disconnect, re-entry and restart before submission invalidate old permits, not the tried set", t => {
  const dir = mkdtempSync(join(tmpdir(), "pre-submit-"));
  const open = () => new MissionEngine(join(dir, "db"), "dev", () => start);
  let e = open();
  t.after(() => { e.close(); rmSync(dir, { recursive: true }); });
  let m = gather(e, e.start(e.create(spec), split));
  m = e.claim(m, 1, [3, 7], start + 1000);
  const stale = m.permit!;
  assert.equal(stale.expiresAt, start + 500);
  e.close(); e = open();
  m = e.read("m1");
  assert.equal(m.operations.length, 0);
  assert.throws(() => e.submit(m, 1, stale.token), /stale_permit/);
  m = e.start(m, split);
  m = gather(e, m);
  m = e.pause(m);
  assert.equal(barrierOpen(m, start), false);
  m = e.start(e.reconcile(m), gathered);
  assert.equal(barrierOpen(m, start), false);
  const oldReady = position(m, 1);
  m = e.ready(e.ready(m, oldReady), position(m, 2));
  m = e.claim(m, 1, [3, 7], start + 500);
  m = e.submit(m, 1, m.permit!.token);
  const id = m.operations[0].operationId;
  const rejected = { observedAt: start, basis: "observed rejection" };
  m = e.resolve(m, id, "failure", rejected);
  m = e.retry(e.start(m, split));
  assert.throws(() => e.ready(m, oldReady), /stale_attempt/);
  assert.throws(() => e.resolve(m, id, "success", rejected), /stale_operation/);
  m = gather(e, m);
  assert.throws(() => e.claim(m, 1, [3, 7], start + 100), /already_tried/);
  m = gather(e, e.retry(m), 4);
  m = e.claim(m, 1, [4, 7], start + 100);
  m = e.regroup(m, split);
  assert.equal(m.permit, undefined);
  assert.equal(m.readiness.length, 0);
  assert.equal(m.operations.length, 1);
});

test("a bot can witness a human at the same scene, not claim for them or report another bot's readiness", t => {
  const e = new MissionEngine(":memory:", "dev", () => start);
  t.after(() => e.close());
  const members = [...gathered, { ...gathered[0], characterId: 3, source: undefined, viewId: "guest" }];
  let m = e.start(e.create({ ...spec, members, required: [1, 2, 3], subjects: [] }), members);
  m = e.ready(m, position(m, 1));
  assert.throws(() => e.ready(m, position(m, 1, true, 2), 2), /invalid_witness/);
  m = e.ready(m, position(m, 2));
  assert.equal(barrierOpen(m, start), false);
  m = e.ready(m, position(m, 1, true, 2), 3);
  assert.equal(barrierOpen(m, start), true);
  assert.throws(() => e.claim(m, 3, [], start + 10), /invalid_owner/);
  m = e.claim(m, 1, [], start + 10);
  m = e.ready(m, position(m, 1, false, 3), 3);
  assert.equal(m.permit, undefined);
  assert.equal(barrierOpen(m, start), false);
});

test("matching local map and generation do not prove a shared scene; re-entry and expiry fence the grant", t => {
  let now = start;
  const e = new MissionEngine(":memory:", "dev", () => now);
  t.after(() => e.close());
  const views = gathered.map(member => ({ ...member, scene: undefined }));
  let m = e.start(e.create({ ...spec, members: views, subjects: [] }), views);
  const local = position(m, 1);
  m = e.ready(e.ready(m, local), position(m, 2));
  assert.equal(barrierOpen(m, now), false);
  m = e.regroup(m, gathered);
  assert.throws(() => e.ready(m, local), /identity_mismatch/);
  m = e.ready(e.ready(m, position(m, 1)), position(m, 2));
  m = e.claim(m, 1, [], now + 100);
  m = e.release(m, 1, m.permit!.token);
  m = e.claim(m, 2, [], now + 100);
  now += 100;
  assert.equal(e.read(m.missionId).permit, undefined);
  const stale = position(m, 1, true, 2, now);
  const reentered = gathered.map(member => ({ ...member, sceneGeneration: 3, scene: { ...member.scene, sceneId: "c4" } }));
  m = e.regroup(m, reentered);
  assert.throws(() => e.ready(m, stale), /identity_mismatch/);
  assert.equal(barrierOpen(m, now), false);
});
