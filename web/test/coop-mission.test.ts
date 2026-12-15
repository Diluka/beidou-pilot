import { test } from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { contextFor, MissionEngine, type Member, type Mission, type Plan } from "../lib/coop/mission/index.ts";
import type { CoopMessage } from "../lib/coop/protocol.ts";

const now = 1800000000000;
const members: Member[] = [1, 2].map(characterId => ({
  characterId, groupId: `g${characterId}`, viewId: `c${characterId}`, mapId: 42, sceneGeneration: 5,
  source: { environment: "dev", workbench: characterId === 1 ? "A" : "B", runId: "r", instanceId: "i",
    characterId, sessionId: `s${characterId}` },
}));
const spec = { missionId: "m1", stageId: "search", partyId: 7, partyRef: "P", rosterVersion: 1,
  members, required: [], subjects: [] };
function plan(m: Mission, member = m.members[0], revision = 1): Plan {
  const target = member.source!;
  return { v: 1, source: { environment: "dev", serverId: "test" }, target, context: contextFor(m, member),
    sequence: revision, messageId: `msg${revision}`, observedAt: now, expiresAt: now + 8000,
    payload: { assignmentId: `a${revision}`, assignment: {
      schema: 2, session_id: target.sessionId, character_id: target.characterId, request_id: "q", goal_id: "hunt",
      map_id: member.mapId, scene_generation: 5, party_id: 7, party_generation: 2, bot_id: `dev/${target.workbench}`,
      participants: "1,2", epoch: "1".repeat(32), generation: 1, revision, phase: "hold", issued_ms: now,
      lease_until_ms: now + 8000, x_min: 0, x_max: 100, x_max_inclusive: false, assist_px: 10,
    } } };
}
function receipt(p: Plan): CoopMessage<"assignment.result"> {
  return { ...p, source: p.target, payload: { ...p.payload, result: "accepted" } };
}

test("P m1/search/1: separate c1/c2 views, retry fences search/1; same number and map do not resurrect m1", t => {
  const engine = new MissionEngine(":memory:", "dev", () => now);
  t.after(() => engine.close());
  let m = engine.start(engine.create(spec), members);
  assert.deepEqual(m.members.map(v => [v.groupId, contextFor(m, v).sceneId, v.scene]),
    [["g1", "c1", undefined], ["g2", "c2", undefined]]);
  assert.throws(() => engine.regroup(m, [members[0], { ...members[1], viewId: "c1" }]), /invalid_roster/);
  const both = members.map(v => ({ ...v, scene: { sceneId: "shared", expiresAt: now + 500, world: "w",
    channel: 1, instanceEvidence: "shared-observation" } }));
  assert.throws(() => engine.regroup(m, [both[0], { ...both[1], mapId: 43 }]), /invalid_scene/);
  const first = plan(m);
  m = engine.assign(m, [first]);
  const stale = m;
  m = engine.retry(m);
  assert.deepEqual([m.version, m.attempt, m.assignments.length], [4, 2, 0]);
  assert.throws(() => engine.retry(stale), /version_conflict/);
  assert.throws(() => engine.result(m, receipt(first)), /stale_attempt/);
  assert.throws(() => engine.assign(m, [first]), /stale_attempt/);
  m = engine.regroup(m, [members[0], { ...members[1], mapId: 53, sceneGeneration: 6, viewId: "c3" }]);
  assert.equal(m.status, "running");
  assert.equal(m.missionId, "m1");
  m = engine.advance(m, "return", [], [1, 2]);
  assert.equal(m.attempt, 1);
  assert.throws(() => engine.advance(m, "search", [], []), /reused_stage/);
  m = engine.finish(m, "completed");
  assert.throws(() => engine.result(m, receipt(first)), /terminal_mission/);
  const second = engine.start(engine.create({ ...spec, missionId: "m2" }), members);
  assert.deepEqual([second.status, second.attempt, second.operations.length, second.token], ["running", 1, 0, 0]);
  const rebuilt = engine.create({ ...spec, missionId: "m3", partyRef: "P2" });
  assert.equal(rebuilt.partyId, second.partyId);
  assert.throws(() => engine.assign(second, [{ ...plan(second), context: { ...contextFor(second, members[0]), partyRef: "P2" } }]), /identity_mismatch/);
});

test("roster, session and plan revisions are independent; one active assignment per character", t => {
  const e = new MissionEngine(":memory:", "dev", () => now);
  t.after(() => e.close());
  let m = e.start(e.create(spec), members);
  const p = plan(m);
  m = e.assign(m, [p]);
  const other = e.start(e.create({ ...spec, missionId: "other" }), members);
  assert.throws(() => e.assign(other, [plan(other)]), /already_assigned/);
  m = e.regroup(m, [...members].reverse());
  assert.deepEqual(m.assignments, [p]);
  m = e.assign(m, [plan(m, members[0], 2)]);
  assert.throws(() => e.assign(m, [p]), /stale_assignment/);
  assert.throws(() => e.result(m, receipt(p)), /stale_assignment/);
  const ack = receipt(m.outbox[0]);
  m = e.result(m, ack);
  assert.equal(m.outbox.length, 0);
  assert.throws(() => e.result(m, ack), /stale_assignment/);
  const human: Member = { characterId: 3, mapId: 42, groupId: "g2", viewId: "c3", sceneGeneration: 5 };
  const joined = [...members, human];
  assert.throws(() => e.regroup(m, joined), /stale_roster/);
  m = e.regroup(m, joined, 2, [1, 3]);
  assert.equal(m.status, "paused");
  assert.equal(m.assignments.length, 0);
  assert.throws(() => e.start(m, joined), /invalid_transition/);
  m = e.start(e.reconcile(m), joined);
  const forged = plan(m, { ...human, source: { ...members[0].source!, characterId: 3 } });
  assert.throws(() => e.assign(m, [forged]), /identity_mismatch/);
  m = e.regroup(m, members, 3, []);
  m = e.start(e.reconcile(m), members);
  const before = plan(m);
  const replacement = [{ ...members[0], source: { ...members[0].source!, instanceId: "new" } }, members[1]];
  m = e.regroup(m, replacement);
  assert.equal(m.status, "paused");
  m = e.start(e.reconcile(m), replacement);
  assert.throws(() => e.assign(m, [before]), /identity_mismatch/);
  assert.throws(() => e.assign(m, [{ ...before, target: { ...before.target, environment: "live" } }]), /identity_mismatch/);
  assert.equal(e.assign(m, [plan(m)]).outbox.length, 1);
});

test("SQLite cannot dispatch after write failure; cache loss and restart require fresh verification", async t => {
  const dir = mkdtempSync(join(tmpdir(), "missions-"));
  const file = join(dir, "checkpoint.sqlite");
  let e = new MissionEngine(file, "dev", () => now);
  const live = new MissionEngine(file, "live", () => now);
  const db = new DatabaseSync(file);
  t.after(() => { db.close(); live.close(); e.close(); rmSync(dir, { recursive: true }); });
  const liveMembers = members.map(v => ({ ...v, source: { ...v.source!, environment: "live" as const } }));
  const untouched = live.create({ ...spec, members: liveMembers });
  let m = e.start(e.create(spec), members);
  assert.throws(() => live.retry(m), /identity_mismatch/);
  db.exec("CREATE TRIGGER fail BEFORE UPDATE ON missions BEGIN SELECT RAISE(ABORT, 'disk full'); END");
  assert.throws(() => e.assign(m, [plan(m)]), /disk full/);
  assert.deepEqual(e.read("m1"), m);
  db.exec("DROP TRIGGER fail");
  m = e.retry(m);
  m = e.assign(m, [plan(m)]);
  assert.deepEqual(e.read("m1").outbox, m.outbox);
  const cache = new Map<string, string>();
  const store = { async set(env: string, key: string, value: string) { cache.set(`${env}:${key}`, value); } };
  await e.project("m1", store);
  assert.equal(JSON.parse(cache.get("dev:missions:m1:state")!).attempt, 2);
  cache.clear();
  assert.deepEqual(e.read("m1"), m);
  e.close();
  e = new MissionEngine(file, "dev", () => now);
  const recovered = e.read("m1");
  assert.deepEqual([recovered.status, recovered.attempt, recovered.outbox.length], ["reconciling", 2, 0]);
  assert.throws(() => e.assign(recovered, [plan(recovered)]), /not_running/);
  assert.equal(e.start(recovered, members).assignments.length, 0);
  assert.deepEqual(live.read("m1"), untouched);
});
