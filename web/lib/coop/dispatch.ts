import { MessageChannel, type MessagePort, type Worker } from "node:worker_threads";
import type { Environment } from "../fleet/protocol.ts";
import type { CoopEvent, CoopMessage } from "./protocol.ts";
import type { Plan } from "./mission/model.ts";

type Ack = { ok: boolean; code?: string };
export type FleetInput =
  | { event: "session.hello"; message: CoopMessage<"session.hello">; serverId: string }
  | { event: "state.update"; message: CoopMessage<"state.update"> }
  | { event: "assignment.result"; message: CoopMessage<"assignment.result">; reply: MessagePort }
  | { event: "disconnect"; bot: string };

// Only the authenticated gateway calls receive. The worker holding the environment
// flock is the only producer; a failed send must never select a file fallback.
export class FleetDispatch {
  private readonly workers = new Map<Environment, Worker>();
  private readonly hellos = new Map<string, CoopMessage<"session.hello">>();
  private readonly serverId: string;
  private readonly send: (event: CoopEvent, message: CoopMessage) => boolean;

  constructor(serverId: string, send: (event: CoopEvent, message: CoopMessage) => boolean) {
    this.serverId = serverId;
    this.send = send;
  }

  addWorker(environment: Environment, worker: Worker) {
    this.workers.set(environment, worker);
    for (const message of this.hellos.values()) {
      if (message.source.environment === environment) this.receive("session.hello", message);
    }
    worker.once("exit", () => {
      if (this.workers.get(environment) === worker) this.workers.delete(environment);
    });
    worker.on("message", (plan: Plan) => {
      if (this.workers.get(environment) !== worker || plan.target.environment !== environment ||
          plan.source.serverId !== this.serverId || plan.expiresAt <= Date.now()) return;
      const event = plan.payload.assignment.phase === "release" ? "assignment.cancel" : "assignment.update";
      // A stale send can race a new hello. Only a gateway disconnect may drop that
      // peer; the existing lease/handshake timeout bounds an unconfirmed send.
      this.send(event, plan);
    });
  }

  receive(event: "state.update" | "session.hello", message: CoopMessage): Ack;
  receive(event: CoopEvent, message: CoopMessage): Ack | Promise<Ack>;
  receive(event: CoopEvent, message: CoopMessage): Ack | Promise<Ack> {
    if (event === "session.hello") {
      const hello = message as CoopMessage<"session.hello">;
      this.hellos.set(`${hello.source.environment}/${hello.source.workbench}`, hello);
    }
    const worker = this.workers.get(message.source.environment);
    if (!worker) return { ok: false, code: "worker_unavailable" };
    if (event === "assignment.result") {
      // Only receipts await a checkpoint. A lost IPC reply lets bot-link retry
      // the same message; state observations never queue behind a slow write.
      const { port1, port2 } = new MessageChannel();
      return new Promise<Ack>(resolve => {
        const timeout = setTimeout(() => port1.close(), 1000);
        port1.once("message", (ack: Ack) => { resolve(ack); port1.close(); });
        port1.once("close", () => {
          clearTimeout(timeout);
          resolve({ ok: false, code: "worker_unavailable" });
        });
        worker.postMessage({ event, message, reply: port2 }, [port2]);
      });
    }
    if (event !== "session.hello" && event !== "state.update") {
      return { ok: false, code: "unsupported_event" };
    }
    worker.postMessage({ event, message, serverId: this.serverId });
    return { ok: true };
  }

  disconnect(environment: Environment, workbench: string) {
    this.hellos.delete(`${environment}/${workbench}`);
    this.workers.get(environment)?.postMessage({ event: "disconnect", bot: `${environment}/${workbench}` });
  }
}
