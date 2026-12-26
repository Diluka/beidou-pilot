import { randomUUID } from "node:crypto";
import type { IncomingMessage, Server as HttpServer } from "node:http";
import { Server, type Socket } from "socket.io";
import { expectedOrigin } from "../remote-path.mjs";
import type { SharedAdvice } from "./advice.ts";
import { authenticateBot, botNetwork, hasWorkbench } from "./bindings.ts";
import { UPSTREAM_EVENTS, validateEvent, type BotSource, type CoopEvent, type CoopMessage, type MissionContext } from "./protocol.ts";
import type { SupportReply, SupportVisible } from "./support.ts";
import { parseView, subscribeView } from "./views.ts";

type Ack = {
  ok: boolean; code?: string; cursor?: number; committed?: number[]; cursors?: Record<string, number>;
  advice?: SharedAdvice; support?: SupportReply; advisory_version?: 1;
};
export type GatewayRuntime = {
  onBot(event: CoopEvent, message: CoopMessage): Promise<Ack>;
  onDisconnect(source: BotSource): void;
  context?(source: BotSource): MissionContext | undefined;
};
export type Gateway = {
  serverId: string;
  current?(state: CoopMessage<"state.update">, now: number): boolean;
  supportVisible?: SupportVisible;
  send(event: CoopEvent, message: CoopMessage): boolean;
  close(): Promise<void>;
};
type Options = { root: string; authenticated(request: IncomingMessage): Promise<boolean> };
type Machine = NonNullable<ReturnType<typeof authenticateBot>>;
type Peer = {
  socket: Socket; machine: Machine; source: BotSource; capabilities: string[];
  synced: boolean;
  assignment?: CoopMessage<"assignment.update" | "assignment.cancel">;
};

export function socketPath(url?: string) {
  // Match Engine.IO's path prefix, even for a malformed request. Only Engine.IO
  // may reject such an upgrade; do not let ws send a second HTTP response.
  return url?.startsWith("/socket.io/") === true;
}

function room({ environment, workbench }: BotSource) {
  return `bot:${environment}:${workbench}`;
}

const mismatch = { ok: false, code: "identity_mismatch" };
export function attachGateway(server: HttpServer, runtime: GatewayRuntime, { root, authenticated }: Options): Gateway {
  const serverId = randomUUID();
  const io = new Server(server, {
    transports: ["websocket"], serveClient: false, destroyUpgrade: false,
    allowRequest: (req, accept) => accept(null, req.url?.split("?", 1)[0] === "/socket.io/"),
  });
  io.use((_, next) => next(new Error("unsupported_namespace")));
  const bots = io.of("/bots");
  const peers = new Map<string, Peer>();
  const credentials = new WeakMap<Socket, Machine>();
  bots.use((socket, next) => {
    const machine = authenticateBot(root, socket.request, socket.handshake.auth);
    if (!machine) return next(new Error(mismatch.code));
    credentials.set(socket, machine);
    next();
  });
  bots.on("connection", socket => {
    const machine = credentials.get(socket)!;
    const key = room(machine.binding);
    let peer: Peer | undefined;
    let entered = false;
    let sequence = 0;
    const pending = new Set<string>();
    const recheck = setInterval(() => {
      if (!machine.current()) socket.disconnect(true);
    }, 2000).unref();
    socket.on("disconnect", () => {
      clearInterval(recheck);
      if (peer && peers.get(key) === peer) {
        peers.delete(key);
        runtime.onDisconnect(peer.source);
      }
    });

    async function receive(event: typeof UPSTREAM_EVENTS[number], raw: unknown): Promise<Ack> {
      if (!socket.connected || !machine.current()) return mismatch;
      const now = Date.now();
      if (event === "session.hello") {
        const checked = validateEvent(event, raw, { binding: machine.binding, now });
        if (!checked.ok) return checked;
        const { source, payload: { capabilities } } = checked.message;
        if (!machine.matches(source, now)) return mismatch;
        const old = peers.get(key);
        if (old && old.socket !== socket) old.socket.disconnect(true);
        if (peer) runtime.onDisconnect(peer.source);
        peer = { socket, machine, source, capabilities, synced: false };
        peers.set(key, peer);
        const result = await runtime.onBot(event, checked.message);
        if (!socket.connected || !machine.current() || !result.ok) {
          socket.disconnect(true);
          return mismatch;
        }
        entered ||= !!source.sessionId;
        void socket.join(key);
        const payload = { capabilities, cursors: source.sessionId ? result.cursors ?? {} : {} };
        const snapshot: CoopMessage<"sync.snapshot"> = {
          v: 1, messageId: randomUUID(), sequence: ++sequence, observedAt: Date.now(), context: {},
          source: { environment: source.environment, serverId }, target: source, payload,
        };
        socket.emit("sync.snapshot", snapshot);
        peer.synced = true;
        return { ok: true, ...payload, advisory_version: 1 };
      }
      if (!peer?.synced || peers.get(key) !== peer) return mismatch;
      const historical = event === "telemetry.samples";
      const presence = event === "presence.heartbeat";
      if (!presence && !historical && (!peer.source.sessionId || !machine.matches(peer.source, now))) return mismatch;
      const checked = validateEvent(event, raw, {
        binding: historical || presence ? machine.binding : peer.source, now, capabilities: peer.capabilities,
        context: event === "fact.observed" || event === "barrier.ready" ? runtime.context?.(peer.source) : peer.assignment?.context,
        assignment: peer.assignment?.payload,
      });
      if (!checked.ok) return checked;
      const { source, payload } = checked.message;
      if ((presence || historical) && ((source.sessionId && source.sessionId !== peer.source.sessionId) ||
          !machine.matches(source, now))) return mismatch;
      if (historical && (!entered || !("samples" in payload) || payload.samples[0].character_id !== machine.characterId)) return mismatch;
      return runtime.onBot(event, checked.message);
    }
    socket.onAny((event: string, raw: unknown, ack?: unknown) => {
      const reply = (value: Ack) => { if (typeof ack === "function") ack(value); };
      const upstream = UPSTREAM_EVENTS.find(e => e === event);
      if (!upstream) return reply({ ok: false, code: "unsupported_event" });
      // Keep a slow telemetry commit from queuing stale state or blocking cancellation.
      if (pending.has(event)) return reply({ ok: false, code: "busy" });
      pending.add(event);
      void receive(upstream, raw).then(reply, () => {
        if (upstream === "session.hello") socket.disconnect(true);
        console.error(`[coop:${key}] ${event} 处理失败，未确认提交。`);
        reply({ ok: false, code: "unavailable" });
      }).finally(() => pending.delete(event));
    });
  });

  const browsers = io.of("/console");
  async function authorized(socket: Socket) {
    const request = socket.request;
    if (botNetwork(request) || request.headers.origin !== expectedOrigin(request)) return false;
    try {
      return await authenticated(request);
    } catch {
      console.error("协作控制台会话复核失败，已拒绝访问。");
      return false;
    }
  }
  browsers.use((socket, next) => {
    void authorized(socket).then(ok => next(ok ? undefined : new Error("unauthorized")));
  });
  browsers.on("connection", socket => {
    let unsubscribe: (() => void) | undefined;
    let generation = 0;
    function clear() {
      ++generation;
      unsubscribe?.();
      unsubscribe = undefined;
    }
    const recheck = setInterval(async () => {
      if (!await authorized(socket)) socket.disconnect(true);
    }, 5000).unref();
    socket.on("disconnect", () => { clearInterval(recheck); clear(); });
    socket.on("view.unsubscribe", clear);
    socket.on("view.subscribe", async (value: unknown, ack?: unknown) => {
      clear();
      const version = generation;
      const view = parseView(value);
      const allowed = () => view && (view.view === "fleet" || hasWorkbench(root, view.environment, view.workbench));
      const valid = allowed() && await authorized(socket);
      if (generation !== version) return;
      if (!view || !valid) {
        if (typeof ack === "function") ack({ ok: false, code: "unauthorized" });
        return socket.disconnect(true);
      }
      unsubscribe = subscribeView(view, async update => {
        const valid = allowed() && await authorized(socket);
        if (generation !== version) return;
        if (!valid) return socket.disconnect(true);
        socket.emit("view.updated", update);
      }, root);
      if (typeof ack === "function") ack({ ok: true });
    });
  });

  function connected(source: BotSource) {
    const peer = peers.get(room(source));
    if (peer?.synced && peer.source.sessionId === source.sessionId && peer.source.runId === source.runId &&
        peer.source.instanceId === source.instanceId && peer.source.characterId === source.characterId &&
        peer.machine.current()) return peer.machine;
  }

  return {
    serverId,
    current(state, now) {
      return connected(state.source)?.matches(state.source, now, state) ?? false;
    },
    supportVisible(state, now) {
      return connected(state.source)?.supportVisible(state, now);
    },
    send(event, message) {
      if ((event !== "assignment.update" && event !== "assignment.cancel") || !("target" in message)) return false;
      const peer = peers.get(room(message.target));
      const now = Date.now();
      if (!peer?.synced || !peer.source.sessionId || !peer.machine.current() || !peer.machine.matches(peer.source, now)) return false;
      const plan = message as CoopMessage<typeof event>;
      const checked = validateEvent(event, plan, {
        binding: peer.source, now, serverId, context: plan.context, assignment: plan.payload, capabilities: peer.capabilities,
      });
      if (!checked.ok) return false;
      peer.assignment = checked.message;
      return peer.socket.emit(event, checked.message);
    },
    close: () => io.close(),
  };
}
