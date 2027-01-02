import assert from "node:assert/strict";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { setTimeout } from "node:timers/promises";
import { handoff, inGame, queued, testRepository } from "./client-fixture.ts";
import type { ClientReply } from "../lib/client-service.ts";
import { openHistory } from "../lib/job-history.ts";
import { listJobs } from "../lib/jobs.ts";
import { cancelOperation, getOperation, listOperations, parseOperationRole, readOperation, submitOperation } from "../lib/operations.ts";

const requestId = "e".repeat(32);
const accepted = { ok: true, data: { status: "accepted", message: "已受理", request_id: requestId } } as const;
const idle = { ok: true, data: { status: "idle", message: "待命", target_request_id: requestId } } as const;

async function finish(id: string) {
  for (let i = 0; i < 200; i++) {
    const { job } = getOperation(id);
    if (job.finishedAt) return job;
    await setTimeout(15);
  }
  return assert.fail("作业未完成");
}

test("Web 抽奖只向就绪角色提交，拒绝重复操作，保留实际次数且不保存原始文本", async t => {
  const role = parseOperationRole("dev/gacha");
  let state: ClientReply = handoff();
  const release = Promise.withResolvers<void>();
  const requests = await testRepository(t).serve(role.name, async ({ action }, progress) => {
    if (action === "status") return state;
    assert.equal(action, "gacha");
    progress({ message: "已抽 1 次" });
    await release.promise;
    return { ok: true, data: { status: "insufficient_tickets", requested: 10, drawn: 3, remaining: 0, pool: 4, message: "private-text" } };
  });
  const draw = { action: "gacha", count: 10, pool: 4 };
  for (const source of ["agent", "director"] as const) {
    await assert.rejects(submitOperation(role, draw, source), { code: "invalid_action" });
  }
  assert.equal(requests.length, 0);
  await assert.rejects(submitOperation(role, draw, "web"), { code: "bot_not_ready" });
  const dead = inGame();
  dead.data.character.hp = 0;
  state = dead;
  await assert.rejects(submitOperation(role, draw, "web"), { code: "bot_not_ready" });
  state = inGame();
  const { job } = await submitOperation(role, draw, "web");
  try {
    await t.waitFor(() => assert.equal(getOperation(job.id, true).job.resultMessage, "已抽 1 次"));
    assert.equal(getOperation(job.id).job.resultMessage, undefined);
    await assert.rejects(submitOperation(role, draw, "web"), { code: "job_conflict" });
  } finally {
    release.resolve();
  }
  assert.deepEqual(requests.filter(r => r.action !== "status"), [draw]);
  const result = await finish(job.id);
  assert.equal(result.status, "partial");
  assert.match(result.resultMessage!, /废弃都市.*3\/10.*券不足/);
  assert.doesNotMatch(JSON.stringify(result), /private-text/);
  assert.equal(getOperation(job.id, true).job.resultMessage, result.resultMessage);
});

test("抽奖错误在当前页面与共享作业保留相同的停因、建议和已核实的数字", async t => {
  const role = parseOperationRole("dev/gacha-stop");
  let code = "remote_active";
  let details: Record<string, unknown> = { request_id: requestId, drawn: 0 };
  const requests = await testRepository(t).serve(role.name, ({ action }) => action === "status" ? inGame() :
    { ok: false, error: { code, message: "private-text", details } });
  async function draw() {
    const { job } = await submitOperation(role, { action: "gacha", count: 3, pool: 4 }, "web");
    const result = await finish(job.id);
    assert.equal(result.errorCode, code);
    assert.equal(result.requestId, requestId);
    assert.equal(result.resultMessage, getOperation(job.id, true).job.resultMessage);
    assert.equal(result.resultMessage, listOperations(role).jobs[0].resultMessage);
    assert.doesNotMatch(JSON.stringify(result), /private/);
    return result;
  }
  const legacy = await draw();
  assert.equal(legacy.status, "failed");
  assert.match(legacy.resultMessage!, /废弃都市.*0\/3.*远控.*更新客户端/);
  code = "window_blocked";
  details = { request_id: requestId };
  const rejected = await draw();
  assert.match(rejected.resultMessage!, /请求 3 次.*对话或商店/);
  assert.doesNotMatch(rejected.resultMessage!, /已确认|余券/);
  code = "gacha_unconfirmed";
  details = { request_id: requestId, drawn: 1, last_confirmed_tickets: 50, extra: "private-field",
    workflow: { step: "ticket_draw", attempts: 1, reason: "inventory_unavailable", message: "private-text" } };
  const uncertain = await draw();
  assert.equal(uncertain.status, "unknown");
  assert.match(uncertain.resultMessage!, /已确认 1\/3.*上次核实余券 50 张.*选择地点抽奖.*尝试 1 次.*读取完整背包.*未确认.*不要重复/);
  details.workflow = { step: "inventory_open", attempts: 0, reason: "private-text" };
  const unknown = await draw();
  assert.equal(unknown.status, "unknown");
  assert.match(unknown.resultMessage!, /打开背包.*尝试 0 次.*用券结果未确认/);
  assert.equal(requests.filter(r => r.action === "gacha").length, 4);
});

test("抽奖回执必须对应本次请求；背包不足时提前结束，不重复发令", async t => {
  const role = parseOperationRole("dev/gacha-receipt");
  const data = { status: "completed", requested: 1, drawn: 1, remaining: 5, pool: 1, message: "drawn" };
  const requests = await testRepository(t).serve(role.name, ({ action }) =>
    action === "status" ? inGame() : { ok: true, data });
  const submit = async () => finish((await submitOperation(role, { action: "gacha" }, "web")).job.id);
  assert.equal((await submit()).status, "succeeded");
  data.pool = 2;
  assert.equal((await submit()).status, "unknown");
  data.pool = 1;
  data.requested = data.drawn = 2;
  assert.equal((await submit()).status, "unknown");
  data.requested = 1;
  data.drawn = 0;
  data.status = "inventory_full";
  const partial = await submit();
  assert.equal(partial.status, "partial");
  assert.match(partial.resultMessage!, /0\/1.*剩余 5 张券.*背包空间不足/);
  assert.deepEqual(requests.filter(r => r.action !== "status"), Array(4).fill({ action: "gacha", count: 1, pool: 1 }));
});

test("不同入口读同一作业，定向停止只传被取消的原始请求号", async t => {
  const role = parseOperationRole("dev/hunt-target");
  const requests = await testRepository(t).serve(role.name, ({ action }) => {
    if (action === "status") return inGame();
    return action === "hunt" ? accepted : idle;
  });
  const { job } = await submitOperation(role, { action: "hunt" }, "agent");
  assert.equal((await finish(job.id)).canCancel, true);
  const { job: stop } = await cancelOperation(job.id, "web");
  assert.equal((await finish(stop.id)).status, "succeeded");
  assert.equal(getOperation(job.id).job.status, "cancelled");
  const { jobs } = listOperations(role);
  assert.deepEqual(jobs.map(j => [j.action, j.source, j.targetJobId]), [["idle", "web", job.id], ["hunt", "agent", undefined]]);
  assert.equal("output" in jobs[0], false);
  await assert.rejects(cancelOperation(job.id, "agent"), { code: "not_cancellable" });
  assert.deepEqual(requests, [{ action: "status" }, { action: "hunt" }, { action: "run" }, { action: "idle", ifRequestId: requestId }]);
});

test("交接时主控不就绪仍可排队，定向取消排队不把原作业改成已停止", async t => {
  const role = parseOperationRole("dev/deferred");
  const { root, serve } = testRepository(t);
  const stopId = "b".repeat(32);
  let loading = false;
  const requests = await serve(role.name, ({ action }) => {
    if (action === "status") return loading ? { ok: false, error: { code: "scene_loading", message: "过场中" } } : handoff();
    return action === "idle" ? queued(stopId, requestId) : queued(requestId);
  });
  const { status } = await readOperation(role);
  assert.equal(status?.bot.ready, false);
  assert.equal(status?.bot.canReceive, true);
  assert.equal(status?.targets, null);
  const { job } = await submitOperation(role, { action: "hunt" }, "agent");
  assert.partialDeepStrictEqual(await finish(job.id), { status: "deferred", canCancel: true, requestId });
  loading = true;
  const { job: stop } = await cancelOperation(job.id, "web");
  assert.partialDeepStrictEqual(await finish(stop.id), { status: "deferred", targetJobId: job.id, requestId: stopId });
  assert.equal(getOperation(job.id).job.status, "deferred");
  const queue = join(root, "private/workbenches", role.id, "bot/queue");
  mkdirSync(join(queue, "rejected"), { recursive: true });
  mkdirSync(join(queue, "done"), { recursive: true });
  writeFileSync(join(queue, "rejected", requestId), "rejected=cancelled\n");
  writeFileSync(join(queue, "done", stopId), "ok\n");
  assert.equal(getOperation(job.id).job.status, "cancelled");
  assert.equal(getOperation(stop.id).job.status, "succeeded");
  assert.deepEqual(requests, [{ action: "status" }, { action: "status" }, { action: "hunt" },
    { action: "run" }, { action: "idle", ifRequestId: requestId }]);
});

test("移动执行器缺失时，详情和共享历史说明失败原因，不当成未识别错误", async t => {
  const role = parseOperationRole("dev/missing-executor");
  const { root, serve } = testRepository(t);
  await serve(role.name, ({ action }, progress) => {
    if (action === "status") return inGame();
    if (action === "hunt") return { ok: true, data: { ...accepted.data, request_id: "c".repeat(32) } };
    progress({ moveAccepted: true });
    return { ok: false, error: { code: "executor_missing", message: "移动未完成（executor_missing）。", details: { request_id: requestId } } };
  });
  const previous = await submitOperation(role, { action: "hunt" }, "agent");
  assert.equal((await finish(previous.job.id)).canCancel, true);
  const { job } = await submitOperation(role, { action: "move", kind: "map", target: "42" }, "web");
  const completed = await finish(job.id);
  assert.equal(completed.canCancel, false);
  process.env.BEIDOU_WEB_SESSION_FILE = join(root, "session.json");
  openHistory().save!(listJobs(role.id).reverse());
  for (const result of [completed, getOperation(job.id, true).job, listOperations(role).jobs[0], openHistory().jobs.get(job.id)!]) {
    assert.partialDeepStrictEqual(result, { status: "failed", errorCode: "executor_missing", requestId });
    assert.match(result.resultMessage!, /移动.*执行器/);
  }
  assert.equal(getOperation(previous.job.id).job.canCancel, false);
});

test("交接后核对移动终态，受理不是到达，已到达的请求不能再取消", async t => {
  const role = parseOperationRole("dev/arrival");
  const { root, serve } = testRepository(t);
  await serve(role.name, ({ action }) => action === "status" ? handoff() : queued(requestId));
  const { job } = await submitOperation(role, { action: "move", kind: "map", target: "42" }, "agent");
  assert.partialDeepStrictEqual(await finish(job.id), { status: "deferred", requestId, canCancel: true });
  const queue = join(root, "private/workbenches", role.id, "bot/queue");
  mkdirSync(join(queue, "done"), { recursive: true });
  writeFileSync(join(queue, "done", requestId), "ok\n");
  assert.equal(getOperation(job.id).job.status, "deferred");
  mkdirSync(join(queue, "move-results"));
  writeFileSync(join(queue, "move-results", requestId), "ok\n");
  assert.partialDeepStrictEqual(listOperations(role).jobs[0], { status: "succeeded", canCancel: false });
  await assert.rejects(cancelOperation(job.id, "web"), { code: "not_cancellable" });
});

test("无图时只允许有绑定身份且不依赖地图的指令，交接跟随使用默认有效期", async t => {
  const role = parseOperationRole("dev/gap");
  const { data, bot } = handoff();
  const receiver = { sessionId: bot.receiver.sessionId, characterId: bot.receiver.characterId };
  const gap = { ok: true as const, bot: { ...bot, receiver }, targets: null,
    data: { running: true, stage: "STARTING", run_id: data.run_id, instance_id: data.instance_id, map_id: null } };
  let sample: ClientReply = gap;
  let sequence = 0;
  const requests = await testRepository(t).serve(role.name, ({ action }) =>
    action === "status" ? sample : queued(String(++sequence).padStart(32, "0")));
  const { status } = await readOperation(role);
  assert.deepEqual(status?.bot.receiver, receiver);
  assert.equal(status?.quick?.characterId, 7);
  assert.equal(status?.quick?.mapUnavailable, true);
  assert.equal(status?.quick?.hp, null);
  await assert.rejects(submitOperation(role, { action: "bot", kind: "follow", target: "owner", ttl: 0 }, "agent"),
    { code: "invalid_action" });
  for (const action of [{ action: "hunt" }, { action: "move", kind: "npc", target: "门卫" }, { action: "bot", kind: "kpq" },
    { action: "bot", kind: "lpq" }, { action: "revive" }, { action: "party-leave", sceneGeneration: 2, partyGeneration: 1 }]) {
    await assert.rejects(submitOperation(role, action, "web"), { code: "not_in_game" });
  }
  for (const action of [{ action: "move", kind: "map", target: "42" }, { action: "supply" }, { action: "bot", kind: "follow", target: "owner" }]) {
    const { job } = await submitOperation(role, action, "agent");
    assert.equal((await finish(job.id)).status, "deferred");
  }
  for (const invalid of [
    { ...gap, bot: { ready: false, canReceive: false, reason: "session_mismatch" } },
    { ...gap, data: { ...gap.data, instance_id: null } },
  ]) {
    sample = invalid;
    await assert.rejects(submitOperation(role, { action: "supply" }, "agent"), { code: "not_in_game" });
  }
  for (const changed of [
    { ...gap, bot: { ...gap.bot, receiver: { ...receiver, characterId: 8 } } },
    { ...gap, data: { ...gap.data, run_id: "other" } },
  ]) {
    sample = changed;
    await assert.rejects(submitOperation(role, { action: "supply" }, "agent"), { code: "observation_unavailable" });
  }
  assert.deepEqual(requests.filter(r => r.action !== "status"), [
    { action: "move", kind: "map", target: "42" }, { action: "supply" }, { action: "bot", kind: "follow", target: "owner", ttl: 300, sessionId: receiver.sessionId },
  ]);
});

test("重启后按原作业取消不会改成无条件停止，其他角色看不到作业", async t => {
  const role = parseOperationRole("dev/different-run");
  const { serve } = testRepository(t);
  const first = await serve(role.name, ({ action }) => action === "status" ? inGame() : accepted);
  const { job } = await submitOperation(role, { action: "hunt" }, "web");
  await finish(job.id);
  const nextRun = "b".repeat(32);
  const next = await serve(role.name, () => inGame(nextRun), nextRun);
  await assert.rejects(cancelOperation(job.id, "agent"), { code: "target_changed" });
  assert.deepEqual(first.map(r => r.action), ["status", "hunt"]);
  assert.deepEqual(next, [{ action: "run" }]);
  assert.deepEqual(listOperations(parseOperationRole("live/different-run")).jobs, []);
});

test("狩猎等到受理才能定向停止；后续只读状态作业不夺走原请求", async t => {
  const role = parseOperationRole("dev/delayed-hunt");
  const accept = Promise.withResolvers<void>();
  await testRepository(t).serve(role.name, async ({ action }, progress) => {
    if (action === "status") return inGame();
    if (action === "hunt") {
      progress({ requestId });
      await accept.promise;
      return accepted;
    }
    return { ...accepted, data: { ...accepted.data, request_id: "f".repeat(32) } };
  });
  const { job } = await submitOperation(role, { action: "hunt" }, "agent");
  try {
    await t.waitFor(() => assert.equal(getOperation(job.id).job.requestId, requestId));
    await assert.rejects(cancelOperation(job.id, "web"), { code: "not_cancellable" });
  } finally {
    accept.resolve();
  }
  assert.equal((await finish(job.id)).status, "accepted");
  const status = await submitOperation(role, { action: "bot", kind: "status" }, "web");
  assert.equal((await finish(status.job.id)).status, "accepted");
  assert.equal(getOperation(job.id).job.canCancel, true);
  assert.equal(listOperations(role).jobs[1].canCancel, true);
});

test("操作预查期间另一个入口已停止，迟到的旧命令不再派发", async t => {
  const role = parseOperationRole("dev/preflight");
  const resume = Promise.withResolvers<void>();
  const requests = await testRepository(t).serve(role.name, async ({ action }) => {
    if (action === "idle") return idle;
    await resume.promise;
    return inGame();
  });
  const blocked = assert.rejects(submitOperation(role, { action: "hunt" }, "agent"), { code: "job_conflict" });
  try {
    await t.waitFor(() => assert.deepEqual(requests, [{ action: "status" }]));
    const stop = await submitOperation(role, { action: "idle" }, "web");
    assert.equal((await finish(stop.job.id)).status, "succeeded");
  } finally {
    resume.resolve();
  }
  await blocked;
  assert.deepEqual(requests, [{ action: "status" }, { action: "idle" }]);
  assert.deepEqual(listOperations(role).jobs.map(job => job.action), ["idle"]);
});

test("内部调用复用参数和现场校验，状态及快照不透传调试与登录信息", async t => {
  const role = parseOperationRole("dev/views");
  await testRepository(t).serve(role.name, ({ action }) => action === "status" ? inGame() : {
    ok: true, data: { stage: "IN_GAME", running: true, character: { id: 7 }, raw: "private-value", login: "private-value" },
  });
  const { status } = await readOperation(role);
  const { snapshot } = await readOperation(role, "snapshot");
  assert.equal(status?.quick?.characterId, 7);
  assert.deepEqual(snapshot?.character, { id: 7 });
  assert.doesNotMatch(JSON.stringify({ status, snapshot }), /private-value/);
  for (const id of ["dev/x/y", "dev/../x", "other/test", "dev"]) assert.throws(() => parseOperationRole(id), { code: "invalid_role" });
  await assert.rejects(submitOperation(role, { action: "revive" }, "director"), { code: "not_dead" });
  await assert.rejects(submitOperation(role, { action: "close", source: "director" }, "agent"), { code: "invalid_action" });
  assert.equal(listOperations(role).jobs.length, 0);
});

test("脚本占用不允许普通委派穿过未知控制会话", async t => {
  const role = parseOperationRole("dev/ambiguous");
  await testRepository(t).serve(role.name, () => ({ ...inGame(), bot: { ready: false, reason: "unknown_script_running" } }));
  await assert.rejects(submitOperation(role, { action: "supply" }, "agent"), { code: "script_ambiguous" });
  await assert.rejects(submitOperation(role, { action: "party-leave", sceneGeneration: 1, partyGeneration: 1 }, "agent"), { code: "script_ambiguous" });
});

test("常驻服务复用已核实的角色绑定；修改托管不影响访问，换绑或配置损坏立即阻止请求", async t => {
  const role = parseOperationRole("dev/mismatch");
  const { root, serve } = testRepository(t);
  const requests = await serve(role.name, () => inGame());
  const file = join(root, "private/workbenches", role.id, "config.yml");
  assert.equal((await readOperation(role)).status?.quick?.characterId, 7);
  const path = process.env.PATH;
  process.env.PATH = root;
  assert.equal((await readOperation(role)).status?.quick?.characterId, 7);
  process.env.PATH = path;
  writeFileSync(file, "account: {username: fixture, character_id: 7}\nbot: {management: [hunt]}\n");
  assert.equal((await readOperation(role)).status?.quick?.characterId, 7);
  for (const text of ["account: {username: other, character_id: 8}", "account: [private", "account: {username: other}"]) {
    writeFileSync(file, text);
    await assert.rejects(readOperation(role), { code: "observation_unavailable" });
  }
  assert.deepEqual(requests, [{ action: "status" }, { action: "status" }, { action: "status" }]);
});

test("主控未运行时可通过常驻服务恢复，已运行时可复用，不能提交关闭主控操作", async t => {
  const role = parseOperationRole("dev/recover");
  let running = false;
  const requests = await testRepository(t).serve(role.name, ({ action }) => {
    if (action === "status") return running ? inGame() : { ...inGame(), bot: { ready: false, reason: "script_not_running" } };
    running = true;
    return { ok: true, data: { status: "running", message: "主控运行中" } };
  });
  for (const source of ["web", "agent"] as const) {
    const { job } = await submitOperation(role, { action: "bot-start" }, source);
    assert.equal((await finish(job.id)).status, "succeeded");
  }
  await assert.rejects(submitOperation(role, { action: "bot-stop" }, "web"), { code: "invalid_action" });
  assert.deepEqual(requests.map(r => r.action), ["status", "bot-start", "status", "bot-start"]);
});

test("状态回报来自其他运行实例时不派发动作", async t => {
  const role = parseOperationRole("dev/stale-status");
  const requests = await testRepository(t).serve(role.name, () => inGame("old-run"));
  await assert.rejects(submitOperation(role, { action: "hunt" }, "agent"), { code: "observation_unavailable" });
  assert.deepEqual(requests, [{ action: "status" }]);
  assert.deepEqual(listOperations(role).jobs, []);
});

test("移动在终态前按进度显示请求号和受理状态", async t => {
  const role = parseOperationRole("dev/moving");
  const arrive = Promise.withResolvers<void>();
  const requests = await testRepository(t).serve(role.name, async ({ action }, progress) => {
    if (action === "status") return inGame();
    progress({ requestId });
    progress({ moveAccepted: true });
    await arrive.promise;
    return { ok: true, data: { status: "arrived", message: "已到达", request_id: requestId } };
  });
  const request = { action: "move", kind: "npc", target: "目标", avoidDamage: true, skillId: 123 };
  const { job } = await submitOperation(role, request, "web");
  try {
    await t.waitFor(() => assert.partialDeepStrictEqual(getOperation(job.id).job, {
      status: "running", requestId, moveAccepted: true, canCancel: true,
    }));
  } finally {
    arrive.resolve();
  }
  assert.equal((await finish(job.id)).status, "succeeded");
  assert.deepEqual(requests, [{ action: "status" }, request]);
});
