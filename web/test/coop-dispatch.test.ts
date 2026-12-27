import assert from "node:assert/strict";
import { once } from "node:events";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import test, { type TestContext } from "node:test";
import { Worker } from "node:worker_threads";
import { FleetDispatch } from "../lib/coop/dispatch.ts";
import type { Plan } from "../lib/coop/mission/index.ts";
import { emptyReport } from "../lib/coop/preview/windows.ts";
import { validateEvent, type CoopMessage } from "../lib/coop/protocol.ts";
import { Fleet } from "../lib/fleet/engine.ts";
import type { Ack, Assignment } from "../lib/fleet/protocol.ts";
import { HuntLink, Observers } from "../lib/fleet/remote.ts";
import { fleetView } from "../lib/fleet/status.ts";
import { FleetStore } from "../lib/fleet/store.ts";

const capabilities = ["assignment.update", "assignment.cancel", "assignment.result", "state.update"];

test("真实 worker 在接管后恢复握手，结果 IPC 只在检查点收讫后确认", async t => {
  const root = mkdtempSync(join(tmpdir(), "hunt-worker-"));
  const store = new FleetStore(root, "dev");
  const next = Promise.withResolvers<Plan>();
  const dispatch = new FleetDispatch("web", (event, message) => {
    if (event === "assignment.update") next.resolve(message as Plan);
    return true;
  });
  const publish = [1, 2].map(id => {
    const workbench = `B${id}`;
    const source = { environment: "dev" as const, workbench, characterId: id, sessionId: String(id).repeat(32),
      runId: `r${id}`, instanceId: `i${id}` };
    const folder = join(store.workbenches, workbench, "bot");
    mkdirSync(folder, { recursive: true });
    dispatch.receive("session.hello", { v: 1, messageId: "hello", source, context: {}, observedAt: Date.now(),
      sequence: 1, payload: { capabilities } });
    let sequence = 0;
    return () => {
      const observedAt = Date.now();
      const coordination = { schema: 2 as const, sample_seq: ++sequence, policy: "auto" as const, eligible: true,
        party_status: "joined" as const, party_id: 7, party_generation: id, party_member_ids: [1, 2],
        character_id: id, request_id: "hunt", goal_id: `${"b".repeat(32)}:g1`, players_complete: true,
        visible_ids: [3 - id], terrain_left: 0, terrain_right: 1200 };
      writeFileSync(join(folder, "state.json"), JSON.stringify({ mode: "agent", session_id: source.sessionId,
        coordination, map_id: 42, scene_generation: id, x: 1, y: 2 }));
      dispatch.receive("state.update", { v: 1, source, context: {}, messageId: `s${sequence}`, sequence,
        observedAt, expiresAt: observedAt + 2500, payload: { coordination, x: 1, y: 2, mapId: 42, sceneGeneration: id } });
    };
  });
  const worker = new Worker(new URL("../lib/fleet/worker.ts", import.meta.url), {
    workerData: { root, environment: "dev" }, env: { ...process.env, BEIDOU_WEB_SESSION_FILE: join(root, "private", "sessions.json") },
  });
  const done = once(worker, "exit");
  const deadline = setTimeout(() => next.reject(new Error("未收到 hold")), 8000);
  const timer = setInterval(() => publish.forEach(send => send()), 200);
  t.after(async () => {
    clearInterval(timer);
    clearTimeout(deadline);
    worker.postMessage("stop");
    await done;
    rmSync(root, { recursive: true, force: true });
  });
  dispatch.addWorker("dev", worker);
  const { target, context, payload, observedAt, expiresAt } = await next.promise;
  assert.equal(payload.assignment.phase, "hold");
  // This synthetic peer replies in the same logical millisecond as the grant. A separate
  // Date.now() can be one millisecond ahead of the worker's monotonic clock at receipt.
  const receipt: CoopMessage<"assignment.result"> = { v: 1, source: target, context, sequence: 1,
    messageId: "result1", observedAt, expiresAt, payload: { ...payload, result: "accepted" } };
  const old = await dispatch.receive("assignment.result", { ...receipt, context: { ...context, attempt: 3 } });
  assert.deepEqual(old, { ok: false, code: "stale_attempt" });
  assert.deepEqual(await dispatch.receive("assignment.result", receipt), { ok: true });
  assert.equal((await dispatch.receive("assignment.result", receipt)).code, "duplicate");
  assert.equal(store.loadState()?.groups["7:42"].phase, "attaching");
});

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
    function apply(result: string, deliver = true) {
      const { payload, context } = latest();
      const a = payload.assignment;
      c.applied = { ...Object.fromEntries(Object.entries(a).filter(([key]) => !["schema", "bot_id", "issued_ms"].includes(key))),
        result, hunt_version: 17 };
      const response: CoopMessage<"assignment.result"> = { v: 1, messageId: `receipt${c.sample_seq}`, context,
        source, sequence: c.sample_seq, expiresAt: a.lease_until_ms, observedAt: now,
        payload: { ...payload, result: result === "released" ? "released" :
          result === "active" ? "observed" : result === "positioning" ? "executing" : "accepted" } };
      if (deliver) assert.ok(link.result(response).ok);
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

test("自动等宽与手选等宽即使边界相同也须换代；旧端沿用硬分区", t => {
  for (const capable of [true, false]) {
    const { root, roles, link, step, now } = replay(t);
    for (const r of capable ? roles : roles.slice(1)) Object.assign(r.c, { advisory_version: 1 });
    step(0);
    for (const [index, policy] of (["auto", "fixed", "auto"] as const).entries()) {
      if (index) {
        assert.ok(link.tactics.accept({ ...link.tactics.current(now())[0], policy }, now()));
        assert.equal(step(500).reason, "strategy_changed");
        for (const r of roles) {
          assert.equal(r.latest().payload.assignment.phase, "release");
          assert.ok(!("advisory" in r.latest().payload.assignment));
          r.apply("released");
        }
        assert.equal(step(500).reason, "stabilizing");
      }
      assert.equal(step(1000).generation, index + 1);
      for (const r of roles) {
        assert.equal(r.latest().payload.assignment.phase, "hold");
        assert.ok(!("advisory" in r.latest().payload.assignment));
        r.apply("hold");
      }
      assert.equal(step(500).phase, "activating");
      const advisory = capable && policy === "auto" ? true : undefined;
      for (const r of roles) {
        const msg = r.latest().payload.assignment;
        assert.equal(msg.schema, 2);
        assert.equal(msg.advisory, advisory);
        r.apply("active");
      }
      // A matching revision alone is insufficient in either direction.
      const applied = roles[0].c.applied!;
      if (advisory) delete applied.advisory;
      else applied.advisory = true;
      assert.equal(step(500).phase, "activating");
      roles[0].apply("active");
      assert.equal(step(500).phase, "steady");
      const view = fleetView(root, "dev", now());
      assert.equal(view.groups[0].phase, "steady");
      assert.ok(view.bots.every(b => b.result === "active" && b.advisory === advisory));
      assert.equal(link.tactics.current(now())[0].plan.advisory, advisory);
    }
  }
});

test("本地单独升级不签发建议，双路全员确认后先撤旧租", t => {
  const { roles, step } = replay(t);
  step(0);
  step(1000);
  roles.forEach(r => r.apply("hold"));
  step(500);
  roles.forEach(r => r.apply("active"));
  assert.equal(step(500).phase, "steady");
  roles.forEach(r => Object.assign(r.c, { advisory_version: 1 }));
  assert.equal(step(500, false).phase, "steady");
  assert.equal(step(500).reason, "strategy_changed");
});

test("互见短暂不完整时，放键后失去建议能力或手选等宽也不能沿用旧代激活", t => {
  for (const change of ["capability", "policy"]) {
    const { roles, step, link, now } = replay(t);
    roles.forEach(r => Object.assign(r.c, { advisory_version: 1 }));
    step(0);
    assert.equal(step(1000).phase, "attaching");
    roles.forEach(r => r.apply("hold"));
    roles[0].c.players_complete = false;
    if (change === "capability") Object.assign(roles[1].c, { advisory_version: undefined });
    else assert.ok(link.tactics.accept({ ...link.tactics.current(now())[0], policy: "fixed" }, now()));
    assert.equal(step(500).reason, "strategy_changed");
    assert.ok(roles.every(r => r.latest().payload.assignment.phase === "release"));
  }
});

test("单端漏收续租只补投一次原修订，旧租到期仍须整组清退", t => {
  const { roles, delivered, step } = replay(t);
  step(0);
  step(1000);
  roles.forEach(r => r.apply("hold"));
  step(500);
  roles.forEach(r => r.apply("active"));
  assert.equal(step(500).phase, "steady");
  assert.equal(step(3500).renewals, 1);
  const missing = roles[0].latest();
  roles[1].apply("active");
  const before = delivered.length;
  step(500);
  step(500);
  assert.deepEqual(delivered.slice(before), [missing]);
  assert.equal(step(1500).reason, "lease_expired");
  for (const role of roles) assert.equal(role.latest().payload.assignment.phase, "release");
});

test("单端写权交接失败不发送任何 hold，且按原认领失败策略退避", t => {
  const { roles, delivered, step } = replay(t);
  step(0);
  mkdirSync(join(roles[1].folder, "coord-writer.json"));
  assert.equal(step(1000).reason, "write_failed");
  assert.equal(step(500).reason, "backoff");
  assert.equal(delivered.length, 0);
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

test("清退等待精确解除回执；ACK 丢失后原消息可重发，不重复记账或放行", t => {
  const { roles, link, step, now, root } = replay(t);
  step(0);
  step(1000);
  roles.forEach(r => r.apply("hold"));
  step(500);
  roles.forEach(r => r.apply("active"));
  assert.equal(step(500).phase, "steady");
  const team = link.tactics.current(now())[0];
  assert.ok(link.tactics.accept({ ...team, policy: "free" }, now()));
  assert.equal(step(500).phase, "detaching");
  const [a, b] = roles.map(r => r.apply("released", false));
  assert.equal(step(500).phase, "detaching");
  assert.ok(link.result(a).ok);
  assert.equal(link.result(a).code, "duplicate");
  assert.equal(link.result({ ...b, context: { ...b.context, attempt: 2 } }).ok, false);
  assert.equal(step(500).phase, "detaching");
  assert.ok(link.result(b).ok);
  assert.equal(step(500).reason, "free");
  assert.equal(link.result(b).code, "duplicate");
  assert.equal(link.result({ ...b, messageId: "later", sequence: b.sequence + 1 }).ok, false);
  const audit = readFileSync(join(root, "private/botfleet/dev/events.jsonl"), "utf8");
  assert.equal(audit.split("\n").filter(line => line.includes('"release_result"')).length, 2);
});

test("四人切自由行动时一人短暂停手，恢复后保留偏好和版本，不重签自动建议", t => {
  const { roles, link, step, delivered, now } = replay(t, 4);
  roles.forEach(r => Object.assign(r.c, { advisory_version: 1 }));
  step(0);
  step(1000);
  roles.forEach(r => r.apply("hold"));
  step(500);
  roles.forEach(r => r.apply("active"));
  assert.equal(step(500).phase, "steady");
  const [original] = link.tactics.current(now());
  const choice = { ...original, policy: "free" as const };
  assert.ok(link.tactics.accept(choice, now()));
  assert.equal(step(500).reason, "free");
  roles.forEach(r => r.apply("released"));
  Object.assign(roles[3].c, { eligible: false, reason: "not_running" });
  step(500);
  assert.deepEqual(link.tactics.current(now()), []);
  assert.equal(link.tactics.accept(choice, now()), false);
  Object.assign(roles[3].c, { eligible: true, reason: null });
  assert.equal(step(500).reason, "free");
  const [restored] = link.tactics.current(now());
  assert.equal(restored.policy, "free");
  assert.equal(restored.version, 1);
  assert.equal(restored.rosterVersion, original.rosterVersion);
  assert.notEqual(restored.partyRef, original.partyRef);
  assert.equal(link.tactics.accept(choice, now()), false);
  assert.equal(step(1000).reason, "free");
  assert.equal(delivered.length, 12);
});

test("手选硬分区缺一人立即全员撤约，原人归队不能借用旧授权", t => {
  const { roles, link, step, delivered, now } = replay(t, 4);
  step(0);
  const [original] = link.tactics.current(now());
  assert.ok(link.tactics.accept({ ...original, policy: "fixed" }, now()));
  step(500);
  assert.equal(step(1000).phase, "attaching");
  roles.forEach(r => r.apply("hold"));
  step(500);
  roles.forEach(r => r.apply("active"));
  assert.equal(step(500).phase, "steady");
  Object.assign(roles[0].c, { eligible: false, reason: "local_override" });
  assert.equal(step(500).phase, "detaching");
  assert.ok(roles.every(r => r.latest().payload.assignment.phase === "release"));
  assert.deepEqual(link.tactics.current(now()), []);
  Object.assign(roles[0].c, { eligible: true, reason: null });
  assert.equal(step(500).reason, "previous_lease");
  assert.equal(delivered.length, 12);
  const [restored] = link.tactics.current(now());
  assert.equal(restored.policy, "fixed");
  assert.equal(restored.version, 1);
  assert.notEqual(restored.partyRef, original.partyRef);
  roles.forEach(r => r.apply("released"));
  assert.equal(step(500).reason, "stabilizing");
  assert.equal(step(1000).generation, 2);
  assert.ok(roles.every(r => r.latest().payload.assignment.phase === "hold"));
});

test("四人仍在原狩猎：两端交替停手超过确认窗口也不改成两人自动建议", t => {
  const { roles, link, step, now, delivered } = replay(t, 4);
  step(0);
  const [original] = link.tactics.current(now());
  assert.ok(link.tactics.accept({ ...original, policy: "free" }, now()));
  const goal = roles[0].c.goal_id;
  for (const missing of [[0, 2], [2, 3], [0], [1, 3]]) {
    roles.forEach(({ c }, i) => Object.assign(c, missing.includes(i)
      ? { eligible: false, reason: i % 2 ? "paused" : "not_running", goal_id: undefined }
      : { eligible: true, reason: null, goal_id: goal }));
    for (let i = 0; i < 6; i++) {
      step(500);
      assert.deepEqual(link.tactics.current(now()), []);
      assert.equal(delivered.length, 0);
    }
  }
  roles.forEach(({ c }) => Object.assign(c, { eligible: true, reason: null, goal_id: goal }));
  assert.equal(step(500).reason, "free");
  const [team] = link.tactics.current(now());
  assert.equal(team.rosterVersion, original.rosterVersion);
  assert.equal(team.version, 1);
  assert.notEqual(team.partyRef, original.partyRef);
  assert.equal(link.tactics.accept(original, now()), false);
  assert.equal(delivered.length, 0);
});

test("暂时缺执行反馈不能给真缩员预先累计确认，换请求后按新队处理", t => {
  const { roles, link, step, now, delivered } = replay(t, 4);
  step(0);
  const [team] = link.tactics.current(now());
  assert.ok(link.tactics.accept({ ...team, policy: "free" }, now()));
  roles[3].c.eligible = false;
  step(500);
  Object.assign(roles[3].c, { reason: "not_running" });
  step(1000);
  roles[3].c.request_id = "another-hunt";
  assert.equal(step(500).reason, "stabilizing");
  assert.equal(delivered.length, 0);
  assert.equal(step(1000).phase, "attaching");
  assert.equal(delivered.length, 3);
  assert.equal(link.tactics.current(now())[0].policy, "auto");
});

test("互见缺样同时有成员停手，旧页面不能沿用全员恢复后的授权", t => {
  const { roles, link, step, now, delivered } = replay(t, 4);
  step(0);
  const [original] = link.tactics.current(now());
  assert.ok(link.tactics.accept({ ...original, policy: "free" }, now()));
  roles[0].c.players_complete = false;
  Object.assign(roles[3].c, { eligible: false, reason: "paused" });
  step(500);
  assert.deepEqual(link.tactics.current(now()), []);
  roles[0].c.players_complete = true;
  Object.assign(roles[3].c, { eligible: true, reason: null });
  assert.equal(step(500).reason, "free");
  assert.equal(link.tactics.accept(original, now()), false);
  assert.equal(delivered.length, 0);
});

test("首次确认缩员时链路滞后，随后追平旧观察不能提前分区", t => {
  const { roles, step, delivered } = replay(t, 4);
  step(0);
  Object.assign(roles[3].c, { eligible: false, reason: "not_running" });
  step(500);
  Object.assign(roles[3].c, { reason: "not_hunting" });
  assert.equal(step(1000, false).reason, "stabilizing");
  assert.equal(step(500).reason, "stabilizing");
  assert.equal(delivered.length, 0);
  assert.equal(step(500).phase, "attaching");
});

test("短写锁释放后至下一次轮询前，旧页面不能在数据库恢复瞬间覆盖手选", t => {
  const { root, link, step, now, delivered } = replay(t);
  step(0);
  const [team] = link.tactics.current(now());
  assert.ok(link.tactics.accept({ ...team, policy: "free" }, now()));
  const db = new DatabaseSync(join(root, "private/botfleet/dev/tactics.sqlite"));
  try {
    db.exec("BEGIN IMMEDIATE");
    assert.equal(step(500).reason, "tactics_busy");
  } finally {
    db.close();
  }
  assert.deepEqual(link.tactics.current(now()), []);
  assert.equal(link.tactics.accept(team, now()), false);
  assert.equal(step(500).reason, "free");
  assert.equal(delivered.length, 0);
});

test("战术库持续占写锁时撤旧约，不重启、不累计角色失败，恢复后须重新确认", t => {
  const { root, roles, step, link, now, delivered } = replay(t);
  step(0);
  const [team] = link.tactics.current(now());
  assert.ok(link.tactics.accept({ ...team, policy: "fixed" }, now()));
  step(500);
  step(1000);
  roles.forEach(r => r.apply("hold"));
  step(500);
  roles.forEach(r => r.apply("active"));
  assert.equal(step(500).phase, "steady");
  const old = roles[0].latest().payload.assignment;
  const db = new DatabaseSync(join(root, "private/botfleet/dev/tactics.sqlite"));
  try {
    db.exec("BEGIN IMMEDIATE");
    assert.equal(step(500).reason, "tactics_busy");
    assert.ok(roles.every(r => r.latest().payload.assignment.phase === "release"));
    roles.forEach(r => r.apply("released"));
    for (let i = 0; i < 3; i++) assert.equal(step(1000).reason, "tactics_busy");
    assert.deepEqual(link.tactics.current(now()), []);
    assert.equal(delivered.length, 6);
  } finally {
    db.close();
  }
  assert.equal(step(500).reason, "stabilizing");
  const [restored] = link.tactics.current(now());
  assert.notEqual(restored.partyRef, team.partyRef);
  assert.equal(restored.policy, "fixed");
  assert.equal(link.tactics.accept(team, now()), false);
  assert.equal(step(1000).phase, "attaching");
  const next = roles[0].latest().payload.assignment;
  assert.equal(next.epoch, old.epoch);
  assert.ok(next.generation > old.generation);
  assert.equal(next.phase, "hold");
});

test("稳定缩员只需原先一秒双路确认，三人新队不继承四人自由偏好", t => {
  const { roles, link, step, delivered, now } = replay(t, 4);
  step(0);
  const [original] = link.tactics.current(now());
  assert.ok(link.tactics.accept({ ...original, policy: "free" }, now()));
  assert.equal(step(500).reason, "free");
  roles[3].c.eligible = false;
  assert.equal(step(500).reason, "stabilizing");
  assert.equal(step(999).reason, "stabilizing");
  assert.equal(step(1, false).reason, "stabilizing");
  assert.deepEqual(link.tactics.current(now()), []);
  assert.equal(step(1).phase, "attaching");
  assert.equal(delivered.length, 3);
  const [replacement] = link.tactics.current(now());
  assert.equal(replacement.policy, "auto");
  assert.equal(replacement.version, 0);
  assert.equal(replacement.rosterVersion, original.rosterVersion + 1);
  assert.equal(replacement.members.length, 3);
});

test("暂缺期间变更队伍名册或狩猎请求，不能继承偏好或借用旧子集观察", t => {
  for (const change of ["roster", "request"]) {
    const { roles, link, step, delivered, now } = replay(t, 4);
    step(0);
    const [original] = link.tactics.current(now());
    assert.ok(link.tactics.accept({ ...original, policy: "free" }, now()));
    roles[3].c.eligible = false;
    assert.equal(step(500).reason, "stabilizing");
    if (change === "roster") roles.slice(0, 3).forEach(r => { r.c.party_member_ids = [1, 2, 3]; });
    else roles[1].c.request_id = "another-hunt";
    assert.equal(step(1000).reason, "stabilizing");
    assert.equal(delivered.length, 0);
    const [replacement] = link.tactics.current(now());
    assert.equal(replacement.rosterVersion, original.rosterVersion + 1);
    assert.equal(replacement.policy, "auto");
    assert.equal(step(1000).phase, "attaching");
  }
});

test("平台方案另用 schema 3，切自由行动只撤约，旧终态不续签", t => {
  const { roles, link, step, delivered, now } = replay(t);
  roles.forEach(r => Object.assign(r.c, { advisory_version: 1 }));
  const platforms = Object.fromEntries(roles.map(({ bot }, i) => [bot.split("/")[1], {
    terrain_version: "t1-12345678", platforms: `${i + 1}:0:500`,
  }]));
  step(0);
  const team = link.tactics.current(now())[0];
  assert.ok(link.tactics.accept({ ...team, policy: "experience" }, now()));
  assert.equal(step(500).reason, "stabilizing");
  link.tactics.record(link.tactics.current(now())[0], { mapId: 42, terrainVersion: "t1-12345678", reports: [],
    decision: "trial", recommended: "experience", reason: "已通过平台预演", platforms }, now());
  assert.equal(step(500).reason, "stabilizing");
  step(1000);
  roles.forEach(r => r.apply("hold"));
  step(500);
  for (const role of roles) {
    const plan: Assignment = role.latest().payload.assignment;
    assert.equal(plan.schema, 3);
    assert.ok(!("advisory" in plan));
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

test("默认自动换区通过原双端撤约屏障；收到全员释放再握手，试行期间续租不重发 hold", t => {
  const { roles, link, step, now, delivered } = replay(t);
  roles.forEach(r => Object.assign(r.c, { advisory_version: 1 }));
  const terrain = "t1-12345678";
  const platforms = Object.fromEntries(roles.map(({ bot }, i) => [bot.split("/")[1], {
    terrain_version: terrain, platforms: `${i + 1}:0:500`,
  }]));
  step(0);
  const start = now();
  step(1000);
  roles.forEach(r => r.apply("hold"));
  step(500);
  roles.forEach(r => r.apply("active"));
  assert.equal(step(500).phase, "steady");
  const record = (trial: boolean) => link.tactics.record(link.tactics.current(now())[0], {
    mapId: 42, terrainVersion: terrain, platforms,
    reports: [{ ...emptyReport("fixed", []), exp: 120, perMinute: 120, settledMs: 60000, coveredMs: 60000 }],
    decision: trial ? "trial" : "hold", recommended: "experience", reason: "自动试行",
    auto: { key: "one", profile: "same", changed: ["A1", "A2"], members: [] },
  }, now());
  while (now() - start < 70000) {
    if (now() - start >= 60000 && (now() - start) % 2000 === 0) record(true);
    const sent = delivered.length;
    const group = step(1000);
    assert.equal(group.phase, "steady", group.reason ?? "等宽基线期间分工应保持稳定");
    if (delivered.length !== sent) roles.forEach(r => r.apply("active"));
  }
  record(true);
  assert.equal(step(500).phase, "detaching");
  roles.forEach(r => assert.equal(r.latest().payload.assignment.phase, "release"));
  roles[0].apply("released");
  assert.equal(step(500).reason, "previous_lease");
  roles[1].apply("released");
  assert.equal(step(500).reason, "stabilizing");
  assert.equal(step(1000).phase, "attaching");
  roles.forEach(r => r.apply("hold"));
  record(false);
  assert.equal(step(500).phase, "activating");
  roles.forEach(r => {
    assert.equal(r.latest().payload.assignment.schema, 3);
    r.apply("active");
  });
  for (let i = 0; i < 8; i++) {
    record(false);
    const sent = delivered.length;
    assert.equal(step(1000).phase, "steady");
    if (delivered.length !== sent) roles.forEach(r => r.apply("active"));
  }
  assert.equal(delivered.filter(d => d.payload.assignment.phase === "hold").length, 4);
  for (const { payload: { assignment } } of delivered) {
    if (assignment.phase === "active") assert.equal(assignment.advisory, true);
    else assert.ok(!("advisory" in assignment));
  }
});
