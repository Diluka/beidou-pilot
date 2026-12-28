import assert from "node:assert/strict";
import {
  existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync,
  symlinkSync, unlinkSync, utimesSync, writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
import { bands, Fleet } from "../lib/fleet/engine.ts";
import type { Ack, Assignment } from "../lib/fleet/protocol.ts";
import { FleetStore } from "../lib/fleet/store.ts";
import { fleetView } from "../lib/fleet/status.ts";

function role(root: string, i: number, members: number[]) {
  const id = `dev/角色${i}`;
  const dir = join(root, "private/workbenches", id, "bot");
  mkdirSync(dir, { recursive: true });
  const c = {
    schema: 2, party_status: "joined", party_id: 7, party_generation: i + 2, party_member_ids: [...members],
    policy: "auto", eligible: true, reason: null as string | null, sample_seq: 0,
    character_id: i, request_id: `hunt-${i}`, goal_id: `${"f".repeat(32)}:g1`,
    players_complete: true, visible_ids: members.filter((peer) => peer !== i),
    terrain_left: -669, terrain_right: 2649, applied: null as Ack | null,
  };
  const state = {
    mode: "agent", session_id: i.toString(16).padStart(32, "0"), x: 123, y: 12, hp: 9, max_hp: 10,
    map_id: 42, scene_generation: i + 1, coordination: c,
  };
  return { id, dir, file: join(dir, "state.json"), conf: join(dir, "coord.conf"), state, c };
}

type Role = ReturnType<typeof role>;

// 回执只取自角色实际收到的文件，不能复用引擎的内存分配或解码器。
function wire(bot: Role) {
  const lines = readFileSync(bot.conf, "utf8").trimEnd().split("\n");
  assert.equal(lines.length, 21);
  const msg: Record<string, string> = {};
  for (const line of lines) {
    const [key, value, extra] = line.split("=");
    assert.ok(key && value && extra === undefined, line);
    msg[key] = value;
  }
  assert.equal(Object.keys(msg).length, 21);
  assert.equal(msg.schema, "2");
  assert.equal(msg.bot_id, bot.id);
  assert.equal(msg.party_id, String(bot.c.party_id));
  assert.match(msg.epoch, /^[a-f0-9]{32}$/);
  assert.match(msg.x_max_inclusive, /^[01]$/);
  return msg;
}

function ack(bot: Role, result: string, changes: Ack = {}) {
  const m = wire(bot);
  bot.c.applied = {
    session_id: m.session_id, character_id: +m.character_id, request_id: m.request_id, goal_id: m.goal_id,
    party_id: +m.party_id, party_generation: +m.party_generation, participants: m.participants,
    map_id: +m.map_id, scene_generation: +m.scene_generation, epoch: m.epoch,
    phase: m.phase, generation: +m.generation, revision: +m.revision, lease_until_ms: +m.lease_until_ms,
    x_min: +m.x_min, x_max: +m.x_max, x_max_inclusive: m.x_max_inclusive === "1", assist_px: +m.assist_px,
    hunt_version: 12, result, ...changes,
  };
}

class Replay {
  readonly root = mkdtempSync(join(tmpdir(), "fleet-replay-"));
  readonly store = new FleetStore(this.root, "dev");
  fleet = new Fleet(this.store);
  now = 1_800_000_000_000;
  readonly bots: Role[];

  constructor(t: TestContext, count = 2) {
    t.after(() => rmSync(this.root, { recursive: true, force: true }));
    const members = Array.from({ length: count }, (_, index) => index + 1);
    this.bots = members.map((i) => role(this.root, i, members));
  }

  start(retry = false) {
    mkdirSync(this.store.directory, { recursive: true });
    this.fleet = new Fleet(this.store);
    this.fleet.start(this.now, retry);
  }

  publish(ms: number, bots = this.bots) {
    this.now += ms;
    for (const { c, file, state } of bots) {
      c.sample_seq++;
      writeFileSync(file, JSON.stringify(state));
      utimesSync(file, this.now / 1000, this.now / 1000);
    }
  }

  step(ms: number, bots = this.bots) {
    this.publish(ms, bots);
    return this.fleet.tick(this.now);
  }

  group(ms: number, bots = this.bots) {
    return this.step(ms, bots).groups["7:42"];
  }

  begin() {
    this.start();
    this.step(0);
    assert.equal(this.group(1000).phase, "attaching");
  }

  activate() {
    for (const bot of this.bots) {
      assert.equal(wire(bot).phase, "hold");
      ack(bot, "hold");
    }
    assert.equal(this.group(500).phase, "activating");
    for (const bot of this.bots) ack(bot, "active");
    const state = this.step(500);
    for (const group of Object.values(state.groups)) assert.equal(group.phase, "steady");
    return state;
  }

  attach() {
    this.begin();
    return this.activate();
  }
}

test("预演不落盘；每个候选都要有相隔一秒的不同样本", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  assert.deepEqual(r.fleet.tick(r.now, true).groups, {});
  r.step(0, [a]);
  assert.equal(r.fleet.tick(r.now, true).groups["7:42"].reason, "member_count");
  r.step(0, [b]);
  assert.deepEqual(r.fleet.tick(r.now, true).groups["7:42"].ranges[a.id], {
    x_min: -669, x_max: 990, x_max_inclusive: false, assist_px: 20,
  });
  assert.equal(existsSync(r.store.directory), false);
  r.step(999);
  assert.equal(r.group(1, [a]).reason, "stabilizing");
  assert.equal(existsSync(a.conf), false);
  assert.equal(r.step(2501, []).bots[a.id].reason, "observation_stale");
});

test("二至六人分区无缝覆盖，只有最右区含右端点，窄图限制补位", (t) => {
  for (let n = 2; n <= 6; n++) {
    assert.deepEqual(bands(0, n - 1, n), []);
    for (const width of [n, 5 * n, 3318]) {
      const ranges = bands(-669, width - 669, n);
      assert.equal(ranges.length, n);
      let edge = -669;
      for (const [i, range] of ranges.entries()) {
        assert.equal(range.x_min, edge);
        assert.ok(range.x_max > edge);
        assert.equal(range.x_max_inclusive, i === n - 1);
        assert.equal(range.assist_px, Math.min(20, Math.floor(width / (2 * n))));
        edge = range.x_max;
      }
      assert.equal(edge, width - 669);
    }
  }
  new Replay(t, 6).attach();
});

test("文件协调器不主动签发建议；接管有效建议时按原期限解除，拒绝非法标志", t => {
  const r = new Replay(t);
  r.bots.forEach(b => Object.assign(b.c, { advisory_version: 1 }));
  const state = r.attach();
  const [a] = r.bots;
  const sent = state.groups["7:42"].sent![a.id];
  assert.equal(sent.phase, "active");
  assert.ok(!("advisory" in sent));
  const suggestion = { ...sent, advisory: true as const };
  r.store.write(a.id, suggestion);
  const text = readFileSync(a.conf, "utf8");
  assert.match(text, /^advisory=1$/m);
  assert.deepEqual(r.store.residual(a.id, r.now), suggestion);
  for (const invalid of ["advisory=0", "advisory=true", "advisory=1\nadvisory=1"]) {
    writeFileSync(a.conf, text.replace("advisory=1", invalid));
    assert.equal(r.store.residual(a.id, r.now), "invalid");
  }
  for (const phase of ["hold", "release"]) {
    writeFileSync(a.conf, text.replace("phase=active", `phase=${phase}`));
    assert.equal(r.store.residual(a.id, r.now), "invalid");
  }
  writeFileSync(a.conf, text);
  r.start();
  const release = wire(a);
  assert.equal(release.phase, "release");
  assert.equal(+release.lease_until_ms, sent.lease_until_ms);
  assert.ok(!("advisory" in release));
});

test("同图候选互见与地形必须一致，第三人回图要先解除旧组", (t) => {
  const r = new Replay(t, 3);
  const [a, b, c] = r.bots;
  r.start();
  a.c.visible_ids = [2];
  assert.equal(r.group(1000).reason, "peer_unconfirmed");
  a.c.visible_ids = [2, 3, 3];
  assert.equal(r.group(1000).reason, "peer_unconfirmed");
  a.c.visible_ids = [2, 3];
  a.c.players_complete = false;
  assert.equal(r.group(1000).reason, "incomplete");
  a.c.players_complete = true;
  a.c.terrain_left = -660;
  assert.equal(r.group(1000).reason, "bounds_conflict");
  a.c.terrain_left = -669;
  c.state.map_id = 43;
  assert.equal(r.step(1000).groups["7:43"].reason, "member_count");
  assert.equal(r.group(1000).phase, "attaching");
  assert.equal(existsSync(c.conf), false);
  c.state.map_id = 42;
  assert.equal(r.group(500).reason, "members_changed");
  assert.equal(wire(b).phase, "release");
  for (const bot of [a, b]) ack(bot, "released");
  r.step(500);
  assert.equal(r.group(1000).generation, 2);
  assert.equal(wire(c).phase, "hold");
});

test("屏障核对每份回执；在途续租不能延长已确认的期限", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.begin();
  ack(a, "hold");
  for (const bad of [{ revision: 2 }, { epoch: "e".repeat(32) }, { goal_id: "stale" }, { generation: 2 }]) {
    ack(b, "hold", bad);
    assert.deepEqual(r.group(500).waiting, { [b.id]: 1 });
    assert.equal(wire(a).phase, "hold");
  }
  ack(b, "hold");
  assert.equal(r.group(500).phase, "activating");
  ack(a, "active");
  ack(b, "active", { assist_px: 0 });
  assert.equal(r.group(500).phase, "activating");
  ack(b, "positioning");
  assert.equal(r.group(500).phase, "positioning");
  ack(b, "active");
  assert.equal(r.group(500).phase, "steady");
  ack(a, "positioning");
  assert.equal(r.group(500).phase, "positioning");
  const info = r.group(2000);
  assert.deepEqual(info.waiting, { [a.id]: 3, [b.id]: 3 });
  assert.equal(info.confirmed?.[b.id].lease_until_ms, r.now + 4000);
  assert.equal(info.sent?.[b.id].lease_until_ms, r.now + 8000);
  ack(a, "active");
  assert.deepEqual(r.group(2000).waiting, { [b.id]: 3 });
  assert.equal(r.group(500).reason, "lease_expired");
  assert.equal(wire(a).phase, "release");
  assert.equal(+wire(b).lease_until_ms, r.now + 5500);
});

test("队号、队伍代次或参与者不符的回执不能通过屏障", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.begin();
  ack(a, "hold");
  for (const bad of [{ party_id: 8 }, { party_generation: 3 }, { participants: "1,2,3" }]) {
    ack(b, "hold", bad);
    assert.deepEqual(r.group(500).waiting, { [b.id]: 1 });
  }
  ack(b, "hold");
  assert.equal(r.group(500).phase, "activating");
});

test("撤回的 hold 不能与后来到达的队友回执拼接", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.begin();
  ack(a, "hold");
  r.step(500);
  a.c.applied = null;
  ack(b, "hold");
  assert.equal(r.group(500).reason, "unconfirmed");
  assert.equal(wire(b).phase, "release");
});

test("其他计划的 active 不能续租", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.attach();
  r.step(2000);
  ack(a, "active", { generation: 99 });
  assert.equal(r.group(1500).reason, "unconfirmed");
  assert.equal(wire(b).phase, "release");
});

test("续租不重置连续定位的三十秒上限", (t) => {
  const r = new Replay(t);
  r.attach();
  ack(r.bots[0], "positioning");
  r.step(500);
  for (let i = 0; i < 29; i++) {
    for (const bot of r.bots) ack(bot, "positioning");
    assert.equal(r.group(1000).phase, "positioning");
  }
  assert.equal(r.group(1000).reason, "band_unreachable");
});

test("重启清退旧轮，失联者到期后重新认领；丢失互见即解除", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.attach();
  const old = wire(a);
  r.start();
  assert.equal(wire(a).phase, "release");
  assert.equal(wire(a).epoch, old.epoch);
  assert.equal(r.group(1000).phase, "detaching");
  ack(a, "released");
  r.step(1000);
  assert.equal(wire(b).phase, "release");
  r.step(5500);
  r.step(1000);
  assert.notEqual(wire(b).epoch, old.epoch);
  assert.equal(wire(b).phase, "hold");
  a.c.visible_ids = [];
  assert.equal(r.group(500).reason, "peer_unconfirmed");
  assert.equal(wire(b).phase, "release");
});

test("损坏快照不刷新年龄；其余成员解除后仍须等失联者", (t) => {
  const r = new Replay(t, 3);
  const [a, b, c] = r.bots;
  r.attach();
  writeFileSync(c.file, "{");
  r.step(2000, [a, b]);
  assert.equal(r.group(501, [a, b]).reason, "observation_stale");
  assert.equal(wire(a).phase, "release");
  for (const bot of [a, b]) ack(bot, "released");
  for (let i = 0; i < 2; i++) assert.equal(r.group(1000, [a, b]).phase, "detaching");
  assert.equal(wire(a).phase, "release");
});

test("发布一半写失败要撤销，跨重启指数退避，第三次失败后手动重试", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.start();
  r.step(0);
  const write = r.store.write.bind(r.store);
  const fault = t.mock.method(r.store, "write", (bot: string, msg: Assignment) => {
    if (bot === b.id) throw Object.assign(new Error("full"), { code: "ENOSPC" });
    write(bot, msg);
  });
  assert.equal(r.group(1000).reason, "write_failed");
  fault.mock.restore();
  assert.equal(wire(a).phase, "release");
  // 旧 Python Plan.key 为这两个中文角色生成的键；升级后需继承同一份退避记录。
  assert.deepEqual(JSON.parse(readFileSync(join(r.store.directory, "attach-state.json"), "utf8")), {
    d7f1b78fb1dc824ad1eb1ca80b979cd701d268bb95a674945a691c785e8b6e8f: [1, r.now + 10000],
  });
  ack(a, "released");
  for (const delay of [10000, 20000]) {
    r.start();
    const info = r.group(0);
    assert.equal(info.reason, "backoff");
    assert.equal(info.retry_ms, r.now + delay);
    r.step(delay);
    assert.equal(r.group(1000).phase, "attaching");
    assert.equal(r.group(2501).reason, "hold_timeout");
    for (const bot of r.bots) ack(bot, "released");
  }
  assert.equal(r.group(100000).reason, "paused");
  r.start(true);
  assert.equal(r.group(0).reason, "stabilizing");
});

test("握手期间队伍代次或目标发生变化后，面板不得展示旧回执和分区", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.begin();
  ack(a, "hold");
  ack(b, "hold");
  r.step(500);
  ack(a, "active");
  r.store.saveState(r.step(500));
  const view = () => fleetView(r.root, "dev", r.now);
  assert.equal(view().groups[0].phase, "activating");
  assert.equal(view().bots[0].result, "active");
  ack(a, "active", { party_generation: 88 });
  r.publish(100);
  assert.equal(view().bots[0].band, null);
  assert.equal(view().bots[0].result, null);
  ack(a, "active");
  a.c.goal_id = `${"f".repeat(32)}:g2`;
  r.publish(100);
  assert.equal(view().bots[0].result, null);
});

test("面板区分未启动、在线、心跳过期与已停止；仅输出当轮已确认的范围和期限", (t) => {
  const r = new Replay(t);
  r.publish(0);
  const preview = fleetView(r.root, "dev", r.now);
  assert.equal(preview.service, "absent");
  assert.equal(preview.groups[0].candidates.length, 2);
  assert.ok(preview.bots.every(b => !b.band && !b.result));
  assert.equal(existsSync(r.store.directory), false);
  r.attach();
  r.store.saveState(r.step(3500));
  const fresh = fleetView(r.root, "dev", r.now);
  assert.equal(fresh.owner, "cli");
  assert.equal(fresh.service, "online");
  assert.equal(fresh.groups[0].phase, "steady");
  assert.deepEqual(fresh.groups[0].waiting, r.bots.map(b => b.id));
  assert.equal(fresh.bots[0].leaseMs, 4000);
  assert.equal(fresh.bots[0].band?.x_max, 990);
  assert.doesNotMatch(JSON.stringify(fresh), /session_id|hunt-1|goal_id|request_id|epoch|applied/);
  const stale = fleetView(r.root, "dev", r.now + 2501);
  assert.equal(stale.service, "stale");
  assert.ok(stale.bots.every(b => !b.band && !b.result));
  r.fleet.shutdown(r.now);
  assert.equal(fleetView(r.root, "dev", r.now).service, "stopped");
  for (const bot of r.bots) assert.equal(wire(bot).phase, "release");
});

test("队名优先用队长工作台，即使队长未狩猎；外部队长只取同图可见名称", t => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  b.c.eligible = false;
  b.c.reason = "not_hunting";
  r.publish(0);
  const view = () => fleetView(r.root, "dev", r.now);
  function publish(bot: Role, leader: number, change = {}) {
    const runtime = join(bot.dir, "../runtime/default");
    const bridge = join(runtime, "run-1/runtime/bridge");
    mkdirSync(bridge, { recursive: true });
    const id = bot.c.character_id;
    writeFileSync(join(runtime, "host.json"), JSON.stringify({ run_id: "run-1", character_id: id }));
    writeFileSync(join(bridge, "state.json"), JSON.stringify({
      run_id: "run-1", ready: true, observed_at_ms: r.now,
      character: { id, party: { status: "joined", id: 7, generation: bot.c.party_generation, leader_id: leader, member_ids: [1, 2, 3] } },
      players: [{ character_id: 2, name: "二号角色" }, { character_id: 3, name: "外部队长" }], ...change,
    }));
  }
  assert.deepEqual(view().partyNames, {});
  publish(a, 2);
  publish(b, 2);
  const current = view();
  assert.deepEqual(current.partyNames, { 7: "角色2" });
  assert.deepEqual(current.groups[0].candidates, [a.id]);
  assert.equal(current.bots[1].partyId, 7);
  assert.equal(current.bots[1].reason, "not_hunting");
  assert.doesNotMatch(JSON.stringify(current), /run-1|二号角色|外部队长|member_ids/);
  publish(a, 3);
  assert.deepEqual(view().partyNames, {});
  publish(b, 3);
  assert.deepEqual(view().partyNames, { 7: "外部队长" });
  publish(a, 3, { players: [] });
  publish(b, 3, { observed_at_ms: r.now - 1001 });
  assert.deepEqual(view().partyNames, {});
  publish(a, 1, { run_id: "old" });
  publish(b, 4);
  assert.deepEqual(view().partyNames, {});
});

test("状态查询复核落盘心跳和已确认的保守租期", (t) => {
  const r = new Replay(t);
  const state = r.attach();
  r.store.saveState(state);
  assert.equal(r.fleet.status(r.now).groups["7:42"].phase, "steady");
  assert.equal(r.fleet.status(r.now + 2501).groups["7:42"].reason, "heartbeat_stale");
  const { confirmed } = state.groups["7:42"];
  assert.ok(confirmed);
  confirmed[r.bots[0].id].lease_until_ms = r.now + 1500;
  r.store.saveState(state);
  assert.equal(r.fleet.status(r.now).groups["7:42"].reason, "lease_expired");
});

test("场景换代重过屏障，互见不完整只保留最后可信观察的有效期", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.attach();
  a.state.scene_generation++;
  assert.equal(r.group(500).reason, "identity_changed");
  ack(b, "released");
  r.step(500);
  assert.equal(r.group(1000).generation, 2);
  r.activate();
  b.c.players_complete = false;
  assert.equal(r.group(2000).phase, "steady");
  assert.equal(r.group(501).reason, "observation_stale");
});

test("重发相同序号不刷新年龄", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.attach();
  b.c.sample_seq--;
  assert.equal(r.group(2501).reason, "observation_stale");
  assert.equal(wire(a).phase, "release");
});

test("独立状态查询按落盘序号识别重发，换会话后允许序号从头开始", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.attach();
  r.store.saveState(r.step(2000, [a]));
  b.c.sample_seq -= 2;
  r.publish(0, [b]);
  const rollback = new Fleet(r.store).status(r.now);
  assert.equal(rollback.bots[b.id].age_ms, 2000);
  assert.equal(rollback.bots[b.id].reason, "observation_stale");
  assert.equal(rollback.groups["7:42"].phase, "unknown");

  r.publish(500);
  const boundary = new Fleet(r.store).status(r.now);
  assert.equal(boundary.bots[b.id].age_ms, 2500);
  assert.equal(boundary.groups["7:42"].phase, "steady");
  b.c.sample_seq--;
  r.publish(1);
  const stale = new Fleet(r.store).status(r.now);
  assert.equal(stale.bots[b.id].age_ms, 2501);
  assert.equal(stale.bots[b.id].reason, "observation_stale");
  assert.equal(stale.groups["7:42"].phase, "unknown");

  r.publish(499);
  assert.equal(new Fleet(r.store).status(r.now).groups["7:42"].phase, "steady");
  b.state.session_id = "d".repeat(32);
  b.c.sample_seq = 0;
  b.c.applied = null;
  r.publish(500);
  const fresh = new Fleet(r.store).status(r.now);
  assert.equal(fresh.bots[b.id].age_ms, 0);
  assert.equal(fresh.bots[b.id].sample_seq, 1);
  assert.equal(fresh.bots[b.id].reason, null);
  assert.equal(fresh.groups["7:42"].phase, "unknown");
});

test("同图多队和同队多图的候选、事件与故障相互隔离", (t) => {
  const r = new Replay(t, 6);
  const [a, b, c, d, e, f] = r.bots;
  for (const bot of [a, b, e, f]) bot.c.party_member_ids = [1, 2, 5, 6];
  for (const bot of [c, d]) {
    bot.c.party_id = 8;
    bot.c.party_member_ids = [3, 4];
  }
  for (const bot of [e, f]) bot.state.map_id = 43;
  const { groups } = r.attach();
  const expected = { "7:42": [a.id, b.id], "8:42": [c.id, d.id], "7:43": [e.id, f.id] };
  assert.deepEqual(Object.fromEntries(Object.entries(groups).map(([k, g]) => [k, g.candidates])), expected);
  const events = readFileSync(join(r.store.directory, "events.jsonl"), "utf8").trimEnd().split("\n");
  assert.deepEqual(new Set(events.map((line) => {
    const { party_id, map_id } = JSON.parse(line);
    return `${party_id}:${map_id}`;
  })), new Set(Object.keys(expected)));
  a.c.visible_ids = [];
  for (let i = 0; i < 2; i++) {
    const current = r.step(500).groups;
    assert.equal(current["7:42"].phase, "detaching");
    for (const key of ["8:42", "7:43"]) {
      assert.equal(current[key].phase, "steady");
      assert.equal(current[key].generation, groups[key].generation);
    }
  }
});

test("非狩猎、禁用和远端成员不占区，参与者按角色 ID 数值排序", (t) => {
  const r = new Replay(t, 4);
  const [a, b, idle, disabled] = r.bots;
  idle.c.eligible = false;
  idle.c.reason = "not_hunting";
  disabled.c.policy = "off";
  a.c.character_id = 10;
  for (const bot of [a, b]) {
    bot.c.party_member_ids = [2, 10, 3, 4, 99];
    bot.c.visible_ids = bot.c.party_member_ids.filter((id) => id !== bot.c.character_id);
  }
  r.start();
  r.step(0);
  const { ranges } = r.group(1000);
  assert.equal(ranges[b.id].x_max, 990);
  assert.equal(ranges[a.id].x_min, 990);
  for (const bot of [a, b]) assert.equal(wire(bot).participants, "2,10");
  for (const bot of [idle, disabled]) assert.deepEqual(readdirSync(bot.dir), ["state.json"]);
});

test("不支持的协议、非法或单方队伍信息不能触发认领", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  const original = { ...a.c };
  for (const change of [
    { schema: 1 }, { party_id: null }, { party_id: 0 }, { party_id: true },
    { party_status: "unknown" }, { party_status: "none" }, { party_generation: 0 }, { party_generation: "1" },
    { party_member_ids: null }, { party_member_ids: [2] }, { party_member_ids: [1, 2, 2] }, { party_member_ids: [1, 2.5] },
  ]) {
    Object.assign(a.c, original, change, { sample_seq: a.c.sample_seq });
    assert.ok(r.step(1000).bots[a.id].reason, JSON.stringify(change));
  }
  Object.assign(a.c, original, { sample_seq: a.c.sample_seq, party_member_ids: [1, 3] });
  assert.equal(r.group(1000).reason, "party_unconfirmed");
  a.c.party_id = 9;
  a.c.party_member_ids = [1, 2];
  const { groups } = r.step(1000);
  for (const key of ["7:42", "9:42"]) assert.equal(groups[key].reason, "member_count");
  for (const bot of [a, b]) assert.equal(existsSync(bot.conf), false);
});

test("主控替换状态文件的间隙不等于退队，临时文件不能刷新观察", t => {
  const r = new Replay(t);
  r.attach();
  const [a, b] = r.bots;
  writeFileSync(`${b.file}.tmp`, "{");
  unlinkSync(b.file);
  assert.equal(r.group(500, [a]).phase, "steady");
  assert.equal(r.group(500).generation, 1);
  unlinkSync(b.file);
  assert.equal(r.group(2501, [a]).reason, "observation_stale");
});

test("动态发现工作台，移除后等旧租期结束再接纳回归角色", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.start();
  r.step(0, [a]);
  assert.equal(r.group(1000, [a]).reason, "member_count");
  r.step(500);
  assert.equal(r.group(1000).phase, "attaching");
  unlinkSync(b.file);
  const state = r.step(500, [a]);
  assert.equal(state.bots[b.id], undefined);
  assert.equal(state.groups["7:42"].phase, "detaching");
  assert.equal(wire(a).phase, "release");
  assert.equal(wire(b).phase, "hold");
  ack(a, "released");
  assert.equal(r.group(500).reason, "previous_lease");
  r.step(7000);
  assert.equal(r.group(1000).generation, 2);
});

test("换队及退队重入均须重新 hold", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.attach();
  for (const bot of r.bots) bot.c.party_id = 9;
  assert.equal(r.group(500).phase, "detaching");
  r.step(500);
  assert.equal(r.step(1000).groups["9:42"].phase, "attaching");
  a.c.party_generation++;
  assert.equal(r.step(500).groups["9:42"].reason, "identity_changed");
  ack(b, "released");
  r.step(500);
  assert.equal(r.step(1000).groups["9:42"].generation, 3);
  assert.equal(wire(a).phase, "hold");
  assert.equal(wire(a).party_generation, "4");
});

test("重启不接管其他协议版本或旧会话残留", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.attach();
  writeFileSync(a.conf, readFileSync(a.conf, "utf8").replace("schema=2", "schema=1"));
  b.state.session_id = "e".repeat(32);
  r.publish(500);
  r.start();
  assert.match(readFileSync(a.conf, "utf8"), /schema=1/);
  assert.equal(wire(b).phase, "active");
  assert.equal(r.group(0).reason, "stabilizing");
  assert.equal(r.group(1000).phase, "attaching");
  assert.equal(wire(a).phase, "hold");
});

const departed = { party_id: null, party_status: "none", party_member_ids: null, eligible: false, reason: "not_joined" };

test("狩猎中解散后重新建队不改变原请求", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.attach();
  for (const bot of r.bots) {
    ack(bot, "rejected", { reason: "identity_changed" });
    Object.assign(bot.c, departed);
  }
  assert.equal(r.group(500).phase, "detaching");
  assert.deepEqual(r.step(500).groups, {});
  for (const { c } of r.bots) {
    c.party_status = "joined";
    c.party_id = 23;
    c.party_generation += 2;
    c.party_member_ids = [1, 2];
    c.eligible = true;
    c.reason = null;
  }
  r.step(500);
  assert.equal(r.step(1000).groups["23:42"].phase, "attaching");
  assert.equal(wire(a).request_id, "hunt-1");
  assert.equal(wire(b).phase, "hold");
});

test("成员已准确回报本地解除，剩余两人无需等待旧租期即可重组", (t) => {
  const r = new Replay(t, 3);
  const [a, b, c] = r.bots;
  r.attach();
  for (const bot of r.bots) {
    ack(bot, "rejected", { reason: "identity_changed" });
    bot.c.party_member_ids = [1, 2];
    bot.c.party_generation++;
  }
  Object.assign(c.c, departed);
  assert.equal(r.group(500).phase, "detaching");
  assert.equal(r.group(500).reason, "stabilizing");
  assert.equal(r.group(1000).phase, "attaching");
  for (const bot of [a, b]) {
    assert.equal(wire(bot).participants, "1,2");
    assert.equal(wire(bot).phase, "hold");
  }
});

test("退队回执代次错误不能跳过清退", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  r.attach();
  ack(a, "rejected", { reason: "identity_changed", party_generation: 77 });
  a.c.eligible = false;
  a.c.reason = "not_joined";
  r.step(500);
  assert.equal(wire(a).phase, "release");
  ack(b, "released");
  assert.equal(r.group(500).reason, "previous_lease");
});

test("发现时忽略跨分区目录和指向其他角色的符号链接", (t) => {
  const r = new Replay(t);
  const [a, b] = r.bots;
  const base = join(r.root, "private/workbenches");
  const other = join(base, "live/其他/bot");
  mkdirSync(other, { recursive: true });
  writeFileSync(join(other, "state.json"), "{}");
  symlinkSync(join(base, "live/其他"), join(base, "dev/外链"));
  symlinkSync(join(other, "state.json"), a.file);
  symlinkSync(join(other, "coord.conf"), b.conf);
  r.publish(0, [b]);
  r.start();
  assert.deepEqual(r.fleet.tick(r.now).bots, {});
  assert.deepEqual(readdirSync(other), ["state.json"]);
});
