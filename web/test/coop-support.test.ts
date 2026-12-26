import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import type { IncomingMessage } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test, { type TestContext } from "node:test";
import { Worker } from "node:worker_threads";
import { authenticateBot } from "../lib/coop/bindings.ts";
import type { FleetInput } from "../lib/coop/dispatch.ts";
import { validateEvent, type BotSource, type CoopMessage } from "../lib/coop/protocol.ts";
import { createRuntime } from "../lib/coop/runtime.ts";
import type { SupportVisible } from "../lib/coop/support.ts";

type State = CoopMessage<"state.update">;
const now = 1_800_000_000_000;
const resources = { hp: 10, max_hp: 20, mp: 0, max_mp: 0 };
const buff = { stat: "Speed_1", disease: false, value: -2147483648, source: -1, remaining_ms: 2147483647 };
function state(id: number, sequence = 1, change: Partial<State["payload"]["coordination"]> = {}): State {
  return {
    v: 1, sequence, messageId: `state-s${id}-${sequence}`, context: {}, observedAt: now, expiresAt: now + 2500,
    source: { environment: "dev", workbench: `B${id}`, runId: `r${id}`, instanceId: `i${id}`, characterId: id, sessionId: `s${id}` },
    payload: { mapId: 42, sceneGeneration: id, x: id, y: 0, support: { activity: "idle" }, coordination: {
      schema: 2, sample_seq: sequence, character_id: id, eligible: false, policy: "auto", party_status: "joined",
      party_id: 7, party_generation: id, party_member_ids: [1, 2], players_complete: true, visible_ids: [3 - id], ...change,
    } },
  };
}

test("support 区分未知、实测空和不同类别的同名状态；只接受有界完整读数", () => {
  const sample = state(1);
  const check = (support: unknown) => validateEvent("state.update", { ...sample, payload: { ...sample.payload, support } },
    { binding: sample.source, now }).code;
  const states = Array.from({ length: 32 }, (_, i) => ({ ...buff, stat: `buff${i}` }));
  for (const data of [{}, resources, { states: [] }, { states }, { states: [buff, { ...buff, disease: true }] }]) {
    assert.equal(check({ activity: "busy", ...data }), "accept");
  }
  const injured = { activity: "hunt", ...resources, pressure: true };
  assert.equal(check(injured), "accept");
  for (const data of [null, {}, { activity: "other" }, { activity: "idle", cast: true }, { activity: "hunt", hp: 1 },
    { activity: "hunt", pressure: true }, { ...injured, hp: 20 }, { ...injured, activity: "idle" }, { ...injured, activity: "busy" },
    ...[false, 1, "true", null].map(pressure => ({ ...injured, pressure })),
    ...[{ hp: 0 }, { hp: 21 }, { max_hp: 2147483648 }, { mp: -1 }, { mp: 1 }, { mp: 0.5 }, { max_mp: null }]
      .map(change => ({ activity: "idle", ...resources, ...change })),
    ...[null, {}, [buff, buff], [...states, buff], ...[{ stat: "1" }, { stat: "A".repeat(49) }, { stat: "x-y" },
      { disease: 1 }, { source: -2147483649 }, { value: null }, { remaining_ms: -1 }, { extra: 0 }]
      .map(change => [{ ...buff, ...change }])].map(states => ({ activity: "idle", states }))]) {
    assert.equal(check(data), "invalid_payload", JSON.stringify(data));
  }
});

const terrain = "t1-abcdef01";
function fieldState(id: number, sequence = 1, version = terrain) {
  const sample = state(id, sequence, { terrain_version: version, platform_version: 1 });
  sample.payload.battlefield = { terrain: version, complete: id === 1, platform: id, rows: [[-1, 1, id], [id, 1, 3]] };
  return sample;
}

test("战场只接受同地形的有界原始分组，缺失和实测空列表含义不同", () => {
  const sample = fieldState(1);
  const check = (battlefield: unknown, payload = sample.payload) => validateEvent("state.update",
    { ...sample, payload: { ...payload, battlefield } }, { binding: sample.source, now }).code;
  const field = sample.payload.battlefield!;
  const rows = Array.from({ length: 96 }, (_, i) => [65535, 9_999_999 - i, 1]);
  for (const values of [[], rows, [[0, 1, 512]], [[-1, 1, 1], [0, 1, 1], [65535, 9_999_999, 510]]]) {
    assert.equal(check({ ...field, rows: values, platform: 0, complete: false }), "accept");
  }
  assert.equal(check(field, state(1).payload), "invalid_payload");
  const unsupported = fieldState(1);
  delete unsupported.payload.support;
  assert.equal(check(field, unsupported.payload), "invalid_payload");
  for (const value of [null, {}, { ...field, extra: 1 }, { ...field, complete: 1 }, { ...field, terrain: "t1-abcdef02" },
    ...[-1, 65536, 0.5, null].map(platform => ({ ...field, platform })),
    ...[null, {}, [null], [...rows, [1, 1, 1]], [[1, 1, 1], [1, 1, 2]], [[0, 2, 512], [1, 2, 1]],
      ...[[1, 2], [1, 2, 3, 4], [-2, 1, 1], [65536, 1, 1], [false, 1, 1], [0, 0, 1], [0, 10_000_000, 1],
        [0, 1.5, 1], [0, 1, 0], [0, 1, 513], [0, 1, 1.5]].map(row => [row])].map(rows => ({ ...field, rows }))]) {
    assert.equal(check(value), "invalid_payload", JSON.stringify(value));
  }
  const upper = fieldState(1, 1, "t1-ABCDEF01");
  assert.equal(check(upper.payload.battlefield, upper.payload), "invalid_payload");
});

function intentState(id: number, sequence = 1) {
  const sample = fieldState(id, sequence);
  const ids = { request_id: `hunt:${id}-A`, goal_id: `goal_${id}` };
  sample.payload.support = { activity: "hunt" };
  sample.payload.coordination = { ...sample.payload.coordination, ...ids, eligible: true };
  sample.payload.intent = { ...ids, version: 1, phase: "travel", platform: 256, left: -32768, right: -32368,
    eta_ms: 60000, damage: 15, heal: 0 };
  return sample;
}

test("意向须绑定本轮自动狩猎与战场，严格限制区域、阶段、预计时间和贡献", () => {
  const sample = intentState(1);
  const { coordination, intent } = sample.payload;
  const check = (value: unknown, change = {}, context = {}) => validateEvent("state.update", {
    ...sample, payload: { ...sample.payload, intent: value, coordination: { ...coordination, ...context }, ...change },
  }, { binding: sample.source, now }).code;
  assert.equal(check(intent), "accept");
  const arrived = { ...intent, phase: "arrived", platform: 1, eta_ms: 0, version: 2147483647,
    left: 32767, right: 32767, damage: 0, heal: 1 };
  assert.equal(check(arrived), "accept");
  for (const name of ["request_id", "goal_id"]) {
    for (const key of ["a", "A".repeat(128)]) {
      const ids = { [name]: key };
      assert.equal(check({ ...intent, ...ids }, {}, ids), "accept");
    }
    for (const key of ["a.a", "x".repeat(129), "中文", "", null]) {
      const ids = { [name]: key };
      assert.equal(check({ ...intent, ...ids }, {}, ids), "invalid_payload");
    }
  }
  const noField = { ...sample.payload };
  delete noField.battlefield;
  assert.equal(validateEvent("state.update", { ...sample, payload: noField }, { binding: sample.source, now }).code, "invalid_payload");
  for (const activity of ["idle", "busy"]) assert.equal(check(intent, { support: { activity } }), "invalid_payload");
  for (const context of [{ policy: "off" }, { eligible: false }, { request_id: "other" }, { goal_id: null }]) {
    assert.equal(check(intent, {}, context), "invalid_payload");
  }
  for (const value of [null, {}, { ...arrived, platform: 2 }, { ...arrived, eta_ms: 1 },
    ...[{ extra: 1 }, { version: 0 }, { version: 2147483648 }, { platform: 0 }, { platform: 257 },
      { left: -32769, right: -32769 }, { left: 32768, right: 32768 }, { right: -32367 }, { left: 1, right: 0 },
      { phase: "stop" }, { eta_ms: 0 }, { eta_ms: 60001 }, { damage: -1 }, { damage: 16 }, { damage: 0 },
      { heal: -1 }, { heal: 2 }, ...["version", "platform", "left", "right", "eta_ms", "damage", "heal"]
        .flatMap(key => [{ [key]: 0.5 }, { [key]: true }])].map(change => ({ ...intent, ...change }))]) {
    assert.equal(check(value), "invalid_payload", JSON.stringify(value));
  }
});

async function fixture(t: TestContext, first?: SupportVisible) {
  t.mock.timers.enable({ apis: ["Date"], now });
  const root = mkdtempSync(join(tmpdir(), "coop-support-"));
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
  t.mock.method(worker, "postMessage", (input: FleetInput) => {
    if (input.event === "state.update") {
      assert(!("support" in input.message.payload));
      assert(!("battlefield" in input.message.payload));
      assert(!("intent" in input.message.payload));
    }
  });
  const latest = new Map<number, number[] | undefined>();
  runtime.attach({ serverId: "test", current: s => s.payload.coordination.eligible,
    supportVisible(s, time) {
      if (first && s.source.characterId === 1) return first(s, time);
      const ids = latest.has(s.source.characterId) ? latest.get(s.source.characterId) : s.payload.coordination.visible_ids;
      if (ids) return { advanced: false, battlefield: !!s.payload.battlefield, intent: !!s.payload.intent,
        sees: id => ids.filter(n => n === id).length === 1 };
    },
    send: () => assert.fail("支援观察不能产生分配"), close: async () => {} });
  runtime.addWorker("dev", worker);
  runtime.addWorker("live", worker);
  const hello = (source: BotSource) => runtime.onBot("session.hello", {
    v: 1, sequence: 1, messageId: "hello", context: {}, observedAt: now, source, payload: { capabilities: ["state.update"] },
  });
  for (const id of [1, 2]) assert.deepEqual(await hello(state(id).source), { ok: true });
  function send(s: State) {
    assert.equal(validateEvent("state.update", s, { binding: s.source, now: Date.now() }).code, "accept");
    return runtime.onBot("state.update", s);
  }
  return { runtime, hello, send, latest };
}

test("战场双向转发各自原观察，任一方缺失或地形冲突仅保留支援", async t => {
  const { send } = await fixture(t);
  const peer = fieldState(2);
  peer.observedAt -= 200;
  peer.expiresAt -= 200;
  await send(peer);
  const self = fieldState(1);
  const reply = await send(self);
  assert.deepEqual(reply.support?.peers, [peer]);
  assert.equal(validateEvent("state.update", reply.support?.peers[0], { binding: peer.source, now }).code, "accept");
  assert.deepEqual((await send(fieldState(2, 2))).support?.peers, [self]);
  assert.deepEqual((await send(fieldState(1, 2, "t1-00000000"))).support?.peers, [state(2, 2)]);
  assert.deepEqual((await send(state(1, 3))).support?.peers, [state(2, 2)]);
  assert.deepEqual((await send(fieldState(2, 3))).support?.peers, [state(1, 3)]);
  const away = fieldState(1, 4);
  away.payload.mapId++;
  away.payload.sceneGeneration++;
  await send(away);
  assert.deepEqual((await send(fieldState(2, 4))).support?.peers, []);
  await send(fieldState(1, 5)); // 旧的同图代次不能恢复战场。
  assert.deepEqual((await send(fieldState(2, 5))).support?.peers, []);
  const back = fieldState(1, 6);
  back.payload.sceneGeneration += 2;
  back.expiresAt = now + 500;
  assert.deepEqual((await send(back)).support?.peers, [state(2, 5)]); // 重入方不能收到离场前的旧战场。
  assert.deepEqual((await send(fieldState(2, 6))).support?.peers, [back]);
  t.mock.timers.tick(500);
  assert.deepEqual((await send(fieldState(2, 7))).support?.peers, []);
});

test("意向只随同场互见战场转发；撤销后旧轮、重连补传和过期均不能恢复", async t => {
  const { send, hello, runtime, latest } = await fixture(t);
  const first = intentState(2);
  await send(first);
  assert.deepEqual((await send(fieldState(1))).support?.peers, [first]);
  const supportOnly = state(2, 1, { eligible: true });
  supportOnly.payload.support = { activity: "hunt" };
  assert.deepEqual((await send(fieldState(1, 2, "t1-00000000"))).support?.peers, [supportOnly]);
  latest.set(2, []);
  assert.deepEqual((await send(fieldState(1, 3))).support?.peers, []);
  latest.clear();
  const cancel = intentState(2, 2);
  delete cancel.payload.intent;
  await send(cancel);
  assert.equal((await send(first)).code, "stale_sequence");
  const fieldOnly = fieldState(2, 2);
  fieldOnly.payload.support = { activity: "hunt" };
  fieldOnly.payload.coordination.eligible = true;
  assert.deepEqual((await send(fieldState(1, 4))).support?.peers, [fieldOnly]);
  const next = intentState(2, 3);
  await send(next);
  runtime.onDisconnect(next.source);
  await hello(next.source);
  assert.equal((await send(next)).code, "duplicate");
  assert.deepEqual((await send(fieldState(1, 5))).support?.peers, []);
  const fresh = intentState(2, 4);
  fresh.expiresAt = now + 100;
  await send(fresh);
  assert.deepEqual((await send(fieldState(1, 6))).support?.peers, [fresh]);
  const away = fieldState(1, 7);
  away.payload.mapId++;
  away.payload.sceneGeneration++;
  assert.deepEqual((await send(away)).support?.peers, []);
  const back = fieldState(1, 8);
  back.payload.sceneGeneration += 2;
  const oldSupport = state(2, 4, { eligible: true });
  oldSupport.payload.support = { activity: "hunt" };
  oldSupport.expiresAt = fresh.expiresAt;
  assert.deepEqual((await send(back)).support?.peers, [oldSupport]);
  t.mock.timers.tick(100);
  const after = fieldState(1, 9);
  after.payload.sceneGeneration = back.payload.sceneGeneration;
  assert.deepEqual((await send(after)).support?.peers, []);
});

test("非 Hunt 和分区中保留对端原观察；旧端不收支援，符合条件时建议与支援共存", async t => {
  const { send } = await fixture(t);
  const b = state(2, 1, { party_member_ids: [2, 1] });
  b.observedAt -= 500;
  b.expiresAt -= 500;
  b.payload.support = { activity: "busy", ...resources, states: [buff] };
  assert.deepEqual(await send(b), { ok: true, support: { forMessage: b.messageId, peers: [] } });
  const a = state(1);
  assert.deepEqual(await send(a), { ok: true, support: { forMessage: a.messageId, peers: [b] } });
  const hunt = { eligible: true, request_id: "hunt", goal_id: "g", terrain_left: 0, terrain_right: 100 };
  const active = state(2, 2, { ...hunt, applied: { session_id: "s2", character_id: 2, request_id: "hunt", goal_id: "g",
    map_id: 42, scene_generation: 2, party_id: 6, party_generation: 1, epoch: "a".repeat(32), participants: "2,3",
    generation: 3, revision: 4, phase: "active", result: "active", lease_until_ms: now + 8000,
    x_min: 0, x_max: 100, x_max_inclusive: true, assist_px: 20 } });
  active.payload.support = { activity: "hunt", ...resources, hp: 20, states: [] };
  await send(active);
  const next = state(1, 2, hunt);
  const projected = state(2, 2, { eligible: true });
  projected.payload.support = active.payload.support;
  const ack = await send(next);
  assert.deepEqual(ack, { ok: true, support: { forMessage: next.messageId, peers: [projected] } });
  assert.equal(validateEvent("state.update", ack.support?.peers[0], { binding: active.source, now }).code, "accept");
  assert.equal(active.payload.coordination.applied?.party_id, 6);
  const free = state(2, 3, hunt);
  const reply = await send(free);
  assert.equal(reply.advice?.peerId, 1);
  assert.deepEqual(reply.support, { forMessage: free.messageId, peers: [state(1, 2, { eligible: true })] });
  const legacy = state(1, 3);
  delete legacy.payload.support;
  assert.deepEqual(await send(legacy), { ok: true });
  assert.deepEqual((await send(state(2, 4))).support?.peers, []);
});

test("双方都要通过最新身份和互见复核；退队、名册不符、单向可见或策略关闭撤下旧状态", async t => {
  const { send, latest } = await fixture(t);
  let seq = 1;
  await send(state(1));
  await send(state(2));
  for (const id of [1, 2]) {
    for (const ids of [undefined, [], [3 - id, 3 - id]]) {
      latest.set(id, ids);
      assert.deepEqual((await send(state(1, ++seq))).support?.peers, []);
    }
    latest.clear();
  }
  const changes: Partial<State["payload"]["coordination"]>[] = [
    { policy: "off" }, { party_status: "none" }, { party_id: 8 }, { party_generation: null },
    { party_member_ids: [1, 2, 3] }, { party_member_ids: [1, 2, 2] }, { party_member_ids: [1] },
    { players_complete: false }, { visible_ids: [] }, { visible_ids: [1, 1] },
  ];
  for (const change of changes) {
    assert.deepEqual((await send(state(2, ++seq, change))).support?.peers, []);
    assert.deepEqual((await send(state(1, seq))).support?.peers, []);
  }
  const away = state(2, ++seq);
  away.payload.mapId++;
  away.payload.sceneGeneration++;
  await send(away);
  assert.deepEqual((await send(state(1, seq))).support?.peers, []);
  assert.deepEqual((await send(state(2, ++seq))).support?.peers, []);
  const back = state(2, ++seq);
  back.payload.sceneGeneration += 2;
  await send(back);
  assert.deepEqual((await send(state(1, seq))).support?.peers, [back]);
});

test("相同角色或会话冲突时双向拒绝，异区不可共享，六人只返回其余五人", async t => {
  const { send, hello, runtime } = await fixture(t);
  const remote = state(2);
  remote.source.environment = "live";
  await hello(remote.source);
  await send(remote);
  assert.deepEqual((await send(state(1))).support?.peers, []);
  await send(state(2));
  let seq = 1;
  for (const conflict of [{ characterId: 2 }, { sessionId: "s1" }]) {
    const duplicate = { ...state(3).source, ...conflict };
    await hello(duplicate);
    assert.deepEqual((await send(state(1, ++seq))).support?.peers, []);
    assert.deepEqual((await send(state(2, seq))).support?.peers, []);
    runtime.onDisconnect(duplicate);
  }
  const roster = [1, 2, 3, 4, 5, 6];
  const group = roster.map(id => state(id, seq + 1, { party_member_ids: roster, visible_ids: roster.filter(n => n !== id) }));
  for (const peer of group.slice(1)) {
    await hello(peer.source);
    await send(peer);
  }
  assert.deepEqual((await send(group[0])).support?.peers, group.slice(1));
});

test("断联、旧会话、回退代次和补传不续期；入场后只取新样本", async t => {
  const { send, hello, runtime } = await fixture(t);
  const b = state(2, 3);
  await send(b);
  runtime.onDisconnect(b.source);
  assert.deepEqual((await send(state(1))).support?.peers, []);
  await hello(b.source);
  assert.deepEqual(await send(b), { ok: true, code: "duplicate" });
  assert.deepEqual(await send(state(2, 2)), { ok: false, code: "stale_sequence" });
  assert.deepEqual((await send(state(1, 2))).support?.peers, []);
  await send(state(2, 4));
  await send(state(2, 5, { party_generation: 1 }));
  assert.deepEqual((await send(state(1, 3))).support?.peers, []);
  const delayed = state(2, 6);
  delayed.observedAt--;
  delayed.expiresAt--;
  assert.deepEqual((await send(delayed)).support?.peers, []);
  const restarted = state(2);
  restarted.source.sessionId = "new";
  restarted.expiresAt -= 500;
  await hello(restarted.source);
  await send(restarted);
  assert.equal((await send(state(2, 7))).support, undefined);
  runtime.onDisconnect(b.source);
  assert.deepEqual((await send(state(1, 4))).support?.peers, [restarted]);
  assert.deepEqual(await runtime.onBot("presence.heartbeat", { v: 1, source: restarted.source, context: {},
    payload: {}, observedAt: now, sequence: 1, messageId: "heartbeat", expiresAt: now + 5000 }), { ok: true });
  t.mock.timers.tick(2000);
  assert.deepEqual((await send(state(1, 5))).support?.peers, []);
});

function bindingFixture(t: TestContext) {
  const root = mkdtempSync(join(tmpdir(), "coop-support-binding-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const publish = (file: string, data: unknown, stamp = now) => {
    const path = join(root, "private", file);
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, JSON.stringify(data));
    utimesSync(path, stamp / 1000, stamp / 1000);
  };
  const s = state(1);
  const token = randomBytes(32).toString("hex");
  publish("coop-bindings/dev/B1/registration.json", { runId: "r1", containerId: "test", characterId: 1,
    address: "127.0.0.1", tokenHash: createHash("sha256").update(token).digest("hex") });
  const role = "workbenches/dev/B1";
  publish(`${role}/runtime/default/host.json`, { run_id: "r1", container_id: "test", character_id: 1 });
  const request = { socket: { localAddress: `${process.env.BEIDOU_COOP_DEV_NET || "10.251.240"}.2`, remoteAddress: "127.0.0.1" } } as IncomingMessage;
  const machine = authenticateBot(root, request, { ...s.source, token });
  assert(machine);
  const party = { status: "joined", id: 7, generation: 1, member_ids: [2, 1] };
  const native = { run_id: "r1", instance_id: "i1", ready: true, observed_at_ms: now, character: { id: 1, party },
    map_id: 42, scene_generation: 1, players_complete: true, players: [{ character_id: 2 }], scripts: [{ id: "s1", status: "running" }] };
  const bot = { mode: "agent", session_id: "s1", map_id: 42, scene_generation: 1, coordination: s.payload.coordination,
    support: s.payload.support };
  const bridge = `${role}/runtime/default/r1/runtime/bridge/state.json`;
  publish(bridge, native);
  publish(`${role}/bot/state.json`, bot);
  return { machine, s, native, party, bot, role, bridge, publish };
}

test("恢复压力随原支援快照转发，磁盘领先一拍不续期，下一份无标记的上报清除压力", async t => {
  const { machine, s, bot, role, publish } = bindingFixture(t);
  const { send } = await fixture(t, machine.supportVisible);
  const disk = `${role}/bot/state.json`;
  s.payload.support = { activity: "hunt", ...resources, pressure: true };
  publish(disk, { ...bot, support: s.payload.support });
  await send(s);
  t.mock.timers.tick(500);
  const next = state(1, 2);
  next.observedAt += 500;
  next.expiresAt += 500;
  next.payload.support = { ...s.payload.support, hp: 9 };
  publish(disk, { ...bot, coordination: next.payload.coordination, support: next.payload.support }, now + 500);
  assert.deepEqual((await send(state(2))).support?.peers, [s]);
  delete next.payload.support.pressure;
  publish(disk, { ...bot, coordination: next.payload.coordination, support: next.payload.support }, now + 500);
  assert.deepEqual((await send(state(2, 2))).support?.peers, [], "撤销已落盘，不等来源发出下一份消息");
  await send(next);
  assert.deepEqual((await send(state(2, 3))).support?.peers, [next]);
});

test("同拍战场须与磁盘吻合；领先一拍仅能撤下旧战场，不能换用新数据或跨重入", async t => {
  const { machine, native, bot, role, bridge, publish } = bindingFixture(t);
  const { send } = await fixture(t, machine.supportVisible);
  const first = fieldState(1);
  const disk = `${role}/bot/state.json`;
  const { coordination, battlefield } = first.payload;
  const local = { ...bot, coordination, battlefield };
  publish(disk, local);
  await send(fieldState(2));
  assert.deepEqual((await send(first)).support?.peers, [fieldState(2)]);
  publish(disk, { ...local, battlefield: { ...battlefield, rows: [] } });
  assert.deepEqual((await send(fieldState(2, 2))).support?.peers, [state(1)]);
  t.mock.timers.tick(1000);
  const newer = { ...local, coordination: { ...coordination, sample_seq: 2 }, battlefield: { ...battlefield, rows: [] } };
  publish(disk, newer, now + 1000);
  assert.deepEqual((await send(fieldState(2, 3))).support?.peers, [first]);
  let seq = 3;
  for (const change of [{ battlefield: undefined }, { battlefield: null }, { battlefield: { ...battlefield, rows: [[]] } },
    { coordination: { ...newer.coordination, terrain_version: "t1-00000000" } }]) {
    publish(disk, { ...newer, ...change }, now + 1000);
    assert.deepEqual((await send(fieldState(2, ++seq))).support?.peers, [state(1)]);
  }
  publish(disk, newer, now + 1000);
  publish(bridge, { ...native, scene_generation: 2 });
  assert.deepEqual((await send(fieldState(2, ++seq))).support?.peers, []);
});

test("同拍与磁盘核对意向；领先一拍仅允许预计时间变化，撤销或换轮不替换原观察", async t => {
  const { machine, bot, role, publish } = bindingFixture(t);
  const { send } = await fixture(t, machine.supportVisible);
  const first = intentState(1);
  const { coordination, battlefield, support, intent } = first.payload;
  const disk = `${role}/bot/state.json`;
  const local = { ...bot, coordination, battlefield, support, intent };
  const fieldOnly = fieldState(1);
  fieldOnly.payload.support = support;
  fieldOnly.payload.coordination.eligible = true;
  publish(disk, local);
  await send(first);
  assert.deepEqual((await send(fieldState(2))).support?.peers, [first]);
  const updated = { ...intent, eta_ms: 1 };
  publish(disk, { ...local, intent: updated });
  assert.deepEqual((await send(fieldState(2, 2))).support?.peers, [fieldOnly]);
  t.mock.timers.tick(1000);
  const advanced = { ...coordination, sample_seq: 2 };
  const newer = { ...local, coordination: advanced, intent: updated, battlefield: { ...battlefield, rows: [] } };
  publish(disk, newer, now + 1000);
  assert.deepEqual((await send(fieldState(2, 3))).support?.peers, [first]);
  let seq = 3;
  for (const change of [{ intent: undefined }, { support: { activity: "idle" } }, { coordination: { ...advanced, eligible: false } },
    { coordination: { ...advanced, goal_id: "new" } }, { coordination: { ...advanced, request_id: "next" }, intent: { ...intent, request_id: "next" } },
    ...[{ version: 2 }, { right: -32369 }, { platform: 1 }, { damage: 3 }, { eta_ms: 0 }, { phase: "arrived", eta_ms: 0 }]
      .map(change => ({ intent: { ...intent, ...change } }))]) {
    publish(disk, { ...newer, ...change }, now + 1000);
    assert.deepEqual((await send(fieldState(2, ++seq))).support?.peers, [fieldOnly]);
  }
});

test("网关以原生队伍、现场、脚本和最新磁盘序号复核，支援不要求分工资格", t => {
  const { machine, s, native, party, bot, role, bridge, publish } = bindingFixture(t);
  assert.equal(machine.supportVisible(s, now)?.sees(2), true);
  assert.equal(machine.matches(s.source, now, s), false);
  for (const change of [{ scripts: [] }, { observed_at_ms: now - 1001 }, { map_id: 43 }, { scene_generation: 2 },
    { players_complete: false }, { character: { id: 1, party: { ...party, generation: 2 } } }]) {
    publish(bridge, { ...native, ...change });
    assert.equal(machine.supportVisible(s, now), undefined);
  }
  publish(bridge, native);
  publish(`${role}/bot/state.json`, { ...bot, coordination: { ...bot.coordination, sample_seq: 2 } });
  assert.equal(machine.supportVisible(s, now), undefined);
});

test("同步发布时先上报者仍收到队友上一拍；只准对端领先一拍，不挪用新数据和新期限", async t => {
  const { machine, s, native, bot, role, bridge, publish } = bindingFixture(t);
  const { send } = await fixture(t, machine.supportVisible);
  const first = state(2);
  await send(first);
  assert.deepEqual((await send(s)).support?.peers, [first]);
  t.mock.timers.tick(1000);
  const newer = { ...bot, support: { activity: "busy", ...resources },
    coordination: { ...bot.coordination, sample_seq: 2, visible_ids: [2, 9] } };
  const disk = `${role}/bot/state.json`;
  publish(disk, newer, now + 1000);
  const second = { ...state(2, 2), observedAt: now + 1000, expiresAt: now + 3500 };
  assert.deepEqual((await send(second)).support?.peers, [s]);
  const next = state(1, 2, { visible_ids: [2, 9] });
  next.payload.support = { activity: "busy", ...resources };
  next.observedAt += 1000;
  next.expiresAt += 1000;
  assert.deepEqual((await send(next)).support?.peers, [second]);
  t.mock.timers.tick(1000);
  publish(bridge, { ...native, observed_at_ms: now + 2000 });
  publish(disk, { ...newer, coordination: { ...newer.coordination, sample_seq: 3 } }, now + 2000);
  const third = { ...state(2, 3), observedAt: now + 2000, expiresAt: now + 4500 };
  assert.deepEqual((await send(third)).support?.peers, [next]);
  t.mock.timers.tick(1500);
  publish(bridge, { ...native, observed_at_ms: now + 3500 });
  const fourth = { ...state(2, 4), observedAt: now + 3500, expiresAt: now + 6000 };
  assert.deepEqual((await send(fourth)).support?.peers, []);
});

test("先到的磁盘样本不能覆盖撤销、身份丢失、失去互见、时间异常或跳序", async t => {
  const { machine, s, bot, role, publish } = bindingFixture(t);
  const { send } = await fixture(t, machine.supportVisible);
  const disk = `${role}/bot/state.json`;
  const coordination = { ...bot.coordination, sample_seq: 2 };
  const newer = { ...bot, coordination };
  await send(state(2));
  t.mock.timers.tick(1000);
  publish(disk, newer, now + 1000);
  assert.deepEqual((await send(s)).support?.peers, []); // 本人必须精确匹配。
  let seq = 1;
  assert.deepEqual((await send(state(2, ++seq))).support?.peers, [s]);
  for (const stamp of [now - 1000, now, now + 2000]) {
    publish(disk, newer, stamp);
    assert.deepEqual((await send(state(2, ++seq))).support?.peers, []);
  }
  for (const change of [{ support: undefined }, { support: null }, { support: { activity: "busy", hp: 2 } }, { session_id: "new" },
    { scene_generation: 2 }, ...[{ sample_seq: 3 }, { policy: "off" }, { party_id: 8 }, { party_member_ids: [1, 3] },
      { party_generation: 2 }, { players_complete: false }, { visible_ids: [] }, { visible_ids: [2, 2] }]
      .map(fields => ({ coordination: { ...coordination, ...fields } }))]) {
    publish(disk, { ...newer, ...change }, now + 1000);
    assert.deepEqual((await send(state(2, ++seq))).support?.peers, []);
  }
});
