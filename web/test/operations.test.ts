import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { setTimeout } from "node:timers/promises";
import { inGame, testRepository } from "./client-fixture.ts";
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
  assert.deepEqual(requests, [{ action: "status" }, { action: "hunt" }, { action: "status" }, { action: "idle", ifRequestId: requestId }]);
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
  assert.deepEqual(next, [{ action: "status" }]);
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

test("档案与运行角色不符时不向客户端发请求", async t => {
  const role = parseOperationRole("dev/mismatch");
  const { root, serve } = testRepository(t);
  const requests = await serve(role.name, () => inGame());
  writeFileSync(join(root, "private/workbenches", role.id, "account.json"), JSON.stringify({ character_id: 8, world: 0 }));
  await assert.rejects(readOperation(role), { code: "observation_unavailable" });
  assert.deepEqual(requests, []);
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
