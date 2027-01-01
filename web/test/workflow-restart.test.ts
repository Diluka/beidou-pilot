import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { once } from "node:events";
import { mkdirSync, readFileSync, symlinkSync, writeFileSync } from "node:fs";
import path from "node:path";
import test from "node:test";
import { setTimeout } from "node:timers/promises";
import { Worker } from "node:worker_threads";
import { parseActionRequest, parseRole, type WorkbenchSummary } from "../lib/contracts.ts";
import { getJob, listJobs, withMaintenance } from "../lib/jobs.ts";
import { restartWorkflow, workflowRestartRequest } from "../lib/workflow-restart.ts";
import { testRepository } from "./client-fixture.ts";

const role: WorkbenchSummary = { ...parseRole("dev", "recovery"), running: true, status: "running",
  dockerState: "running", containerId: "container", error: null };
const runId = "20270101T074500.123456789Z";
const other = "20270101T074600.987654321Z";

function registration(root: string) {
  const runtime = path.join(root, "private/workbenches", role.id, "runtime/default");
  const state = path.join(runtime, runId, "state");
  mkdirSync(state, { recursive: true });
  writeFileSync(path.join(runtime, "host.json"), JSON.stringify({ run_id: runId, container_id: role.containerId }));
  return path.join(state, "workflow-restart.request");
}

async function finished(id: string) {
  for (let i = 0; i < 500; i++) {
    const job = getJob(id);
    if (job?.finishedAt) return job;
    await setTimeout(10);
  }
  assert.fail(`没有收到作业 ${id} 的终态`);
}

test("关闭、换容器、旧标记和重定向标记不触发；外部重启不能指定内部运行约束", t => {
  const { root } = testRepository(t);
  const marker = registration(root);
  assert.equal(workflowRestartRequest(root, role), undefined);
  writeFileSync(marker, `${other}\n`);
  assert.equal(workflowRestartRequest(root, role), undefined);
  writeFileSync(marker, `${runId}\n`);
  assert.equal(workflowRestartRequest(root, { ...role, running: false, status: "stopped" }), undefined);
  assert.equal(workflowRestartRequest(root, { ...role, containerId: "new" }), undefined);
  const linked = { ...role, ...parseRole("dev", "linked") };
  const copy = path.join(root, "private/workbenches", linked.id, "runtime/default");
  mkdirSync(path.join(copy, runId, "state"), { recursive: true });
  writeFileSync(path.join(copy, "host.json"), JSON.stringify({ run_id: runId, container_id: role.containerId }));
  symlinkSync(marker, path.join(copy, runId, "state/workflow-restart.request"));
  assert.equal(workflowRestartRequest(root, linked), undefined);
  assert.throws(() => parseActionRequest({ action: "rebuild", reuseImage: true, ifRun: runId }), /未知字段/);
});

test("无主控快照也可通知主进程；忙时让行，同轮一次，跨轮至少间隔一分钟", async t => {
  const { root } = testRepository(t);
  execFileSync("git", ["init", "-q"], { cwd: root });
  const marker = registration(root);
  writeFileSync(marker, `${runId}\n`);
  const request = { role, runId };
  assert.deepEqual(workflowRestartRequest(root, role), request);
  const summary = { ok: true, data: { workbenches: [{ ...role, container_id: role.containerId, docker_state: "running" }] } };
  mkdirSync(path.join(root, "workbenches"));
  writeFileSync(path.join(root, "workbenches/workbench"), `#!/bin/sh
if [ "$1" = list ]; then echo '${JSON.stringify(summary)}'; exit 0; fi
if [ ! -f unlocked ]; then
  touch unlocked
  echo '{"ok":false,"error":{"code":"lifecycle_busy","message":"启停锁忙"}}'
  exit 2
fi
echo "$*" >> calls
echo '{"ok":true,"command":"rebuild","data":{"ready":true,"stage":"IN_GAME"}}'
`, { mode: 0o700 });
  const worker = new Worker(new URL("../lib/catalog/worker.ts", import.meta.url), { env: process.env });
  try {
    const [message] = await once(worker, "message", { signal: AbortSignal.timeout(6000) });
    assert.deepEqual(message, request);
  } finally {
    await worker.terminate();
  }
  assert.deepEqual(listJobs(role.id), []);
  await withMaintenance(role.id, async () => assert.equal(await restartWorkflow(request), undefined));
  assert.deepEqual(listJobs(role.id), []);
  const busy = await restartWorkflow(request);
  assert.ok(busy);
  assert.equal((await finished(busy.job.id)).errorCode, "lifecycle_busy");
  const first = await restartWorkflow(request);
  assert.ok(first);
  const next = { role, runId: other };
  const now = Date.parse(first.job.createdAt);
  t.mock.method(Date, "now", () => now + 59_999);
  assert.equal((await finished(first.job.id)).status, "succeeded");
  assert.equal(readFileSync(path.join(root, "calls"), "utf8"), `${role.id} rebuild --reuse-image --if-run ${runId}\n`);
  assert.equal(await restartWorkflow(next), undefined);
  t.mock.method(Date, "now", () => now + 60_000);
  assert.equal(await restartWorkflow(request), undefined);
  const second = await restartWorkflow(next);
  assert.ok(second);
  assert.equal((await finished(second.job.id)).status, "succeeded");
  assert.deepEqual(listJobs(role.id).filter(job => job.status === "succeeded").map(job => job.runId), [other, runId]);
});
