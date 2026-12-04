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

test("只允许待命打断已受理的移动，原移动仍保留自己的终态", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "beidou-web-job-"));
  try {
    const role = "dev/interrupt-test";
    const gate = path.join(root, "stopped");
    const { job } = await startJob(role, "move", "前往", [step(`
      const fs = require('node:fs');
      console.error('移动请求已受理，正在等待到达确认。');
      const timer = setInterval(() => {
        if (!fs.existsSync(process.argv[1])) return;
        clearInterval(timer);
        console.log(JSON.stringify({ok:false,error:{message:'移动已取消。'}}));
        process.exitCode = 1;
      }, 10);
    `, gate)]);
    const idleStep = step(`
      require('node:fs').writeFileSync(process.argv[1], '');
      console.log(JSON.stringify({ok:true,data:{status:'idle',message:'已待命。'}}));
    `, gate);
    await assert.rejects(startJob(role, "idle", "待命", [idleStep]), /已有运行中的/);
    for (let i = 0; i < 100 && !getJob(job.id)?.moveAccepted; i++) await setTimeout(10);
    assert.equal(getJob(job.id)?.moveAccepted, true);
    for (const action of ["revive", "supply", "quest"] as const) {
      await assert.rejects(startJob(role, action, action, [idleStep]), /已有运行中的/);
    }
    const idle = await startJob(role, "idle", "待命", [idleStep]);
    assert.equal(idle.interrupt, true);
    assert.equal(idle.job.resultMessage, "已待命。");
    for (let i = 0; i < 100 && getJob(job.id)?.status !== "failed"; i++) await setTimeout(10);
    assert.equal(getJob(job.id)?.status, "failed");
    assert.equal(getJob(job.id)?.resultMessage, "移动已取消。");
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
