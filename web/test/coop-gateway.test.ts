import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import { tmpdir } from "node:os";
import path from "node:path";
import { once } from "node:events";
import { test, type TestContext } from "node:test";
import { io, type Socket } from "socket.io-client";
import { WebSocket, WebSocketServer } from "ws";
import { attachGateway, socketPath } from "../lib/coop/gateway.ts";
import type { BotSource, CoopMessage } from "../lib/coop/protocol.ts";

const machine = { environment: "dev", workbench: "A", runId: "r7" } as const;
const session = { ...machine, instanceId: "i7", characterId: 7, sessionId: "s7" };
const capabilities = ["state.update", "presence.heartbeat", "telemetry.samples", "assignment.update", "assignment.result"];
function hello(source: BotSource = machine) {
  return { v: 1, sequence: 1, observedAt: Date.now(), messageId: "hello", context: {}, source, payload: { capabilities } };
}

async function fixture(t: TestContext, browser = false) {
  const root = fs.mkdtempSync(path.join(tmpdir(), "beidou-gateway-test-"));
  const original = process.env.BEIDOU_COOP_DEV_NET;
  process.env.BEIDOU_COOP_DEV_NET = "127.0.0";
  t.after(() => {
    if (original === undefined) delete process.env.BEIDOU_COOP_DEV_NET;
    else process.env.BEIDOU_COOP_DEV_NET = original;
    fs.rmSync(root, { recursive: true });
  });
  function publish(file: string, value: unknown) {
    const target = path.join(root, "private", file);
    fs.mkdirSync(path.dirname(target), { recursive: true });
    fs.writeFileSync(target, JSON.stringify(value));
  }
  const token = randomBytes(32).toString("hex");
  const auth = { ...machine, token };
  const register = (value: string) => publish("coop-bindings/dev/A/registration.json", {
    runId: "r7", containerId: "gui", characterId: 7, address: "127.0.0.1", tokenHash: createHash("sha256").update(value).digest("hex"),
  });
  register(token);
  publish("workbenches/dev/A/runtime/default/host.json", { run_id: "r7", container_id: "gui", character_id: 7 });
  publish("workbenches/dev/A/config.yml", { account: { username: "probe", character_id: 7 } });
  function enter(characterId: number, eligible = true) {
    publish("workbenches/dev/A/runtime/default/r7/runtime/bridge/state.json", {
      run_id: "r7", instance_id: "i7", ready: true, character: { id: characterId }, observed_at_ms: Date.now(),
      map_id: 42, scene_generation: 3, scripts: [{ id: "s7", status: "running" }],
    });
    publish("workbenches/dev/A/bot/state.json", { mode: "agent", session_id: "s7", coordination: {
      character_id: characterId, eligible, sample_seq: eligible ? 1 : 2, request_id: "hunt", goal_id: "g",
    } });
  }
  const events: string[] = [];
  let signedIn = true;
  const server = http.createServer((_, res) => res.end("HTTP"));
  const gateway = attachGateway(server, {
    async onBot(event) { events.push(event); return { ok: true }; },
    onDisconnect() { events.push("disconnect"); },
  }, { root, authenticated: async request => signedIn && request.headers.cookie === "test=logged-in" });
  const remote = new WebSocketServer({ noServer: true });
  server.on("upgrade", (req, stream, head) => {
    if (socketPath(req.url)) return;
    events.push("remote");
    remote.handleUpgrade(req, stream, head, ws => ws.send("RFB"));
  });
  const host = browser ? "127.0.0.1" : "127.0.0.2";
  server.listen(0, host);
  await once(server, "listening");
  const address = server.address();
  assert(address && typeof address === "object");
  const url = `http://${host}:${address.port}`;
  const clients: Socket[] = [];
  function connect(credentials: object = auth, namespace = "/bots", origin = url, cookie = "test=logged-in") {
    const socket = io(`${url}${namespace}`, {
      auth: credentials, transports: ["websocket"], forceNew: true, reconnection: false,
      extraHeaders: { Origin: origin, Cookie: cookie }, ackTimeout: 2000,
    });
    clients.push(socket);
    return socket;
  }
  t.after(async () => {
    clients.forEach(client => client.disconnect());
    remote.close();
    await gateway.close();
  });
  return { auth, gateway, connect, register, events, enter, url, signOut: () => { signedIn = false; } };
}

function wait<T>(socket: Socket, event: string) {
  return new Promise<T>(resolve => socket.once(event, resolve));
}

test("网关只接收受伤 Hunt 角色的布尔恢复压力", async t => {
  const { enter, connect, events } = await fixture(t);
  enter(7);
  const bot = connect();
  assert.equal((await bot.emitWithAck("session.hello", hello(session))).ok, true);
  const now = Date.now();
  const sample = { v: 1, source: session, sequence: 1, messageId: "s1", observedAt: now, expiresAt: now + 2500, context: {},
    payload: { x: 0, y: 0, mapId: 42, sceneGeneration: 3,
      coordination: { schema: 2, character_id: 7, eligible: false, policy: "auto", sample_seq: 1, party_status: "none" },
      support: { activity: "hunt", hp: 20, max_hp: 20, mp: 0, max_mp: 0, pressure: true } } };
  assert.equal((await bot.emitWithAck("state.update", sample)).code, "invalid_payload");
  sample.payload.support.hp--;
  assert.equal((await bot.emitWithAck("state.update", sample)).ok, true);
  assert.deepEqual(events, ["session.hello", "state.update"]);
});

test("队友停止 Hunt 但同一个主控仍在线时，不能用旧缓存签发新建议", async t => {
  const { gateway, enter, connect } = await fixture(t);
  enter(7);
  const bot = connect();
  assert.equal((await bot.emitWithAck("session.hello", hello(session))).ok, true);
  const now = Date.now();
  const sample: CoopMessage<"state.update"> = {
    v: 1, source: session, sequence: 1, messageId: "current", observedAt: now, expiresAt: now + 2500, context: {},
    payload: { x: 1, y: 1, mapId: 42, sceneGeneration: 3, coordination: {
      schema: 2, character_id: 7, eligible: true, policy: "auto", sample_seq: 1, request_id: "hunt", goal_id: "g",
      party_status: "joined", party_id: 1, party_generation: 1,
    } },
  };
  assert.equal(gateway.current?.(sample, now), true);
  enter(7, false);
  assert.equal(gateway.current?.(sample, Date.now()), false);
});

test("machine handshake binds launch, partition and native session; only registered roles can receive assignments", { timeout: 8000 }, async t => {
  const { auth, gateway, connect, events, enter } = await fixture(t);
  for (const props of [{ environment: "live" }, { workbench: "B" }, { runId: "r6" }, { token: "invalid" }]) {
    assert.equal((await wait<Error>(connect({ ...auth, ...props }), "connect_error")).message, "identity_mismatch");
  }
  assert.equal((await wait<Error>(connect({}, "/console"), "connect_error")).message, "unauthorized");
  const bot = connect();
  const snapshot = wait<CoopMessage<"sync.snapshot">>(bot, "sync.snapshot");
  assert.deepEqual(await bot.emitWithAck("session.hello", hello()), { ok: true, capabilities, cursors: {}, advisory_version: 1 });
  const sync = await snapshot;
  assert.deepEqual(sync.payload, { capabilities, cursors: {} });
  assert.deepEqual(sync.target, machine);
  assert.equal(sync.source.serverId, gateway.serverId);
  assert.equal((await bot.emitWithAck("view.subscribe", { environment: "dev", workbench: "B" })).code, "unsupported_event");
  for (const source of [{ ...machine, workbench: "B" }, { ...machine, environment: "live" as const }, session]) {
    assert.equal((await bot.emitWithAck("session.hello", hello(source))).code, "identity_mismatch");
  }
  assert.deepEqual(events, ["session.hello"]);
  enter(7);
  assert.equal((await bot.emitWithAck("session.hello", hello({ ...session, sessionId: "s6" }))).code, "identity_mismatch");
  assert.equal((await bot.emitWithAck("session.hello", hello(session))).ok, true);
  const now = Date.now();
  const plan: CoopMessage<"assignment.update"> = {
    v: 1, messageId: "a1", sequence: 1, observedAt: now, expiresAt: now + 8000, target: session, source: sync.source,
    context: { missionId: "m1", stageId: "hunt", attempt: 1, groupId: "g1", rosterVersion: 1, sceneId: "c1" },
    payload: { assignmentId: "a1", assignment: {
      schema: 2, bot_id: "dev/A", issued_ms: now, lease_until_ms: now + 8000, session_id: "s7", character_id: 7,
      request_id: "r", goal_id: "g", map_id: 42, scene_generation: 1, party_id: 1, party_generation: 1,
      participants: "7,8", epoch: "a".repeat(32), generation: 1, revision: 1, phase: "hold",
      x_min: 0, x_max: 0, x_max_inclusive: false, assist_px: 0,
    } },
  };
  assert(!gateway.send("assignment.update", { ...plan, target: { ...session, sessionId: "s6" } }));
  const delivery = wait(bot, "assignment.update");
  assert(gateway.send("assignment.update", plan));
  assert.deepEqual(await delivery, plan);
  enter(8);
  assert(!gateway.send("assignment.update", plan));
});

test("replacement disconnects before new hello; rotation rejects old bearer and established peer", { timeout: 8000 }, async t => {
  const { connect, events, register } = await fixture(t);
  const first = connect();
  await first.emitWithAck("session.hello", hello());
  const replaced = wait(first, "disconnect");
  const second = connect();
  await second.emitWithAck("session.hello", hello());
  await replaced;
  assert.deepEqual(events, ["session.hello", "disconnect", "session.hello"]);
  register(randomBytes(32).toString("hex"));
  assert.equal((await second.emitWithAck("session.hello", hello())).code, "identity_mismatch");
  assert.equal((await wait<Error>(connect(), "connect_error")).message, "identity_mismatch");
  await wait(second, "disconnect");
});

test("console requires exact Origin, revocable login and authorized view; HTTP and ws retain separate routes", { timeout: 8000 }, async t => {
  const { connect, events, signOut, url } = await fixture(t, true);
  assert.equal(await (await fetch(url)).text(), "HTTP");
  const vnc = new WebSocket(`${url.replace("http:", "ws:")}/api/workbenches/dev/A/remote`);
  const [frame] = await once(vnc, "message");
  assert.equal(frame.toString(), "RFB");
  vnc.close();
  assert.equal((await wait<Error>(connect(), "connect_error")).message, "identity_mismatch");
  assert.equal((await wait<Error>(connect({}, "/console", `${url}.other`), "connect_error")).message, "unauthorized");
  assert.equal((await wait<Error>(connect({}, "/console", url, ""), "connect_error")).message, "unauthorized");
  const missing = connect({}, "/console");
  const hunt = { view: "hunt", environment: "dev", workbench: "A" };
  assert.equal((await missing.emitWithAck("view.subscribe", { ...hunt, environment: "live" })).ok, false);
  const browser = connect({}, "/console");
  const pushed = wait<{ data: { role: string } }>(browser, "view.updated");
  assert.equal((await browser.emitWithAck("view.subscribe", hunt)).ok, true);
  assert.equal((await pushed).data.role, "dev/A");
  browser.emit("view.unsubscribe");
  signOut();
  assert.equal((await browser.emitWithAck("view.subscribe", hunt)).ok, false);
  assert.deepEqual(events, ["remote"]);
});
