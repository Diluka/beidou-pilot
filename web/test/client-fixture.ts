import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { once } from "node:events";
import { closeSync, mkdirSync, mkdtempSync, openSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { TestContext } from "node:test";
import type { callClient, ClientProgress, ClientReply } from "../lib/client-service.ts";

const firstRun = "a".repeat(32);
const containerId = "c".repeat(64);
const image = `sha256:${"d".repeat(64)}`;
type Request = Parameters<typeof callClient>[1];
type Respond = (request: Request, progress: (value: ClientProgress) => void) => ClientReply | null | Promise<ClientReply | null>;

export function inGame(runId = firstRun) {
  return {
    ok: true as const, data: { running: true, stage: "IN_GAME", run_id: runId, instance_id: "i", map_id: 42,
      character: { id: 7, hp: 100, credential: "private-value" }, native_values_valid: true },
    bot: { ready: true, reason: null, canReceive: true,
      receiver: { sessionId: "f".repeat(32), characterId: 7, scene: { mapId: 42, generation: 5 } } },
    targets: { map_id: 42, character_id: 7, platforms: [] },
  };
}

export function handoff() {
  const active = inGame();
  return { ...active, bot: { ...active.bot, ready: false, reason: "command_handoff" } };
}

export function queued(requestId: string, targetRequestId?: string) {
  return { ok: true, data: { status: "queued", message: "private-result", request_id: requestId,
    target_request_id: targetRequestId } } as const;
}

export function testRepository(t: TestContext) {
  const previous = process.env;
  const root = mkdtempSync(join(tmpdir(), "beidou-web-"));
  process.env = { ...previous, BEIDOU_REPOSITORY_ROOT: root };
  delete process.env.GIT_DIR;
  delete process.env.GIT_COMMON_DIR;
  delete process.env.BEIDOU_WEB_SESSION_FILE;
  const servers: { server: Server; fd: number }[] = [];
  t.after(async () => {
    for (const { server, fd } of servers) {
      await server[Symbol.asyncDispose]();
      closeSync(fd);
    }
    process.env = previous;
    rmSync(root, { recursive: true, force: true });
  });

  async function serve(name: string, respond: Respond, runId = firstRun) {
    if (!servers.length) execFileSync("git", ["init", "-q"], { cwd: root });
    const directory = join(root, "private/workbenches/dev", name);
    const runtime = join(directory, "runtime/default");
    const state = join(runtime, runId, "state");
    mkdirSync(state, { recursive: true });
    writeFileSync(join(directory, "config.yml"), "account: {username: fixture, character_id: 7}\n", { mode: 0o600 });
    writeFileSync(join(runtime, "host.json"), JSON.stringify({ character_id: 7, world: 0, run_id: runId, container_id: containerId, image }));
    const requests: Request[] = [];
    const server = createServer({ allowHalfOpen: true }, socket => {
      socket.setTimeout(5000, () => socket.destroy());
      let line = "";
      socket.setEncoding("utf8").on("data", async chunk => {
        line += chunk;
        if (!line.includes("\n")) return;
        const { request, ...identity } = JSON.parse(line);
        assert.deepEqual(identity, { version: 1, environment: "dev", runId, containerId, image, characterId: 7 });
        requests.push(request);
        const result = request.action === "run" ? { ok: true, data: { run_id: runId } }
          : await respond(request, progress => socket.write(`${JSON.stringify({ progress })}\n`));
        if (result === null) socket.destroy();
        else socket.end(`${JSON.stringify(result)}\n`);
      });
    });
    // The real run directory exceeds the Linux Unix socket path limit.
    const fd = openSync(state, "r");
    servers.push({ server, fd });
    server.listen(`/proc/self/fd/${fd}/client.sock`);
    await once(server, "listening");
    return requests;
  }
  return { root, serve };
}
