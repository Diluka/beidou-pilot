import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { Worker } from "node:worker_threads";
import type { CoopMessage } from "../lib/coop/protocol.ts";
import { createRuntime } from "../lib/coop/runtime.ts";

test("存储离线仍接收现场；同一主控重连不重计，换主控重新计序", async t => {
  const root = mkdtempSync(join(tmpdir(), "coop-runtime-"));
  const previous = process.env.BEIDOU_REDIS_SOCKET;
  process.env.BEIDOU_REDIS_SOCKET = join(root, "offline.sock");
  const runtime = createRuntime(root);
  const worker = new Worker(new URL("../lib/fleet/worker.ts", import.meta.url), {
    workerData: { root, environment: "dev" },
  });
  t.after(async () => {
    runtime.close();
    await worker.terminate();
    if (previous === undefined) delete process.env.BEIDOU_REDIS_SOCKET;
    else process.env.BEIDOU_REDIS_SOCKET = previous;
    rmSync(root, { recursive: true, force: true });
  });
  runtime.attach({ serverId: "test", send: () => false, close: async () => {} });
  const source = { environment: "dev", workbench: "a", runId: "r", characterId: 7, instanceId: "i", sessionId: "s" } as const;
  const now = Date.now();
  function state(sequence: number, sessionId: string): CoopMessage<"state.update"> {
    return {
      v: 1, source: { ...source, sessionId }, context: {}, observedAt: now, expiresAt: now + 2500,
      sequence, messageId: `${sessionId}-${sequence}`,
      payload: { mapId: 1, sceneGeneration: 1, x: 0, y: 0, coordination: {
        schema: 2, sample_seq: sequence, character_id: 7, policy: "off", eligible: false, party_status: "none",
      } },
    };
  }
  const current = state(5, "s");
  assert.equal((await runtime.onBot("state.update", current)).ok, false);
  runtime.addWorker("dev", worker);
  assert.deepEqual(await runtime.onBot("state.update", current), { ok: true });
  runtime.onDisconnect(source);
  assert.equal((await runtime.onBot("state.update", current)).code, "duplicate");
  assert.equal((await runtime.onBot("state.update", state(4, "s"))).code, "stale_sequence");
  assert.deepEqual(await runtime.onBot("state.update", state(1, "new")), { ok: true });
  const batch: CoopMessage<"telemetry.samples"> = {
    v: 1, source, context: {}, messageId: "batch", sequence: 1, observedAt: now,
    payload: { samples: [{ schema: 1, run: `${"a".repeat(32)}:1`, seq: 1, ts_ms: now, elapsed_ms: 1,
      character_id: 7, map_id: 1, scene_generation: 1, phase: "wait", mode: "solo" }] },
  };
  assert.deepEqual(await runtime.onBot("telemetry.samples", batch), { ok: false, code: "offline" });
});
