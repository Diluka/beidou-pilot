import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { setTimeout } from "node:timers/promises";
import { activeJob, getJob, JobBusy, listJobs, publicJob, startJob, withMaintenance, type JobSnapshot } from "../lib/jobs.ts";
import { testRepository } from "./client-fixture.ts";
import { actionSteps } from "../lib/workbenches.ts";
import { parseRole } from "../lib/contracts.ts";
import { idleNotice, type IdleFeedback } from "../lib/idle-feedback.ts";

function step(script: string, ...args: string[]) {
  return { program: process.execPath, arguments: ["-e", script, ...args], display: "fixture", timeoutMs: 5_000 };
}

function reply(payload: unknown, code = 0) {
  return step(`console.log(process.argv[1]); process.exitCode = ${code}`, JSON.stringify(payload));
}

async function finished(job: JobSnapshot) {
  for (let i = 0; i < 500; i++) {
    const result = getJob(job.id);
    if (result?.finishedAt) return result;
    await setTimeout(10);
  }
  assert.fail(`未收到作业 ${job.id} 的终态`);
}

test("终端步骤即使退出 0 也如实显示未付款、未确认和失败，不公开命令正文", async () => {
  for (const [status, expected] of [["rejected", "failed"], ["unknown", "unknown"]] as const) {
    const { job } = await startJob("dev/cli-flow", "cli", "private", [reply({ ok: true, command: "quick", data: {
      status, reason: "cashshop_modal_not_confirmed", message: "private-message", workflow: { step: "cashshop_buy", attempts: 2 },
    } })]);
    const result = publicJob(await finished(job));
    assert.equal(result.status, expected);
    assert.match(result.resultMessage!, /打开购买确认窗.*尝试 2 次.*未继续付款/);
    assert.doesNotMatch(JSON.stringify(result), /private/);
  }
  const { job } = await startJob("dev/cli-flow", "cli", "private", [reply({ ok: false, error: {
    code: "hotkey_bind_not_confirmed", details: { cause: { workflow: { step: "hotkey_bind", attempts: 1 } } },
  } }, 2)]);
  assert.match(publicJob(await finished(job)).resultMessage!, /绑定快捷键.*尝试 1 次.*快捷栏/);
});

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

async function interruptCase(action: "move" | "combat" | "hunt" | "gacha") {
  const root = await mkdtemp(path.join(os.tmpdir(), "beidou-web-job-"));
  try {
    const role = `dev/interrupt-${action}`;
    const gate = path.join(root, "stopped");
    const { job } = await startJob(role, action, action, [step(waitScript, gate)]);
    const idleStep = step(idleScript, gate);
    const stopping = startJob(role, "idle", "停止", [idleStep], { source: "agent" });
    assert.equal(activeJob(role)?.id, job.id);
    await assert.rejects(startJob(role, "idle", "停止", [idleStep]), JobBusy);
    const idle = await stopping;
    assert.notEqual(idle.job.id, job.id);
    assert.equal(getJob(idle.job.id)?.targetJobId, job.id);
    assert.deepEqual(listJobs(role).map(j => [j.id, j.source]), [[idle.job.id, "agent"], [job.id, "web"]]);
    assert.equal(idle.interrupt, true, `${action} 作业应允许停止打断`);
    assert.equal(idle.job.resultMessage, "已待命。");
    const quick = { runId: "r1", instanceId: "i1", characterId: 1, hp: 100 };
    const attempt: IdleFeedback = { kind: "interrupt", role, quick, result: idle.job };
    assert.match(idleNotice(attempt, role, quick, job, true)?.message ?? "", /停止回执.*已待命/);
    assert.equal(idleNotice(attempt, role, { ...quick, runId: "r2" }, job, true), null);
    const result = await finished(job);
    assert.equal(result.status, "cancelled");
    assert.equal(result.resultMessage, "已取消。");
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
  const result = await finished(job);
  assert.equal(result.status, "failed");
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

test("抽奖等待期间仍可停止", async () => {
  await interruptCase("gacha");
});

test("狩猎必须收到带请求编号的受理回执，空回执和其他操作的终态都不能代替", async () => {
  for (const data of [
    { status: "accepted", message: "已受理全图狩猎，请查看实时状态。", request_id: "a".repeat(32) },
    { status: "accepted", message: "已受理。" },
    { status: "completed", message: "任务已完成。", request_id: "other" },
  ]) {
    const output = JSON.stringify({ ok: true, data });
    const { job } = await startJob("dev/hunt", "hunt", "狩猎", [step("console.log(process.argv[1])", output)]);
    const result = await finished(job);
    if (data.request_id === "a".repeat(32)) {
      assert.equal(result.status, "accepted");
      assert.equal(result.huntRequestId, data.request_id);
      assert.equal(result.resultMessage, data.message);
    } else {
      assert.equal(result.status, "unknown");
      assert.match(result.resultMessage ?? "", /未收到可确认/);
    }
  }
});

test("补给区分完成和部分完成，不把受理或未知回执当作成功", async () => {
  for (const [status, message, expected] of [
    ["completed", "已核对全部适用物资，补给完成。", "succeeded"],
    ["partial", "补给部分完成，尚未达到安全库存。", "partial"],
    ["partial", "补给部分完成，仍有未补齐项目。", "partial"],
    ["accepted", "已受理。", "unknown"],
    ["unknown", "结果未知。", "unknown"],
  ]) {
    const output = JSON.stringify({ ok: true, data: { status, message } });
    const { job } = await startJob("dev/supply", "supply", "补给", [step("console.log(process.argv[1])", output)]);
    const result = await finished(job);
    assert.equal(result.status, expected);
    if (expected === "unknown") {
      assert.match(result.resultMessage ?? "", /未收到可确认/);
    } else {
      assert.equal(result.supplyStatus, status);
      assert.equal(result.resultMessage, message);
      assert.equal(result.exitCode, 0);
    }
  }
});

test("可在战斗回执前投递补给，仍排斥复活、维护和启停；空闲时停止是普通作业", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "beidou-web-job-"));
  try {
    const role = "dev/stop-normal";
    const gate = path.join(root, "stopped");
    const { job } = await startJob(role, "combat", "战斗", [step(waitScript, gate)]);
    const next = await startJob(role, "supply", "补给", [reply({ ok: true, data: { status: "completed", message: "已补给" } })]);
    assert.equal((await finished(next.job)).status, "succeeded");
    assert.equal(activeJob(role)?.id, job.id);
    await assert.rejects(withMaintenance(role, async () => {}), JobBusy);
    for (const action of ["revive", "party-invite", "close", "build", "cli", "click"] as const) {
      await assert.rejects(startJob(role, action, action, [step(idleScript, gate)]), /已有运行中的/);
    }
    const idle = await startJob(role, "idle", "停止", [step(idleScript, gate)]);
    assert.equal(idle.interrupt, true);
    assert.equal((await finished(job)).status, "cancelled");

    const plain = await startJob(role, "idle", "停止", [step(`
      console.log(JSON.stringify({ok:true,data:{status:'idle',message:'已待命。'}}));
    `)]);
    assert.equal(plain.interrupt, false);
    assert.equal((await finished(plain.job)).status, "succeeded");
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("排队回执保留请求号，不能当作停止或受理，错误命令与缺号不能确认", async () => {
  const data = { status: "queued", request_id: "a".repeat(32), message: "已排队" };
  for (const action of ["move", "combat", "hunt", "supply", "idle", "bot"] as const) {
    const { job } = await startJob("dev/queued", action, action, [reply({ ok: true, data })]);
    const result = await finished(job);
    assert.equal(result.status, "deferred");
    assert.equal(result.huntRequestId, undefined);
    assert.equal(publicJob(result).requestId, data.request_id);
    assert.match(publicJob(result).resultMessage ?? "", /尚未确认/);
    if (action === "idle") {
      const quick = { instanceId: "i", runId: "r", characterId: 1, hp: null };
      const notice = idleNotice({ role: job.role, quick, kind: "poll", jobId: job.id }, job.role, quick, result, false);
      assert.equal(notice?.tone, "pending");
      assert.match(notice?.message ?? "", /尚未确认停止/);
    }
  }
  for (const [action, payload] of [["revive", { ok: true, data }], ["idle", { ok: true, command: "status", data }],
    ["hunt", { ok: true, data: { ...data, request_id: "" } }]] as const) {
    const { job } = await startJob("dev/queued", action, action, [reply(payload)]);
    assert.equal((await finished(job)).status, "unknown");
  }
});

test("生命周期按命令和结果核对，移动、战斗和复活均不能只认受理或退出码", async () => {
  for (const [action, data] of [
    ["open", { ready: true, stage: "IN_GAME" }], ["rebuild", { ready: true, stage: "IN_GAME" }],
    ["build", { image: "sha256:123", source_revision: "abc123" }], ["close", { status: "closed", cleanup_pending: false }],
    ["move", { status: "arrived", request_id: "a".repeat(32) }], ["combat", { status: "cleared", request_id: "c".repeat(32) }], ["revive", { status: "revived" }],
  ] as const) {
    const command = ["move", "combat", "revive"].includes(action) ? undefined : action;
    for (const [payload, expected] of [
      [{ ok: true, command, data: { ...data, message: "完成" } }, "succeeded"],
      [{ ok: true, command, data: { status: "accepted", message: "已受理" } }, "unknown"],
      [{ ok: true, command: "status", data: { ...data, message: "完成" } }, "unknown"],
    ] as const) {
      const { job } = await startJob("dev/receipts", action, action, [reply(payload)]);
      assert.equal((await finished(job)).status, expected, action);
    }
  }
});

test("bot 邮箱受理不是游戏完成，错误、超时和替换分开回报", async () => {
  for (const [action, task, expected] of [
    ["bot", reply({ ok: true, data: { status: "accepted", message: "已受理", request_id: "e".repeat(32) } }), "accepted"],
    ["bot", reply({ ok: false, error: { code: "superseded", message: "被替换" } }, 2), "superseded"],
    ["bot", reply({ ok: false, error: { code: "bot_not_confirmed", message: "未确认" } }, 2), "unknown"],
    ["bot", reply({ ok: true, data: { status: "accepted", message: "无编号" } }), "unknown"],
    ["move", reply({ ok: false, error: { code: "move_not_confirmed", message: "未确认" } }, 2), "unknown"],
    ["combat", reply({ ok: false, error: { code: "superseded", message: "被替换" } }, 2), "superseded"],
    ["open", reply({ ok: false, error: { code: "input_busy", message: "私密诊断" } }), "failed"],
    ["hunt", { ...step("setInterval(() => {}, 5000)"), timeoutMs: 50 }, "unknown"],
  ] as const) {
    const { job } = await startJob("dev/bot", action, "dev/bot 机器人 follow", [task]);
    const result = publicJob(await finished(job));
    assert.equal(result.status, expected);
    if (expected === "failed") {
      assert.equal(result.errorCode, "input_busy");
      assert.match(result.resultMessage ?? "", /主控/);
    }
    if (expected === "accepted") assert.match(result.label, /follow/);
  }
});

test("错误目标和失效目标不能取消已受理狩猎", async t => {
  const role = "dev/target";
  const id = "0123456789abcdef".repeat(2);
  const { serve } = testRepository(t);
  await serve("target", (_, progress) => {
    progress({ requestId: id });
    return { ok: true, data: { status: "accepted", message: "已受理", request_id: id } };
  }, "r1");
  const plan = actionSteps(parseRole("dev", "target"), { action: "hunt" });
  const { job } = await startJob(role, "hunt", plan.label, plan.steps, { source: "director", runId: "r1" });
  const hunt = await finished(job);
  assert.equal(hunt.requestId, id);
  assert.equal(activeJob(role), null);
  const stop = (role: string, target: string) => startJob(role, "idle", "停止", [
    reply({ ok: true, data: { status: "idle", message: "已停止", target_request_id: target } }),
  ], { targetJobId: job.id });
  await assert.rejects(stop("dev/other", id), JobBusy);
  assert.equal((await finished((await stop(role, "other")).job)).status, "unknown");
  assert.equal(getJob(job.id)?.status, "accepted");
  assert.equal((await finished((await stop(role, id)).job)).status, "succeeded");
  assert.equal(getJob(job.id)?.status, "cancelled");
  await assert.rejects(stop(role, id), JobBusy);
});

test("回执与发布的请求号不一致时不得确认狩猎或重发", async t => {
  const { serve } = testRepository(t);
  const requests = await serve("mismatch", (_, progress) => {
    progress({ requestId: "e".repeat(32) });
    return { ok: true, data: { status: "accepted", request_id: "a".repeat(32), message: "其他请求" } };
  });
  const role = parseRole("dev", "mismatch");
  const plan = actionSteps(role, { action: "hunt" });
  const { job } = await startJob(role.id, "hunt", plan.label, plan.steps);
  assert.equal((await finished(job)).status, "unknown");
  assert.deepEqual(requests, [{ action: "hunt" }]);
});

test("已发出的请求遇到断线只报告未知，旧运行不向新服务投递", async t => {
  const { serve } = testRepository(t);
  const requests = await serve("detached", (_, progress) => {
    progress({ requestId: "d".repeat(32) });
    return null;
  }, "current");
  const role = parseRole("dev", "detached");
  const plan = actionSteps(role, { action: "hunt" });
  const start = async (runId: string) => finished((await startJob(role.id, "hunt", plan.label, plan.steps, { runId })).job);
  assert.equal((await start("previous")).errorCode, "target_changed");
  assert.equal(requests.length, 0);
  assert.partialDeepStrictEqual(await start("current"), { status: "unknown", errorCode: "action_unknown", requestId: "d".repeat(32) });
  assert.deepEqual(requests, [{ action: "hunt" }]);
});

test("请求号不能被后来的进度帧或其他请求的错误回执替换", async t => {
  const { serve } = testRepository(t);
  for (const kind of ["progress", "failure"]) {
    const requests = await serve(kind, (_, progress) => {
      progress({ requestId: "a".repeat(32) });
      if (kind === "progress") progress({ requestId: "b".repeat(32) });
      return { ok: false, error: { code: "cancelled", message: "其他请求", details: { request_id: "b".repeat(32) } } };
    });
    const role = parseRole("dev", kind);
    const plan = actionSteps(role, { action: "hunt" });
    const { job } = await startJob(role.id, "hunt", plan.label, plan.steps);
    assert.partialDeepStrictEqual(await finished(job), { status: "unknown", requestId: "a".repeat(32) });
    assert.equal(requests.length, 1);
  }
});
