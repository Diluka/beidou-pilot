import { lstat, open, realpath } from "node:fs/promises";
import { createConnection } from "node:net";
import path from "node:path";
import { z } from "zod";
import type { ActionRequest } from "./contracts.ts";
import { publication } from "./coop/bindings.ts";
import { mainCheckout } from "./processes.ts";
import { clientCharacterId } from "./workbench-config.ts";

export type ClientAction = Exclude<ActionRequest, { action: "open" | "close" | "build" | "rebuild" | "cli" | "click" | "idle" | "bot" }>
  | (Extract<ActionRequest, { action: "bot" }> & { sessionId: string })
  | { action: "idle"; ifRequestId?: string };
type Query = { action: "status" | "snapshot" | "party" | "quests" | "stage" | "run" } | { action: "facts"; sections: string[] };
const registration = z.object({
  run_id: z.string().regex(/^[a-zA-Z0-9][\w.-]*$/), container_id: z.string().regex(/^[a-f0-9]{64}$/),
  image: z.string().min(1), character_id: z.int32().positive().nullish(), world: z.int().default(0),
});
const progress = z.union([
  z.strictObject({ requestId: z.string().regex(/^[a-f0-9]{32}$/) }),
  z.strictObject({ moveAccepted: z.literal(true) }),
  z.strictObject({ message: z.string() }),
]);
const reply = z.discriminatedUnion("ok", [
  z.object({ ok: z.literal(true), data: z.record(z.string(), z.unknown()), targets: z.unknown().optional(),
    bot: z.object({ ready: z.boolean(), reason: z.string().nullable(), management: z.string().optional(),
      lpq: z.object({ level: z.int().min(1).max(11) }).optional(),
      canReceive: z.boolean().optional(), receiver: z.object({
        sessionId: z.string().regex(/^[a-f0-9]{32}$/), characterId: z.int32().positive(),
        scene: z.object({ mapId: z.int32().nonnegative(), generation: z.int().positive() }).optional(),
      }).optional() }).optional() }),
  z.object({ ok: z.literal(false), error: z.object({ code: z.string(), message: z.string(), details: z.unknown().optional() }) }),
]);
export type ClientProgress = z.infer<typeof progress>;
export type ClientReply = z.infer<typeof reply>;

export async function callClient(id: string, request: ClientAction | Query, timeoutMs: number,
  expectedRun?: string, onProgress?: (event: ClientProgress) => void): Promise<ClientReply> {
  const match = /^(dev|live)\/[A-Za-z0-9][A-Za-z0-9_.-]*$/.exec(id);
  if (!match) throw new Error("无效的工作台标识。");
  const directory = path.join(mainCheckout(), "private/workbenches", id);
  const runtime = path.join(directory, "runtime/default");
  const characterId = await clientCharacterId(directory);
  const host = registration.safeParse(publication(path.join(runtime, "host.json"))?.data).data;
  const unavailable = { ok: false, error: { code: "client_service_unavailable", message: "未连接到本轮客户端服务，请核对运行状态及镜像版本。" } } as const;
  if (!host) return unavailable;
  if ((expectedRun !== undefined && host.run_id !== expectedRun) || characterId !== (host.character_id ?? null) || host.world !== 0) {
    return { ok: false, error: { code: "target_changed", message: "工作台运行身份已变化，未提交操作。" } };
  }
  const state = path.join(runtime, host.run_id, "state");
  let sent = false;
  try {
    if (await realpath(/* turbopackIgnore: true */ state) !== state || !(await lstat(path.join(state, "client.sock"))).isSocket()) return unavailable;
    // 宿主检出路径加运行编号常超过 Linux 套接字路径上限。用已核对的目录描述符缩短路径。
    const folder = await open(state, "r");
    try {
      const socket = createConnection(`/proc/self/fd/${folder.fd}/client.sock`);
      const timer = setTimeout(() => socket.destroy(new Error("客户端服务等待超时。")), timeoutMs);
      try {
        socket.setEncoding("utf8");
        socket.once("connect", () => {
          sent = true;
          socket.write(JSON.stringify({ version: 1, environment: match[1], runId: host.run_id, containerId: host.container_id,
            image: host.image, characterId: host.character_id ?? null, request }) + "\n");
        });
        let pending = "";
        let published: string | undefined;
        let bytes = 0;
        for await (const chunk of socket) {
          bytes += Buffer.byteLength(chunk);
          if (bytes > 16 * 1024 * 1024) throw new Error("客户端响应过长。");
          const lines = (pending + chunk).split("\n");
          pending = lines.pop()!;
          for (const line of lines) {
            const frame: unknown = JSON.parse(line);
            if (frame && typeof frame === "object" && "progress" in frame) {
              const event = progress.parse(frame.progress);
              if ("requestId" in event) {
                if (published && published !== event.requestId) throw new Error("本次操作的请求号已变化。");
                published = event.requestId;
              }
              onProgress?.(event);
            } else {
              const result = reply.parse(frame);
              if (result.ok && request.action === "facts" && result.data.character_id !== characterId) {
                return { ok: false, error: { code: "target_changed", message: "客户端读数不属于当前角色。" } };
              }
              if (result.ok && (request.action === "status" || request.action === "run") &&
                  (result.data.run_id !== host.run_id || (result.bot?.receiver && result.bot.receiver.characterId !== host.character_id))) {
                return { ok: false, error: { code: "target_changed", message: "客户端响应不属于当前运行。" } };
              }
              return result;
            }
          }
        }
        throw new Error("未收到客户端终态。");
      } finally {
        clearTimeout(timer);
        socket.destroy();
      }
    } finally {
      await folder.close();
    }
  } catch {
    // 连接建立前可以确定没有投递。写出后即使对端断开，也不能改走其他入口或再次提交。
    return sent ? { ok: false, error: { code: "action_unknown", message: "未收到有效客户端回执，请核对现场，不要重发。" } } : unavailable;
  }
}
