import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { setTimeout } from "node:timers/promises";
import test from "node:test";
import { sendBotCommand } from "../lib/bot-mailbox.ts";

const role = { environment: "dev", name: "probe", id: "dev/probe" } as const;

async function publishReceipt(queue: string, receipt: "done" | "rejected", content: string) {
  for (let attempt = 0; attempt < 100; attempt++) {
    for (let slot = 1; slot <= 8; slot++) {
      const file = path.join(queue, `slot${slot}.cmd`);
      try {
        const id = readFileSync(file, "utf8").match(/^id=([^\n]+)$/m)?.[1];
        if (id) {
          writeFileSync(path.join(queue, receipt, id), content);
          rmSync(file);
          return;
        }
      } catch { /* wait for atomic mailbox publication */ }
    }
    await setTimeout(10);
  }
  assert.fail("邮箱命令未发布到槽位");
}

test("内部邮箱读取带换行的完成和拒绝回执", async t => {
  const root = mkdtempSync(path.join(tmpdir(), "beidou-mailbox-"));
  const previous = process.env;
  process.env = { ...previous, BEIDOU_REPOSITORY_ROOT: root };
  t.after(() => { process.env = previous; rmSync(root, { recursive: true, force: true }); });
  execFileSync("git", ["init", "-q"], { cwd: root });
  const queue = path.join(root, "private/workbenches/dev/probe/bot/queue");
  mkdirSync(path.join(queue, "done"), { recursive: true });
  mkdirSync(path.join(queue, "rejected"), { recursive: true });

  const completed = sendBotCommand(role, "follow", "owner", 10);
  await publishReceipt(queue, "done", "ok\n");
  assert.equal((await completed).content, "ok");

  const rejected = sendBotCommand(role, "follow", "owner", 10);
  await publishReceipt(queue, "rejected", "rejected=superseded\n");
  assert.equal((await rejected).content, "rejected=superseded");
});
