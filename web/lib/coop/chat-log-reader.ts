import { MessageChannel, type MessagePort, type Worker } from "node:worker_threads";
import type { Environment } from "../fleet/protocol.ts";
import type { ChatLogView } from "./chat-log-view.ts";

export type ChatLogQuery = { event: "chat.log"; id?: string; sessionId?: string; reply: MessagePort };
type Source = { model: string; worker?: Worker };

// server.mjs and the bundled route share the main thread, not a module cache.
const runtime = globalThis as typeof globalThis & { beidouChatLogs?: Map<Environment, Source> };
const sources = runtime.beidouChatLogs ??= new Map<Environment, Source>();

export function registerChatLog(environment: Environment, worker: Worker, model: string) {
  const source: Source = { model, worker };
  sources.set(environment, source);
  worker.once("exit", () => { source.worker = undefined; });
}

export async function readChatLog(environment: Environment, id?: string, sessionId?: string): Promise<ChatLogView> {
  const source = sources.get(environment);
  if (!source) return { mode: "disabled", rows: [] };
  const { model, worker } = source;
  const waiting: ChatLogView = { mode: "waiting", model, rows: [] };
  if (!worker) return waiting;
  const { port1, port2 } = new MessageChannel();
  return new Promise<ChatLogView>(resolve => {
    const timeout = setTimeout(() => port1.close(), 1000);
    port1.once("message", (view: Pick<ChatLogView, "rows" | "session" | "detail">) => {
      const result: ChatLogView = { mode: "ready", model, rows: view.rows };
      if (view.session) result.session = view.session;
      if (view.detail) result.detail = view.detail;
      resolve(result);
      port1.close();
    });
    port1.once("close", () => {
      clearTimeout(timeout);
      resolve(waiting);
    });
    worker.postMessage({ event: "chat.log", id, sessionId, reply: port2 } satisfies ChatLogQuery, [port2]);
  });
}
