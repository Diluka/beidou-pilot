import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
import type { Plan } from "../lib/coop/mission/index.ts";
import { validateEvent, type CoopMessage } from "../lib/coop/protocol.ts";
import { Fleet } from "../lib/fleet/engine.ts";
import type { Ack, Assignment } from "../lib/fleet/protocol.ts";
import { HuntLink, Observers } from "../lib/fleet/remote.ts";
import { FleetStore } from "../lib/fleet/store.ts";

const capabilities = ["assignment.update", "assignment.cancel", "assignment.result", "state.update"];

function replay(t: TestContext, count = 2) {
  const root = mkdtempSync(join(tmpdir(), "hunt-link-"));
  let now = 1_800_000_000_000;
  const store = new FleetStore(root, "dev", "web");
  mkdirSync(store.directory, { recursive: true });
  const observers = new Observers();
  const delivered: Plan[] = [];
  const link = new HuntLink(root, store, observers, plan => {
    const event = plan.payload.assignment.phase === "release" ? "assignment.cancel" : "assignment.update";
    const checked = validateEvent(event, plan, { binding: plan.target, serverId: "web", capabilities,
      context: plan.context, assignment: plan.payload, now });
    assert.equal(checked.code, "accept");
    delivered.push(plan);
  }, () => now);
  t.after(() => {
    link.close();
    rmSync(root, { force: true, recursive: true });
  });
  const fleet = new Fleet(store, link);
  const roster = Array.from({ length: count }, (_, i) => i + 1);
  const roles = roster.map(id => {
    const workbench = `A${id}`, bot = `dev/${workbench}`;
    const folder = join(store.workbenches, workbench, "bot");
    mkdirSync(folder, { recursive: true });
    const source = { environment: "dev" as const, workbench, characterId: id, runId: `r${id}`,
      instanceId: `i${id}`, sessionId: String(id).repeat(32) };
    const hello = (caps = capabilities) => observers.receive({ event: "session.hello", serverId: "web", message: {
      v: 1, messageId: "hello", source, context: {}, observedAt: now, sequence: 1, payload: { capabilities: caps },
    } });
    hello();
    const c = { schema: 2 as const, character_id: id, policy: "auto" as const, eligible: true,
      sample_seq: 0, party_status: "joined" as const, party_id: 7, party_generation: id, party_member_ids: roster,
      players_complete: true, visible_ids: roster.filter(n => n !== id), request_id: `hunt-${id}`, goal_id: `${"b".repeat(32)}:g1`,
      terrain_left: 0, terrain_right: 1200, terrain_version: "t1-12345678", platform_version: 1 as const, applied: null as Ack | null };
    function publish(network: boolean) {
      c.sample_seq++;
      const path = join(folder, "state.json");
      writeFileSync(path, JSON.stringify({ mode: "agent", session_id: source.sessionId, map_id: 42, scene_generation: id,
        x: 123, y: 12, coordination: c }));
      utimesSync(path, now / 1000, now / 1000);
      if (network) observers.receive({ event: "state.update", message: { v: 1, source, context: {}, sequence: c.sample_seq,
        messageId: `s${c.sample_seq}`, observedAt: now, expiresAt: now + 2500,
        payload: { mapId: 42, sceneGeneration: id, x: 123, y: 12, coordination: structuredClone(c) } } });
    }
    const latest = () => delivered.findLast(plan => plan.target.characterId === id)!;
    function apply(result: string) {
      const { payload, context } = latest();
      const a = payload.assignment;
      c.applied = { ...Object.fromEntries(Object.entries(a).filter(([key]) => !["schema", "bot_id", "issued_ms"].includes(key))),
        result, hunt_version: 17 };
      const response: CoopMessage<"assignment.result"> = { v: 1, messageId: `receipt${c.sample_seq}`, context,
        source, sequence: c.sample_seq, expiresAt: a.lease_until_ms, observedAt: now,
        payload: { ...payload, result: result === "active" ? "observed" : result === "positioning" ? "executing" : "accepted" } };
      link.result(response);
      return response;
    }
    return { bot, folder, hello, c, publish, latest, apply };
  });
  fleet.start(now);
  function step(elapsed: number, network = true) {
    now += elapsed;
    for (const role of roles) role.publish(network);
    const state = fleet.tick(now);
    store.saveState(state);
    return state.groups["7:42"];
  }
  return { fleet, link, now: () => now, root, roles, observers, delivered, step };
}

test("从两端到六端：能力和双路观察缺一不可，落盘与传输 ACK 不算放键或入区", t => {
  for (let count = 2; count <= 6; count++) {
    const { roles, delivered, step, link } = replay(t, count);
    roles[0].hello(["state.update"]);
    assert.equal(step(0).reason, "unsupported_capability");
    roles[0].hello();
    assert.equal(step(100).reason, "stabilizing");
    assert.equal(step(1000, false).reason, "stabilizing");
    assert.equal(delivered.length, 0);
    assert.equal(step(100).phase, "attaching");
    assert.equal(delivered.length, count);
    assert.equal(new Set(delivered.map(p => p.context.missionId)).size, 1);
    assert.equal(new Set(delivered.map(p => p.context.sceneId)).size, count);
    for (const role of roles) {
      const grant = JSON.parse(readFileSync(join(role.folder, "coord-writer.json"), "utf8"));
      assert.equal(grant.assignmentId, role.latest().payload.assignmentId);
      assert.deepEqual(grant.target, role.latest().target);
      assert.equal(existsSync(join(role.folder, "coord.conf")), false);
    }
    const receipts = roles.map(r => r.apply("hold"));
    assert.equal(step(300, false).phase, "attaching");
    assert.equal(step(300).phase, "activating");
    link.result(receipts[0]); // hold 迟到，不能当作 active。
    roles.forEach((r, i) => r.apply(i ? "active" : "positioning"));
    assert.equal(step(300).phase, "positioning");
    roles[0].apply("active");
    assert.equal(step(300).phase, "steady");
    step(1800);
    assert.equal(step(1600).renewals, 1);
    assert.equal(step(2501, false).phase, "detaching");
    for (const role of roles) assert.equal(role.latest().payload.assignment.phase, "release");
  }
});

test("重连不能沿用旧确认，断链不自动改文件；CLI 接手先收回写权并清退最后已发租期", t => {
  const { root, roles, step, now, observers } = replay(t);
  step(0);
  step(1000);
  roles.forEach(r => r.apply("hold"));
  step(500);
  roles.forEach(r => r.apply("active"));
  assert.equal(step(500).phase, "steady");
  const old = roles[0].latest().payload.assignment;
  observers.receive({ event: "disconnect", bot: roles[0].bot });
  roles[0].hello();
  assert.equal(step(500).reason, "link_mismatch");
  for (const role of roles) assert.equal(existsSync(join(role.folder, "coord.conf")), false);
  const cliStore = new FleetStore(root, "dev");
  assert.throws(() => cliStore.write(roles[0].bot, old), /bot-link/);
  // Simulate the last actual publication after a Web crash, before CLI recovery.
  const file = join(roles[0].folder, "coord.conf");
  writeFileSync(file, Object.entries(old).map(([k, v]) => `${k}=${typeof v === "boolean" ? Number(v) : v}\n`).join(""));
  const cli = new Fleet(cliStore);
  cli.start(now());
  assert.equal(existsSync(join(roles[0].folder, "coord-writer.json")), false);
  assert.match(readFileSync(file, "utf8"), /phase=release/);
  const state = cli.tick(now());
  assert.notEqual(state.epoch, old.epoch);
  assert.equal(state.draining?.[roles[0].bot].lease_until_ms, old.lease_until_ms);
  assert.equal(state.groups["7:42"].phase, "detaching");
});

test("平台方案另用 schema 3，切自由行动只撤约，旧终态不续签", t => {
  const { roles, link, step, delivered, now } = replay(t);
  const platforms = Object.fromEntries(roles.map(({ bot }, i) => [bot.split("/")[1], {
    terrain_version: "t1-12345678", platforms: `${i + 1}:0:500`,
  }]));
  step(0);
  const team = link.tactics.current(now())[0];
  assert.ok(link.tactics.accept({ ...team, policy: "experience" }, now()));
  link.tactics.record(link.tactics.current(now())[0], { mapId: 42, terrainVersion: "t1-12345678", reports: [],
    decision: "trial", recommended: "experience", reason: "已通过平台预演", platforms }, now());
  assert.equal(step(500).reason, "stabilizing");
  step(1000);
  roles.forEach(r => r.apply("hold"));
  step(500);
  for (const role of roles) {
    const plan: Assignment = role.latest().payload.assignment;
    assert.equal(plan.schema, 3);
    assert.equal(plan.platforms, platforms[role.latest().target.workbench].platforms);
    assert.ok(!("x_min" in plan));
    role.apply("active");
  }
  assert.equal(step(500).phase, "steady");
  assert.ok(link.tactics.accept({ ...team, policy: "free" }, now()));
  assert.equal(step(500).phase, "detaching");
  for (const role of roles) {
    const release = role.latest().payload.assignment;
    assert.equal(release.schema, 2);
    assert.equal(release.phase, "release");
    assert.ok(!("platforms" in release));
  }
  assert.equal(step(8000).reason, "free");
  assert.equal(delivered.length, 6);
});
