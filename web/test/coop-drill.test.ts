import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
import { fileURLToPath } from "node:url";
import { barrierOpen, contextFor, MissionEngine, SimulatedExecutor, type Member } from "../lib/coop/mission/index.ts";
import { validateEvent, type SessionSource } from "../lib/coop/protocol.ts";
import { observe, type State } from "./drill/observe.ts";

const home = 100000000, away = 101000000;
const actors: SessionSource[] = [1, 2].map(id => ({
  environment: "dev", workbench: `test${id}`, runId: `r${id}`, instanceId: `i${id}`, characterId: id, sessionId: `s${id}`,
}));

test("入口在访问角色目录和 Docker 前拒绝非隔离请求", { skip: !existsSync("/bin/bash") }, () => {
  const script = fileURLToPath(new URL("../../tools/coop-drill/run.sh", import.meta.url));
  const env = { BEIDOU_REPOSITORY_ROOT: "/unavailable", BEIDOU_COOP_PREFIX: "fixture", BEIDOU_COOP_DEV_NET: "10.253.234" };
  for (const [args, overrides] of [
    [["dev/A", "dev/B"], {}],
    [["--isolated-dev", "live/A", "dev/B"], {}],
    [["--isolated-dev", "dev/A", "dev/A"], {}],
    [["--isolated-dev", "dev/A", "dev/B"], { BEIDOU_COOP_PREFIX: "beidou-coop" }],
    [["--isolated-dev", "dev/A", "dev/B"], { BEIDOU_COOP_DEV_NET: "10.251.241" }],
  ] as const) {
    const result = spawnSync("/bin/bash", [script, ...args], { env: { ...env, ...overrides, PATH: "", NODE_ENV: "test" } });
    assert.equal(result.status, 2, result.stderr?.toString());
    assert.doesNotMatch(result.stderr.toString(), /command not found|No such file/);
  }
});

// Synthetic non-Hunt pair. No account, registration, borrowed network or gameplay command.
function fixture(t: TestContext) {
  let now = 1_800_000_000_000, sequence = 0;
  const engine = new MissionEngine(":memory:", "dev", () => now);
  t.after(() => engine.close());
  const observer = observe(engine, actors.map(s => s.workbench), [], () => now);
  function sample(i: number, generation: number, mapId: number, x: number, visible: boolean): State {
    const source = actors[i];
    sequence++;
    return { v: 1, messageId: `s${sequence}`, sequence, context: {}, source, observedAt: now, expiresAt: now + 2500,
      payload: { mapId, sceneGeneration: generation, x, y: 20, coordination: {
        schema: 2, sample_seq: sequence, character_id: source.characterId, policy: "auto", eligible: false,
        party_status: "joined", party_id: 42, party_generation: i + 1, party_member_ids: i ? [1, 2] : [2, 1],
        visible_ids: visible ? [actors[1 - i].characterId] : [], players_complete: true,
      } } };
  }
  function send(s: State) {
    const verdict = validateEvent("state.update", s, { binding: actors[s.source.characterId - 1], now });
    assert.ok(verdict.ok);
    return observer.update(verdict.message);
  }
  const a = (x = 50, visible = true) => send(sample(0, 1, home, x, visible));
  const b = (generation = 3, map = home, y = 454) => {
    const current = sample(1, generation, map, 150, map === home);
    current.payload.y = y;
    return send(current);
  };
  const read = () => engine.read("m1");
  function assemble() {
    a();
    assert.equal(b(1)?.event, "formed");
    now += 100;
    assert.equal(b(2, away)?.event, "split");
    a(50, false);
    const split = b(2, away);
    assert.equal(split?.event, "split_confirmed");
    assert.deepEqual(split.members.map(m => m.group), ["A", "B"]);
    assert.notEqual(split.members[0].scene, split.members[1].scene);
    assert.deepEqual(read().facts.map(f => [f.payload.subject, f.payload.value, f.shared]), [["map", home, false], ["map", away, false]]);
    now += 100;
    // Real dev observation: B first appeared at y=392 and landed at y=454.
    assert.equal(b(3, home, 392)?.event, "scene_unverified");
    assert.equal(a()?.event, "assembly");
    assert.equal(a(), undefined);
    assert.equal(a(), undefined); // A alone cannot confirm B's first observed height.
    assert.equal(b(), undefined);
    assert.equal(a(), undefined);
    const frozen = b();
    assert.equal(frozen?.event, "stations_frozen");
    assert.equal(frozen.stations[1].y, 454);
    assert.equal(b(), undefined);
    const opened = a();
    assert.equal(opened?.event, "ready");
    assert.equal(opened.validUntil, now + 2500);
  }
  return { a, b, assemble, sample, read, observer, open: () => barrierOpen(read(), now), advance: () => { now += 2500; } };
}

test("dev 双端同一任务分图、集合、离位与再次集合；不继承 ready", t => {
  const d = fixture(t);
  d.assemble();
  assert.equal(d.open(), true);
  assert.equal(d.a(75)?.event, "A_left");
  assert.equal(d.open(), false);
  assert.equal(d.a(74)?.open, true);
  assert.equal(d.b(4, away)?.open, false);
  assert.equal(d.b(5)?.event, "assembly");
  assert.equal(d.read().readiness.length, 0);
  d.a();
  assert.equal(d.open(), false);
  assert.equal(d.b(5)?.open, true);
  d.advance();
  assert.equal(d.open(), false);
  assert.equal(d.a()?.event, "expired");
  assert.equal(d.read().operations.length, 0);
});

test("只接受本次 dev 双人名册；断开即暂停，换人不沿用任务", t => {
  const d = fixture(t);
  const untrusted = d.sample(0, 1, home, 50, true);
  d.observer.update({ ...untrusted, source: { ...actors[0], environment: "live" } });
  assert.equal(d.b(1), undefined);
  untrusted.payload.coordination.party_member_ids = [1, 3];
  assert.equal(d.observer.update(untrusted), undefined);
  d.observer.disconnect(actors[1].workbench);
  d.assemble();
  assert.equal(d.observer.disconnect(actors[0].workbench)?.open, false);
  assert.equal(d.read().status, "paused");
  const other = d.sample(0, 1, home, 50, true);
  other.source = { ...actors[0], characterId: 9 };
  other.payload.coordination.character_id = 9;
  assert.equal(d.observer.update(other)?.event, "identity_changed");
  assert.equal(d.read().status, "cancelled");
});

test("离线机关：矛盾、错误组合、同关重试、击退、提交后丢回执及冷启动复核", t => {
  const dir = mkdtempSync(join(tmpdir(), "coop-drill-"));
  let now = 1_800_000_000_000, sequence = 0;
  const clock = () => now;
  const open = () => new MissionEngine(join(dir, "mission.sqlite"), "dev", clock);
  const simulator = () => new SimulatedExecutor(join(dir, "recipient.sqlite"), clock);
  let engine = open(), executor = simulator();
  t.after(() => {
    executor.close();
    engine.close();
    rmSync(dir, { recursive: true });
  });
  const split: Member[] = actors.map((source, i) => ({ source, characterId: source.characterId,
    groupId: `g${i}`, viewId: `v${i}`, mapId: i ? away : home, sceneGeneration: 1 }));
  const together = split.map(member => ({ ...member, groupId: "pair", mapId: home, sceneGeneration: 2,
    scene: { sceneId: "s", world: "simulation", channel: 1, instanceEvidence: "fixture", expiresAt: now + 60000 } }));
  let m = engine.start(engine.create({ missionId: "m1", stageId: "puzzle", partyRef: "p1", partyId: 42,
    rosterVersion: 1, members: split, required: [1, 2], subjects: ["red", "blue"] }), split);

  function observation(i: number, ttl: number) {
    sequence++;
    return { v: 1 as const, messageId: `o${sequence}`, sequence, source: actors[i], context: contextFor(m, m.members[i]),
      observedAt: now, expiresAt: now + ttl };
  }
  function clue(i: number, subject: string, value: number, ttl = 30000) {
    const event = observation(i, ttl);
    const { mapId, sceneGeneration } = m.members[i];
    m = engine.fact(m, { ...event, payload: { kind: "puzzle.clue", subject, value, basis: "direct", mapId, sceneGeneration } });
    m = engine.promote(m, event.source, event.messageId);
  }
  function ready(i: number, value = true) {
    const event = { ...observation(i, 2500), payload: { barrierId: "puzzle", ready: value, mapId: home, sceneGeneration: 2 } };
    m = engine.ready(m, event);
    return event;
  }
  clue(0, "red", 3);
  clue(1, "blue", 5);
  clue(1, "red", 4, 100);
  m = engine.regroup(m, together);
  const old = ready(0);
  ready(1);
  assert.throws(() => engine.claim(m, 1, [3, 5], now + 500), /conflicting_facts/);
  assert.equal(m.operations.length, 0);
  now += 100;
  m = engine.claim(m, 1, [3, 5], now + 500);
  const firstToken = m.permit!.token;
  m = engine.submit(m, 1, firstToken);
  const wrong = m.operations[0];
  assert.equal(executor.submit(wrong), true);
  m = engine.resolve(m, wrong.operationId, "failure", { observedAt: now, basis: "fixture-rejected" });
  m = engine.retry(engine.start(m, together));
  assert.equal(m.attempt, 2);
  assert.throws(() => engine.ready(m, old), /stale_attempt/);
  assert.throws(() => engine.submit(m, 1, firstToken), /stale_permit/);
  assert.equal(barrierOpen(m, now), false);
  clue(0, "red", 3);
  clue(1, "blue", 7);
  ready(0);
  ready(1);
  assert.throws(() => engine.claim(m, 1, [3, 5], now + 500), /wrong_answer/);
  m = engine.claim(m, 1, [3, 7], now + 500);
  const revoked = m.permit!.token;
  ready(0, false);
  assert.throws(() => engine.submit(m, 1, revoked), /stale_permit/);
  ready(0);
  m = engine.claim(m, 1, [3, 7], now + 500);
  m = engine.submit(m, 1, m.permit!.token);
  const right = m.operations[1];
  assert.equal(executor.submit(right), true);
  executor.close(); // No ACK reaches the coordinator.
  engine.close();
  now += 50;
  engine = open();
  executor = simulator();
  m = engine.read("m1");
  assert.equal(m.status, "reconciling");
  assert.deepEqual(m.operations.map(op => [op.attempt, op.answer, op.result]), [[1, [3, 5], "failure"], [2, [3, 7], "unknown"]]);
  assert.equal(m.permit, undefined);
  assert.throws(() => engine.retry(m), /RECONCILE/);
  assert.throws(() => engine.start(m, together), /RECONCILE/);
  assert.equal(executor.count(right), 1);
  const result = { observedAt: now, basis: "fixture-stage-advanced" };
  m = engine.resolve(m, right.operationId, "success", result);
  assert.throws(() => engine.resolve(m, right.operationId, "success", result), /stale_operation/);
  assert.equal(engine.read("m1").operations[1].result, "success");
  assert.equal(executor.count(right), 1);
  t.diagnostic(`模拟 m1/puzzle/2 owner=${right.owner} operation=${right.operationId} calls=1 unknown → success`);
});
