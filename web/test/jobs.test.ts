import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { setTimeout } from "node:timers/promises";
import { getJob, startJob } from "../lib/jobs.ts";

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

async function interruptCase(action: "move" | "combat") {
  const root = await mkdtemp(path.join(os.tmpdir(), "beidou-web-job-"));
  try {
    const role = `dev/interrupt-${action}`;
    const gate = path.join(root, "stopped");
    const { job } = await startJob(role, action, action, [step(waitScript, gate)]);
    const idleStep = step(idleScript, gate);
    const idle = await startJob(role, "idle", "停止", [idleStep]);
    assert.equal(idle.interrupt, true, `${action} 作业应允许停止打断`);
    assert.equal(idle.job.resultMessage, "已待命。");
    const expected = action === "combat" ? "cancelled" : "failed";
    for (let i = 0; i < 100 && getJob(job.id)?.status !== expected; i++) await setTimeout(10);
    assert.equal(getJob(job.id)?.status, expected);
    assert.equal(getJob(job.id)?.resultMessage, "已取消。");
  } finally {
    await rm(root, { recursive: true, force: true });
  }
}

test("停止可打断已受理的移动", async () => {
  await interruptCase("move");
});

test("停止可打断进行中的战斗作业", async () => {
  await interruptCase("combat");
});

test("作业运行期间只有停止可以提交，停止在没有活动作业时是普通作业", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "beidou-web-job-"));
  try {
    const role = "dev/stop-normal";
    const gate = path.join(root, "stopped");
    const { job } = await startJob(role, "combat", "战斗", [step(waitScript, gate)]);
    for (const action of ["revive", "supply", "quest"] as const) {
      await assert.rejects(startJob(role, action, action, [step(idleScript, gate)]), /已有运行中的/);
    }
    const idle = await startJob(role, "idle", "停止", [step(idleScript, gate)]);
    assert.equal(idle.interrupt, true);
    for (let i = 0; i < 100 && getJob(job.id)?.status !== "cancelled"; i++) await setTimeout(10);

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
