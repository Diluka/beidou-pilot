import assert from "node:assert/strict";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
import { openHistory } from "../lib/job-history.ts";
import { cancellationCandidate, listJobs } from "../lib/jobs.ts";
import { cancelOperation, getOperation, listOperations, parseOperationRole, submitOperation } from "../lib/operations.ts";
import { restartWorkflow } from "../lib/workflow-restart.ts";
import { inGame, testRepository } from "./client-fixture.ts";

const requestId = "e".repeat(32);
const first = "20270101T074500.123456789Z";
const second = "20270101T074600.123456789Z";
const third = "20270101T074700.123456789Z";

async function hunt(t: TestContext, name: string) {
  const role = parseOperationRole(`dev/${name}`);
  const { root, serve } = testRepository(t);
  mkdirSync(join(root, "workbenches"));
  const initial = await serve(name, ({ action }) => action === "status" ? inGame(first) :
    { ok: true, data: { status: "accepted", message: "已受理", request_id: requestId } }, first);
  async function finish(id: string) {
    await t.waitFor(() => assert.ok(getOperation(id).job.finishedAt));
    return getOperation(id).job;
  }
  const { job } = await submitOperation(role, { action: "hunt" }, "agent");
  assert.equal((await finish(job.id)).canCancel, true);
  async function restart(runId: string, next: string, resumed = requestId, manual = false) {
    const data = { stage: "IN_GAME", ready: true, run_id: next, resumed_hunt_request_id: resumed };
    writeFileSync(join(root, "workbenches/workbench"), `#!/bin/sh\necho '${JSON.stringify({ ok: true, command: "rebuild", data })}'\n`, { mode: 0o700 });
    const rebuild = manual ? await submitOperation(role, { action: "rebuild", reuseImage: true }, "web") :
      await restartWorkflow({ role, runId });
    assert.ok(rebuild);
    const result = await finish(rebuild.job.id);
    assert.equal(result.status, "succeeded");
    t.mock.method(Date, "now", () => Date.parse(result.createdAt) + 60_000);
  }
  return { root, role, initial, serve, id: job.id, restart, finish };
}

test("连续自动重建只允许原猎令按同一请求号停止最后一轮，不重发猎令", async t => {
  const { root, role, initial, serve, id, restart, finish } = await hunt(t, "chain");
  await restart(first, second);
  assert.equal(getOperation(id).job.canCancel, true);
  await restart(second, third);
  assert.partialDeepStrictEqual(listOperations(role).jobs.at(-1), { id, runId: first, canCancel: true });
  assert.deepEqual(initial, [{ action: "status" }, { action: "hunt" }]);
  process.env.BEIDOU_WEB_SESSION_FILE = join(root, "session.json");
  openHistory().save!(listJobs(role.id).reverse());
  assert.deepEqual(cancellationCandidate([...openHistory().jobs.values()].reverse()), { jobId: id, requestId, runId: third });
  const current = await serve(role.name, () => ({ ok: true, data: { status: "idle", target_request_id: requestId, message: "待命" } }), third);
  const stop = await cancelOperation(id, "web");
  assert.partialDeepStrictEqual(await finish(stop.job.id), { runId: third, targetJobId: id, status: "succeeded" });
  assert.deepEqual(current, [{ action: "run" }, { action: "idle", ifRequestId: requestId }]);
  assert.equal(getOperation(id).job.status, "cancelled");
});

test("手动重建、交接号不符或前后运行不连续时，后续自动重建不恢复原停止权", async t => {
  for (const kind of ["manual", "different", "gap", "same"]) {
    const { role, serve, id, restart } = await hunt(t, kind);
    await restart(first, second, kind === "different" ? "d".repeat(32) : requestId, kind === "manual");
    if (kind === "manual" || kind === "different") assert.equal(getOperation(id).job.canCancel, false);
    await restart(kind === "gap" ? "other" : second, kind === "same" ? second : third);
    const current = await serve(role.name, () => assert.fail(), third);
    assert.equal(getOperation(id).job.canCancel, false);
    await assert.rejects(cancelOperation(id, "agent"), { code: "not_cancellable" });
    assert.deepEqual(current, []);
  }
});

test("自动后继已换目标时只接受客户端定向核验，不回退到无条件停止", async t => {
  const { role, serve, id, restart, finish } = await hunt(t, "replacement");
  await restart(first, second);
  const current = await serve(role.name, () => ({ ok: false, error: { code: "target_changed", message: "目标已变化" } }), second);
  const stop = await cancelOperation(id, "agent");
  assert.partialDeepStrictEqual(await finish(stop.job.id), { status: "failed", errorCode: "target_changed" });
  assert.deepEqual(current, [{ action: "run" }, { action: "idle", ifRequestId: requestId }]);
  assert.equal(getOperation(id).job.status, "accepted");
});

test("接回后换运行、换目标均不停止原猎令之外的任务", async t => {
  const { role, serve, id, restart, finish } = await hunt(t, "changed");
  await restart(first, second);
  const current = await serve(role.name, ({ action }) => action === "status" ? inGame(third) :
    { ok: true, data: { status: "accepted", message: "已受理", request_id: "f".repeat(32) } }, third);
  await assert.rejects(cancelOperation(id, "web"), { code: "target_changed" });
  const next = await submitOperation(role, { action: "hunt" }, "agent");
  assert.equal((await finish(next.job.id)).canCancel, true);
  await assert.rejects(cancelOperation(id, "agent"), { code: "not_cancellable" });
  assert.deepEqual(current, [{ action: "run" }, { action: "status" }, { action: "hunt" }]);
});
