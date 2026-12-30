import { randomUUID } from "node:crypto";
import { link, readFile, stat, unlink, writeFile } from "node:fs/promises";
import path from "node:path";
import type { WorkbenchRole } from "./contracts.ts";
import { mainCheckout, repositoryRoot } from "./processes.ts";

export type BotMailboxKind = "follow" | "hunt" | "stay" | "status" | "stop" | "kpq";

async function storageRoot() {
  return process.env.BEIDOU_REPOSITORY_ROOT ? repositoryRoot() : mainCheckout();
}

export async function sendBotCommand(role: WorkbenchRole, kind: BotMailboxKind, target?: string, ttl = 10) {
  const queue = path.join(await storageRoot(), "private", "workbenches", role.environment, role.name, "bot", "queue");
  const queueStat = await stat(queue);
  if (!queueStat.isDirectory()) throw new Error("机器人邮箱目录无效。");
  await Promise.all(["done", "rejected"].map(async name => {
    const item = await stat(path.join(queue, name));
    if (!item.isDirectory()) throw new Error("机器人邮箱回执目录无效。");
  }));
  const id = randomUUID().replaceAll("-", "");
  const temporary = path.join(queue, `.internal-send-${id}.tmp`);
  const content = [`id=${id}`, `kind=${kind}`, `ttl=${ttl}`, "source=host", `created_ms=${Date.now()}`,
    ...(target === undefined ? [] : [`target=${target}`]), ""].join("\n");
  await writeFile(temporary, content, { encoding: "utf8", flag: "wx", mode: 0o600 });
  let slot: string | undefined;
  try {
    for (let index = 1; index <= 8; index++) {
      const candidate = path.join(queue, `slot${index}.cmd`);
      try { await link(temporary, candidate); slot = candidate; break; }
      catch (error) { if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw error; }
    }
  } finally { await unlink(temporary).catch(() => undefined); }
  if (!slot) throw new Error("机器人邮箱已满，命令未发布。");
  const deadline = Date.now() + 3_000;
  while (Date.now() < deadline) {
    for (const receipt of ["done", "rejected"] as const) {
      const file = path.join(queue, receipt, id);
      try { await stat(file); return { id, slot: path.basename(slot), receipt, content: (await readFile(file, "utf8")).trimEnd() }; }
      catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
    }
    await new Promise(resolve => setTimeout(resolve, 50));
  }
  throw new Error("机器人命令回执等待超时；命令可能仍在处理，请先核对作业和角色状态。");
}
