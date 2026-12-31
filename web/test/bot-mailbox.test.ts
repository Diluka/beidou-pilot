import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { setTimeout } from "node:timers/promises";
import test from "node:test";
import { sendBotCommand } from "../lib/bot-mailbox.ts";

const role = { environment: "dev", name: "probe", id: "dev/probe" } as const;

async function publishReceipt(queue: string, receipt: "done" | "rejected" | "pending", content: string) {
  for (let attempt = 0; attempt < 100; attempt++) {
    for (let slot = 1; slot <= 8; slot++) {
      const file = path.join(queue, `slot${slot}.cmd`);
      try {
        const id = readFileSync(file, "utf8").match(/^id=([^\n]+)$/m)?.[1];
        if (id) {
          if (receipt === "pending") {
            writeFileSync(path.join(queue, "..", "state.json"), JSON.stringify({ pending_command_id: id }));
            return id;
          }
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

  const receiver = { sessionId: "f".repeat(32), characterId: 7 };
  const completed = sendBotCommand(role, "follow", "owner", 10, receiver, true);
  await publishReceipt(queue, "done", "ok\n");
  assert.partialDeepStrictEqual(await completed, { receipt: "done", content: "ok" });

  const rejected = sendBotCommand(role, "follow", "owner", 10, receiver, true);
  await publishReceipt(queue, "rejected", "rejected=superseded\n");
  assert.partialDeepStrictEqual(await rejected, { receipt: "rejected", content: "rejected=superseded" });
  await assert.rejects(sendBotCommand(role, "hunt", undefined, 300, receiver, false), /当前地图/);
  const queued = await sendBotCommand(role, "hunt", undefined, 300,
    { ...receiver, scene: { mapId: 42, generation: 3 } }, false);
  assert.ok("status" in queued && queued.status === "queued");
  const content = readFileSync(path.join(queue, "slot1.cmd"), "utf8");
  assert.ok(content.includes(`id=${queued.request_id}\nkind=hunt\nttl=300\n`));
  assert.ok(content.includes(`session_id=${receiver.sessionId}\ncharacter_id=7\nmap_id=42\nscene_generation=3\n`));
  rmSync(path.join(queue, "slot1.cmd"));
  const waiting = sendBotCommand(role, "follow", "owner", 10, receiver, true);
  const id = await publishReceipt(queue, "pending", "");
  assert.partialDeepStrictEqual(await waiting, { status: "queued", request_id: id });
});
