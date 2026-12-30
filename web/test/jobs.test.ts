import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { setTimeout } from "node:timers/promises";
import { getJob, startJob, withMaintenance } from "../lib/jobs.ts";
import { idleNotice, type IdleFeedback } from "../lib/idle-feedback.ts";

function step(script: string, ...args: string[]) {
  return { program: process.execPath, arguments: ["-e", script, ...args], display: "fixture", timeoutMs: 5_000, quickReceipt: true };
}

const waitScript = `
  const fs = require('node:fs');
  const timer = setInterval(() => {
    if (!fs.existsSync(process.argv[1])) return;
    clearInterval(timer);
    console.log(JSON.stringify({ok:false,error:{code:'cancelled',message:'已取消。'}}));
    process.exitCode = 1;
  }, 10);
`;
const idleScript = `
  require('node:fs').writeFileSync(process.argv[1], '');
  console.log(JSON.stringify({ok:true,data:{status:'idle',message:'已待命。'}}));
`;

async function interruptCase(action: "move" | "combat" | "hunt") {
  const root = await mkdtemp(path.join(os.tmpdir(), "beidou-web-job-"));
  try {
    const role = `dev/interrupt-${action}`;
    const gate = path.join(root, "stopped");
    const { job } = await startJob(role, action, action, [step(waitScript, gate)]);
    const idleStep = step(idleScript, gate);
    const idle = await startJob(role, "idle", "停止", [idleStep]);
    assert.equal(idle.interrupt, true, `${action} 作业应允许停止打断`);
    assert.equal(idle.job.resultMessage, "已待命。");
    const quick = { runId: "r1", instanceId: "i1", characterId: 1, hp: 100 };
    const attempt: IdleFeedback = { kind: "interrupt", role, quick, result: idle.job };
    assert.match(idleNotice(attempt, role, quick, job, true)?.message ?? "", /停止回执.*已待命/);
    assert.equal(idleNotice(attempt, role, { ...quick, runId: "r2" }, job, true), null);
    for (let i = 0; i < 100 && getJob(job.id)?.status !== "cancelled"; i++) await setTimeout(10);
    assert.equal(getJob(job.id)?.status, "cancelled");
    assert.equal(getJob(job.id)?.resultMessage, "已取消。");
  } finally {
    await rm(root, { recursive: true, force: true });
  }
}

test("停止可打断已受理的移动", async () => {
  await interruptCase("move");
});

test("普通停止跟踪自己的作业，跨实例、切角色或主控恢复后不显示过期提示", async () => {
  const role = "dev/stop-stale";
  const quick = { runId: "r1", instanceId: "i1", characterId: 1, hp: 100 };
  const { job, interrupt } = await startJob(role, "idle", "停止", [step(`
    console.log(JSON.stringify({ok:false,error:{code:'idle_not_confirmed',message:'未确认。',details:{reason:'no_active_session'}}}));
    process.exitCode = 1;
  `)]);
  assert.equal(interrupt, false);
  const attempt: IdleFeedback = { kind: "poll", role, quick, jobId: job.id };
  assert.equal(idleNotice(attempt, role, quick, job, false)?.tone, "pending");
  for (let i = 0; i < 100 && !getJob(job.id)?.finishedAt; i++) await setTimeout(10);
  const result = getJob(job.id);
  assert.equal(result?.status, "failed");
  const notice = idleNotice(attempt, role, quick, result, false);
  assert.equal(notice?.tone, "failed");
  assert.ok(notice.recovery);
  assert.match(notice.message, /未确认停止.*机器人主控/);
  const resumed = idleNotice(attempt, role, quick, result, true);
  assert.match(resumed?.message ?? "", /未确认停止.*现已就绪/);
  assert.equal(resumed?.recovery, undefined);
  assert.equal(idleNotice(attempt, "dev/other", quick, result, false), null);
  assert.equal(idleNotice(attempt, role, { ...quick, characterId: 2 }, result, false), null);
  assert.equal(idleNotice(attempt, role, { ...quick, instanceId: "i2" }, result, false), null);
  assert.equal(idleNotice(attempt, role, quick, { ...result, id: "new" }, false), null);
  assert.equal(idleNotice({ role, quick, kind: "error", message: "请求失败" }, role, quick, null, false)?.tone, "failed");
  const idle = { ...result, status: "succeeded" as const, resultMessage: "当前任务已停止，机器人主控未运行。" };
  assert.ok(idleNotice(attempt, role, quick, idle, false)?.recovery);
  assert.equal(idleNotice(attempt, role, quick, idle, true)?.recovery, undefined);
  const interrupted: IdleFeedback = { role, quick, kind: "interrupt", result };
  assert.equal(idleNotice(interrupted, role, quick, null, false)?.tone, "failed");
  assert.equal(idleNotice({ ...attempt, error: "连接中断" }, role, quick, job, false)?.tone, "failed");
});

test("停止可打断进行中的战斗作业", async () => {
  await interruptCase("combat");
});

test("狩猎尚在等受理回执时也可以停止", async () => {
  await interruptCase("hunt");
});

test("狩猎必须收到带请求编号的受理回执，空回执和其他操作的终态都不能代替", async () => {
  for (const data of [
    { status: "accepted", message: "已受理全图狩猎，请查看实时状态。", request_id: "hunter-1" },
    { status: "accepted", message: "已受理。" },
    { status: "completed", message: "任务已完成。", request_id: "other" },
  ]) {
    const output = JSON.stringify({ ok: true, data });
    const { job } = await startJob("dev/hunt", "hunt", "狩猎", [step("console.log(process.argv[1])", output)]);
    for (let i = 0; i < 100 && !getJob(job.id)?.finishedAt; i++) await setTimeout(10);
    const result = getJob(job.id);
    if (data.request_id === "hunter-1") {
      assert.equal(result?.status, "accepted");
      assert.equal(result.huntRequestId, "hunter-1");
      assert.equal(result.resultMessage, data.message);
    } else {
      assert.equal(result?.status, "failed");
      assert.match(result.resultMessage ?? "", /未收到可确认/);
    }
  }
});

test("补给区分完成和部分完成，不把受理或未知回执当作成功", async () => {
  for (const [status, message, expected] of [
    ["completed", "已核对全部适用物资，补给完成。", "succeeded"],
    ["partial", "补给部分完成，尚未达到安全库存。", "partial"],
    ["partial", "补给部分完成，仍有未补齐项目。", "partial"],
    ["accepted", "已受理。", "failed"],
    ["unknown", "结果未知。", "failed"],
  ]) {
    const output = JSON.stringify({ ok: true, data: { status, message } });
    const { job } = await startJob("dev/supply", "supply", "补给", [step("console.log(process.argv[1])", output)]);
    for (let i = 0; i < 100 && !getJob(job.id)?.finishedAt; i++) await setTimeout(10);
    const result = getJob(job.id);
    assert.equal(result?.status, expected);
    if (expected === "failed") {
      assert.match(result.resultMessage ?? "", /未收到可确认/);
    } else {
      assert.equal(result.supplyStatus, status);
      assert.equal(result.resultMessage, message);
      assert.equal(result.exitCode, 0);
    }
  }
});

test("等待战斗及停止回执时可继续换目标，原作业结束前仍排斥维护与非控制作业", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "beidou-web-job-"));
  try {
    const role = "dev/stop-normal";
    const gate = path.join(root, "stopped");
    const { job } = await startJob(role, "combat", "战斗", [step(waitScript, gate)]);
    const stopping = await startJob(role, "idle", "停止", [step(waitScript, gate)], true);
    assert.equal(stopping.interrupt, false);
    const data = { status: "queued", request_id: "delivery", message: "等待主控接收。" };
    for (const action of ["supply", "move", "hunt", "combat", "idle", "bot"] as const) {
      const output = JSON.stringify(action === "bot" ? data : { ok: true, data });
      const { job: next } = await startJob(role, action, action, [step("console.log(process.argv[1])", output)], true);
      for (let i = 0; i < 100 && !getJob(next.id)?.finishedAt; i++) await setTimeout(10);
      const result = getJob(next.id);
      assert.equal(result?.status, "deferred");
      assert.equal(result.queuedRequestId, data.request_id);
      assert.equal(result.resultMessage, data.message);
      assert.equal(result.huntRequestId, undefined);
      if (action === "idle") {
        const quick = { runId: "r", instanceId: "i", characterId: 1, hp: 100 };
        const notice = idleNotice({ role, quick, kind: "poll", jobId: next.id }, role, quick, result, false);
        assert.equal(notice?.tone, "pending");
        assert.match(notice.message, /已排队.*尚未确认停止/);
      }
    }
    assert.equal(getJob(stopping.job.id)?.status, "running");
    assert.equal(getJob(job.id)?.status, "running");
    await assert.rejects(withMaintenance(role, async () => {}), /已有运行中的/);
    for (const action of ["revive", "open", "close", "cli", "party-invite"] as const) {
      await assert.rejects(startJob(role, action, action, [step(idleScript, gate)]), /已有运行中的/);
    }
    const idle = await startJob(role, "idle", "停止", [step(idleScript, gate)]);
    assert.equal(idle.interrupt, true);
    for (let i = 0; i < 100 && getJob(job.id)?.status !== "cancelled"; i++) await setTimeout(10);
    for (let i = 0; i < 100 && !getJob(stopping.job.id)?.finishedAt; i++) await setTimeout(10);
    assert.equal(getJob(job.id)?.status, "cancelled");

    const plain = await startJob(role, "idle", "停止", [step(`
      console.log(JSON.stringify({ok:true,data:{status:'idle',message:'已待命。'}}));
    `)]);
    assert.equal(plain.interrupt, false);
    for (let i = 0; i < 100 && getJob(plain.job.id)?.status !== "succeeded"; i++) await setTimeout(10);
    assert.equal(getJob(plain.job.id)?.status, "succeeded");
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
