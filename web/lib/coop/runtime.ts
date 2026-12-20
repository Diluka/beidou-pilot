import type { Worker } from "node:worker_threads";
import type { Environment } from "../fleet/protocol.ts";
import { candidate, partyObservation, sharedAdvice, type Observation } from "./advice.ts";
import { createAnalytics } from "./analytics/index.ts";
import { FleetDispatch } from "./dispatch.ts";
import type { Gateway, GatewayRuntime } from "./gateway.ts";
import type { BotSource, CoopMessage } from "./protocol.ts";
import { CoopStore, StoreError } from "./store.ts";
import { supportPeers, type SupportReply } from "./support.ts";
import { refreshTactics } from "./tactics/refresh.ts";
import { refreshHuntView } from "./views.ts";

type Watermark = { observedAt: number; scene: number; party: number; fieldAfter?: number };
function publicationKey(event: string, { environment, workbench, runId, instanceId, characterId, sessionId }: BotSource) {
  return JSON.stringify([event, environment, workbench, runId, instanceId, characterId, sessionId]);
}

// One runtime per HTTP server. Workers, not socket handlers, own the per-environment leases.
export function createRuntime(root: string) {
  const store = new CoopStore();
  const analytics = createAnalytics(store, root);
  const unsubscribe = analytics.subscribe(refreshHuntView);
  const recent = new Map<string, { id: string; sequence: number; expires: number; basis?: Watermark }>();
  const sessions = new Map<string, { key: string; source: BotSource; observation?: Observation; support?: Observation }>();
  let current: Gateway["current"];
  let supportVisible: Gateway["supportVisible"];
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
    for (const session of sessions.values()) {
      if (session.observation && session.observation.state.expiresAt <= now) delete session.observation;
      if (session.support && session.support.state.expiresAt <= now) delete session.support;
    }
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
      const { environment, workbench } = snapshot.source;
      const ttl = snapshot.expiresAt - Date.now();
      if (ttl <= 0) return { ok: false, code: "expired" };
      // A reconnect can resend the last publication. Do not count it as a second observation.
      const key = publicationKey(event, snapshot.source);
      const previous = recent.get(key);
      if (previous?.id === snapshot.messageId) return { ok: true, code: "duplicate" };
      if (previous && previous.sequence >= snapshot.sequence) return { ok: false, code: "stale_sequence" };
      let basis = previous?.basis;
      let advice;
      let support: SupportReply | undefined;
      let projection = snapshot;
      if (event === "state.update") {
        const state = message as CoopMessage<"state.update">;
        const session = sessions.get(`${environment}/${workbench}`);
        if (session && session.key !== key) return { ok: true };
        // Support belongs only to the live exchange, never the fleet worker or cache.
        if (state.payload.support) {
          const { mapId, sceneGeneration, x, y, coordination } = state.payload;
          projection = { ...state, payload: { mapId, sceneGeneration, x, y, coordination } };
        }
        const result = dispatch.receive(event, projection);
        if (!result.ok) return result;
        if (session) {
          // Generation counters are local to this source, not shared between party members.
          const { observedAt, payload: { sceneGeneration: scene, coordination } } = state;
          const party = coordination.party_generation ?? basis?.party ?? 0;
          delete session.observation;
          delete session.support;
          if (state.payload.support) support = { forMessage: state.messageId, peers: [] };
          if (!basis || (observedAt >= basis.observedAt && scene >= basis.scene && party >= basis.party)) {
            // On re-entry the other client may still see the party member from before departure.
            // Only a newer observation can establish its battlefield in this new encounter.
            const fieldAfter = basis && (scene !== basis.scene || party !== basis.party) ? observedAt : basis?.fieldAfter;
            basis = { observedAt, scene, party, fieldAfter };
            session.observation = candidate(state);
            if (session.observation) advice = sharedAdvice(session.observation, sessions.values(), Date.now(), current);
            if (support) {
              session.support = session.observation ?? partyObservation(state);
              if (session.support) support.peers = supportPeers(session.support, sessions.values(), Date.now(), supportVisible, fieldAfter);
            }
          }
        }
      }
      recent.set(key, { id: snapshot.messageId, sequence: snapshot.sequence, expires: snapshot.expiresAt, basis });
      // Diagnostic projections only. A missing cache cannot block control or extend freshness.
      if (store.health() === "ready") {
        const kind = event === "state.update" ? "state" : "presence";
        void store.set(environment, `bots:${workbench}:${kind}`, JSON.stringify(projection), ttl).catch(error => {
          if (!(error instanceof StoreError) || error.reason === "rejected") console.error("[coop] 状态投影未保存", error);
        });
      }
      return { ok: true, ...(advice && { advice }), ...(support && { support }) };
    }
    if (event === "session.hello") {
      const result = dispatch.receive(event, message);
      const hello = message as CoopMessage<"session.hello">;
      const bot = `${hello.source.environment}/${hello.source.workbench}`;
      if (result.ok && hello.source.sessionId) sessions.set(bot, { key: publicationKey("state.update", hello.source), source: hello.source });
      else sessions.delete(bot);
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
      current = gateway.current;
      supportVisible = gateway.supportVisible;
      dispatch = new FleetDispatch(gateway.serverId, (event, message) => gateway.send(event, message));
    },
    addWorker(environment: Environment, worker: Worker) {
      dispatch.addWorker(environment, worker);
    },
    onBot,
    onDisconnect(source: BotSource) {
      const bot = `${source.environment}/${source.workbench}`;
      const session = sessions.get(bot);
      if (session && session.key !== publicationKey("state.update", source)) return;
      sessions.delete(bot);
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
