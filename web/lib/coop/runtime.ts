import type { Worker } from "node:worker_threads";
import type { Environment } from "../fleet/protocol.ts";
import { createAnalytics } from "./analytics/index.ts";
import { FleetDispatch } from "./dispatch.ts";
import type { Gateway, GatewayRuntime } from "./gateway.ts";
import type { BotSource, CoopMessage } from "./protocol.ts";
import { CoopStore, StoreError } from "./store.ts";
import { refreshTactics } from "./tactics/refresh.ts";
import { refreshHuntView } from "./views.ts";

// One runtime per HTTP server. Workers, not socket handlers, own the per-environment leases.
export function createRuntime(root: string) {
  const store = new CoopStore();
  const analytics = createAnalytics(store, root);
  const unsubscribe = analytics.subscribe(refreshHuntView);
  const recent = new Map<string, { id: string; sequence: number; expires: number }>();
  let dispatch: FleetDispatch;
  let closed = false;
  let health: ReturnType<CoopStore["health"]> | undefined;

  async function refresh() {
    const status = await store.probe();
    if (closed) return;
    if (status !== health) {
      console.log(`[coop] Redis: ${status}`);
      health = status;
    }
    if (status !== "ready") return;
    await Promise.all((["dev", "live"] as const).map(environment => refreshTactics(root, environment, store)));
  }

  function update() {
    const now = Date.now();
    for (const [key, mark] of recent) if (mark.expires <= now) recent.delete(key);
    void refresh().catch(error => console.error("[coop] 后台预演未更新", error));
  }
  update();
  const timer = setInterval(update, 2000);
  timer.unref();

  const onBot: GatewayRuntime["onBot"] = async (event, message) => {
    if (closed) return { ok: false, code: "offline" };
    if (event === "telemetry.samples") {
      // No optimistic ACK: a failed or ambiguous commit must be replayable from the local log.
      try {
        return await analytics.ingest(message as CoopMessage<"telemetry.samples">);
      } catch (error) {
        if (!(error instanceof StoreError)) throw error;
        return { ok: false, code: error.reason };
      }
    }
    if (event === "presence.heartbeat" || event === "state.update") {
      const snapshot = message as CoopMessage<"presence.heartbeat" | "state.update">;
      const { environment, workbench, runId, instanceId, characterId, sessionId } = snapshot.source;
      const ttl = snapshot.expiresAt - Date.now();
      if (ttl <= 0) return { ok: false, code: "expired" };
      // A reconnect can resend the last publication. Do not count it as a second observation.
      const key = JSON.stringify([event, environment, workbench, runId, instanceId, characterId, sessionId]);
      const previous = recent.get(key);
      if (previous?.id === snapshot.messageId) return { ok: true, code: "duplicate" };
      if (previous && previous.sequence >= snapshot.sequence) return { ok: false, code: "stale_sequence" };
      if (event === "state.update") {
        const result = dispatch.receive(event, message);
        if (!result.ok) return result;
      }
      recent.set(key, { id: snapshot.messageId, sequence: snapshot.sequence, expires: snapshot.expiresAt });
      // Diagnostic projections only. A missing cache cannot block control or extend freshness.
      if (store.health() === "ready") {
        const kind = event === "state.update" ? "state" : "presence";
        void store.set(environment, `bots:${workbench}:${kind}`, JSON.stringify(snapshot), ttl).catch(error => {
          if (!(error instanceof StoreError) || error.reason === "rejected") console.error("[coop] 状态投影未保存", error);
        });
      }
      return { ok: true };
    }
    if (event === "session.hello") {
      const result = dispatch.receive(event, message);
      const hello = message as CoopMessage<"session.hello">;
      if (!result.ok || store.health() !== "ready" || !hello.payload.capabilities.includes("telemetry.samples")) {
        return result;
      }
      try {
        return { ...result, cursors: await analytics.cursors(hello.source) };
      } catch (error) {
        // Losing the cache during a handshake only costs a bounded replay of both log generations.
        if (!(error instanceof StoreError)) throw error;
        return result;
      }
    }
    if (event === "assignment.result") return dispatch.receive(event, message);
    return { ok: false, code: "unsupported_event" };
  };

  return {
    attach(gateway: Gateway) {
      dispatch = new FleetDispatch(gateway.serverId, (event, message) => gateway.send(event, message));
    },
    addWorker(environment: Environment, worker: Worker) {
      dispatch.addWorker(environment, worker);
    },
    onBot,
    onDisconnect(source: BotSource) {
      dispatch.disconnect(source.environment, source.workbench);
    },
    close() {
      closed = true;
      clearInterval(timer);
      unsubscribe();
      analytics.close();
      store.close();
    },
  };
}
