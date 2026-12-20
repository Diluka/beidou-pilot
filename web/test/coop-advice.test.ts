import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
import { Worker } from "node:worker_threads";
import { candidate, sharedAdvice } from "../lib/coop/advice.ts";
import { validateEvent, type BotSource, type CoopMessage } from "../lib/coop/protocol.ts";
import { createRuntime } from "../lib/coop/runtime.ts";

type State = CoopMessage<"state.update">;
const now = 1_800_000_000_000;
function state(id: number, sequence = 1, changes: Partial<State["payload"]["coordination"]> = {}): State {
  return {
    v: 1, sequence, messageId: `state-s${id}-${sequence}`, context: {}, observedAt: now, expiresAt: now + 2500,
    source: { environment: "dev", workbench: `B${id}`, runId: `r${id}`, instanceId: `i${id}`, characterId: id, sessionId: `s${id}` },
    payload: { mapId: 42, sceneGeneration: id, x: id, y: 0, coordination: {
      schema: 2, sample_seq: sequence, character_id: id, request_id: `hunt${id}`, goal_id: `g${id}`,
      eligible: true, policy: "auto", party_status: "joined", party_id: 7, party_generation: id,
      party_member_ids: [1, 2, 3], players_complete: true, visible_ids: [1, 2, 3].filter(n => n !== id),
      terrain_left: -100, terrain_right: 100, applied: null, ...changes,
    } },
  };
}

async function fixture(t: TestContext) {
  t.mock.timers.enable({ apis: ["Date"], now });
  const root = mkdtempSync(join(tmpdir(), "coop-advice-"));
  const previous = process.env.BEIDOU_REDIS_SOCKET;
  process.env.BEIDOU_REDIS_SOCKET = join(root, "offline.sock");
  const runtime = createRuntime(root);
  const worker = new Worker(new URL("../lib/fleet/worker.ts", import.meta.url), {
    workerData: { root, environment: "dev" }, env: { ...process.env, BEIDOU_WEB_SESSION_FILE: join(root, "session.json") },
  });
  t.after(async () => {
    runtime.close();
    await worker.terminate();
    if (previous === undefined) delete process.env.BEIDOU_REDIS_SOCKET;
    else process.env.BEIDOU_REDIS_SOCKET = previous;
    rmSync(root, { recursive: true, force: true });
  });
  const revoked = new Set<number>();
  runtime.attach({ serverId: "test", current: snapshot => !revoked.has(snapshot.source.characterId),
    send: () => assert.fail("建议不能触发分配"), close: async () => {} });
  runtime.addWorker("dev", worker);
  const hello = (source: BotSource) => runtime.onBot("session.hello", {
    v: 1, sequence: 1, messageId: "hello", context: {}, observedAt: now, source, payload: { capabilities: ["state.update"] },
  });
  for (const id of [1, 2, 3]) assert.deepEqual(await hello(state(id).source), { ok: true });
  function send(s: State) {
    const checked = validateEvent("state.update", s, { binding: s.source, now: Date.now() });
    assert.equal(checked.code, "accept");
    return runtime.onBot("state.update", s);
  }
  return { runtime, hello, send, revoked };
}

test("同图同队号不能跨环境、跨地形或让同一角色互相建议", () => {
  const self = candidate(state(1, 1, { terrain_version: "t1-12345678" }));
  assert(self);
  const remote = state(2);
  remote.source.environment = "live";
  const otherMap = state(2, 1, { terrain_version: "t1-23456789" });
  const same = state(1, 1, { visible_ids: [1, 2, 3] });
  same.source.workbench = "other";
  for (const item of [remote, otherMap, same]) {
    const observation = candidate(item);
    assert(observation);
    assert.equal(sharedAdvice(self, [{ observation }], now), undefined);
  }
});

test("仅在当前快照 ACK 中建议最近互见队友；同距按 CID，期限取双方较早者", async t => {
  const { send, revoked } = await fixture(t);
  const a = state(1), b = state(2), c = state(3, 1, { party_member_ids: [3, 2, 1] });
  b.payload.y = 10;
  c.observedAt -= 500;
  c.expiresAt -= 500;
  assert.deepEqual(await send(c), { ok: true });
  await send(b);
  assert.deepEqual(await send(a), { ok: true, advice: {
    kind: "shared", forMessage: a.messageId, peerId: 3, observedAt: now - 500, expiresAt: now + 2000,
  } });
  const moved = state(2, 2);
  moved.payload.x = -1;
  await send(moved);
  const next = state(1, 2);
  next.expiresAt = now + 1000;
  assert.deepEqual(await send(next), { ok: true, advice: {
    kind: "shared", forMessage: next.messageId, peerId: 2, observedAt: now, expiresAt: now + 1000,
  } });
  revoked.add(2);
  assert.equal((await send(state(1, 3))).advice?.peerId, 3);
  t.mock.timers.tick(2000);
  assert.deepEqual(await send(state(1, 4)), { ok: true });
});

test("失去资格立即覆盖旧证据，双方均须无硬约束，明确释放或到期才可再建议", async t => {
  const { send } = await fixture(t);
  const applied = { session_id: "s2", character_id: 2, request_id: "hunt2", goal_id: "g2", map_id: 42, scene_generation: 2,
    party_id: 7, party_generation: 2, epoch: "a".repeat(32), participants: "1,2", generation: 3, revision: 4,
    phase: "active", lease_until_ms: now + 8000, x_min: 0, x_max: 100, x_max_inclusive: true, assist_px: 20 };
  let seq = 1;
  await send(state(1));
  assert.equal((await send(state(2))).advice?.peerId, 1);
  const invalid: Partial<State["payload"]["coordination"]>[] = [
    { eligible: false }, { policy: "off" }, { request_id: null }, { goal_id: null }, { party_status: "none" },
    { party_id: 8 }, { party_generation: null }, { party_member_ids: [1, 2] }, { party_member_ids: [1, 2, 2] },
    { players_complete: false }, { visible_ids: [3] }, { visible_ids: [1, 1] }, { terrain_right: 99 },
    ...["hold", "active", "positioning", "rejected"].map(result => ({ applied: { ...applied, result } })),
  ];
  for (const change of invalid) {
    assert.deepEqual(await send(state(2, ++seq, change)), { ok: true });
    assert.deepEqual(await send(state(1, seq)), { ok: true });
  }
  for (const result of ["released", "expired"]) {
    assert.equal((await send(state(2, ++seq, { applied: { ...applied, result } }))).advice?.peerId, 1);
  }
  const rejected = { ...applied, result: "rejected", lease_until_ms: now - 1 };
  assert.equal((await send(state(2, ++seq, { applied: rejected, request_id: "new" }))).advice?.peerId, 1);
  const older = state(2, ++seq);
  older.observedAt--;
  older.expiresAt--;
  assert.deepEqual(await send(older), { ok: true });
  assert.deepEqual(await send(state(2, ++seq, { party_generation: 1 })), { ok: true });
  const away = state(2, ++seq);
  away.payload.mapId = 43;
  away.payload.sceneGeneration++;
  assert.deepEqual(await send(away), { ok: true });
  assert.deepEqual(await send(state(2, ++seq)), { ok: true }); // 旧场景，即使序号更大也不采用
  assert.deepEqual(await send(state(1, seq)), { ok: true });
});

test("断线、替代握手、退场清空证据；重连重发、乱序和旧身份不能恢复建议", async t => {
  const { runtime, hello, send } = await fixture(t);
  const b = state(2, 3);
  await send(b);
  assert.equal((await send(state(1))).advice?.peerId, 2);
  runtime.onDisconnect(b.source);
  assert.deepEqual(await send(state(1, 2)), { ok: true });
  await hello(b.source);
  assert.deepEqual(await send(b), { ok: true, code: "duplicate" });
  assert.deepEqual(await send(state(2, 2)), { ok: false, code: "stale_sequence" });
  assert.deepEqual(await send(state(1, 3)), { ok: true });
  assert.equal((await send(state(2, 4))).advice?.peerId, 1);
  const restarted = state(2);
  restarted.source.sessionId = "new";
  await hello(restarted.source);
  assert.deepEqual(await send(state(1, 4)), { ok: true });
  assert.deepEqual(await send(state(2, 5)), { ok: true });
  assert.equal((await send(restarted)).advice?.peerId, 1);
  await hello({ environment: "dev", workbench: "B2", runId: "r2" });
  assert.deepEqual(await send(state(1, 5)), { ok: true });
});
