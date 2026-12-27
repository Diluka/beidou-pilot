import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import test, { type TestContext } from "node:test";
import { NextRequest } from "next/server.js";
import { GET, POST } from "../app/api/fleet/[environment]/tactics/route.ts";
import { login, sessionCookie } from "../lib/auth.ts";
import { HuntTactics } from "../lib/coop/tactics/index.ts";
import { refreshTactics } from "../lib/coop/tactics/refresh.ts";
import { readTactics } from "../lib/coop/tactics/store.ts";
import { previewHunt, type HuntPreview } from "../lib/coop/preview/index.ts";
import { emptyReport, type Member } from "../lib/coop/preview/windows.ts";
import type { Members } from "../lib/fleet/engine.ts";

const terrain = "t1-1234abcd";
const evidence: HuntPreview = {
  mapId: 42, terrainVersion: terrain, decision: "trial", recommended: "experience", reason: "可试行", reports: [],
  platforms: { A: { terrain_version: terrain, platforms: "1:0:100" }, B: { terrain_version: terrain, platforms: "2:0:100" } },
};

function party(stamp: number, second = 2): Members {
  return Object.fromEntries([1, second].map((id, i) => {
    const session = String(id).repeat(32);
    return [i ? "dev/B" : "dev/A", { session, seq: 1, stamp, reason: null, applied: null, roster: [1, second],
      bounds: [0, 100], platform_version: 1, terrain_version: terrain, identity: {
        session_id: session, request_id: "local-hunt", goal_id: "home:g1", party_id: 3, map_id: 42,
        character_id: id, scene_generation: id, party_generation: 1,
      } }];
  }));
}

function fixture(t: TestContext, now = Date.now()) {
  const root = mkdtempSync(path.join(tmpdir(), "coop-tactics-"));
  let tactics = new HuntTactics(root, "dev");
  t.after(() => {
    tactics.close();
    rmSync(root, { recursive: true, force: true });
  });
  const team = tactics.decide(party(now), now);
  tactics.finish(now);
  const restart = () => {
    tactics.close();
    tactics = new HuntTactics(root, "dev");
    return tactics;
  };
  return { root, tactics, team, now, restart };
}

test("同源登录仅受理当前队伍偏好，受理不等于执行，预演查询不推进计划", async t => {
  const { root, tactics, team, now } = fixture(t);
  const previous = process.env;
  process.env = { ...previous, BEIDOU_REPOSITORY_ROOT: root, BEIDOU_WEB_TOKEN: "test-token" };
  delete process.env.BEIDOU_WEB_TOKEN_FILE;
  delete process.env.BEIDOU_WEB_SESSION_FILE;
  t.after(() => { process.env = previous; });
  const origin = "https://console.example";
  const cookie = `${sessionCookie}=${login("test-token")}`;
  const body = { partyRef: team.partyRef, rosterVersion: team.rosterVersion, policy: "experience" };
  const post = (selection: unknown, headers = { origin, cookie }, environment = "dev") => POST(
    new NextRequest(`${origin}/api/fleet/${environment}/tactics`, { method: "POST", headers, body: JSON.stringify(selection) }),
    { params: Promise.resolve({ environment }) });
  assert.equal((await post(body, { origin, cookie: "" })).status, 401);
  assert.equal((await post(body, { origin: "https://other.example", cookie })).status, 403);
  assert.equal((await post(body, undefined, "other")).status, 400);
  assert.equal((await post(body, undefined, "live")).status, 409);
  assert.equal((await post({ ...body, policy: "focus" })).status, 400);
  assert.equal((await post({ ...body, platforms: {} })).status, 400);
  assert.equal((await post({ ...body, rosterVersion: 3 })).status, 409);
  const accepted = await post(body);
  assert.equal(accepted.status, 202);
  assert.deepEqual(await accepted.json(), { ok: true, policy: "experience", status: "accepted" });
  const before = tactics.current(now);
  const view = await GET(new NextRequest(`${origin}/api/fleet/dev/tactics`, { headers: { cookie } }),
    { params: Promise.resolve({ environment: "dev" }) });
  assert.equal(view.status, 200);
  const result = await view.json();
  assert.equal(result.teams[0].version, 1);
  assert.equal(result.teams[0].policy, "experience");
  assert.equal(result.teams[0].plan.policy, "fixed");
  assert.doesNotMatch(JSON.stringify(result), /local-hunt|home:g1|session_id/);
  assert.deepEqual(tactics.current(now), before);
  assert.equal((await post({ ...body, policy: "auto" })).status, 202);
  assert.equal(tactics.current(now)[0].policy, "auto");
  assert.equal((await post({ ...body, policy: "free" })).status, 202);
  assert.equal(tactics.decide(party(now), now).policy, "free");
  tactics.decide(party(now, 3), now);
  assert.equal((await post(body)).status, 409);
});

test("重启只恢复相同狩猎的偏好；名册顺序不影响，未知、换人或新请求撤销旧控件", t => {
  const { tactics, restart, team, now } = fixture(t);
  const choice = { ...team, policy: "free" as const };
  assert.ok(tactics.accept(choice, now));
  const restarted = restart();
  restarted.finish(now);
  const same = party(now);
  same["dev/B"].roster.reverse();
  const current = restarted.decide(same, now);
  assert.equal(current.policy, "free");
  assert.notEqual(current.partyRef, team.partyRef);
  assert.equal(restarted.accept(choice, now), false);
  restarted.finish(now);
  restarted.incomplete(same, now + 500);
  restarted.finish(now + 500);
  assert.deepEqual(restarted.current(now + 500), []);
  assert.equal(restarted.accept(current, now + 500), false);
  assert.deepEqual(restarted.decide(same, now + 1000), current);
  assert.equal(restarted.accept(current, now + 2500), false);
  const replacement = restarted.decide(party(now, 3), now);
  assert.equal(replacement.policy, "fixed");
  assert.ok(replacement.rosterVersion > current.rosterVersion);
  restarted.accept({ ...replacement, policy: "free" }, now);
  const other = party(now, 3);
  other["dev/A"].identity.request_id = "next-hunt";
  assert.equal(restarted.decide(other, now).policy, "fixed");
  restarted.finish(now);
  restarted.finish(now + 500);
  assert.deepEqual(restarted.current(now + 500), []);
});

for (const policy of ["free", "experience"] as const) {
  test(`断链一轮撤下控件与计划，原队重连只恢复 ${policy} 偏好，换人不继承`, t => {
    const { tactics, team, now } = fixture(t);
    const selection = { ...team, policy };
    assert.ok(tactics.accept(selection, now));
    tactics.record(tactics.current(now)[0], evidence, now);
    assert.equal(tactics.decide(party(now), now).policy, policy);
    tactics.finish(now);
    const [old] = tactics.current(now);
    // A link_offline scan omits decide; the last observation is still within FRESH.
    tactics.finish(now + 500);
    assert.deepEqual(tactics.current(now + 500), []);
    assert.equal(tactics.accept(selection, now + 500), false);
    tactics.record(old, evidence, now + 600);
    const next = tactics.decide(party(now + 1000), now + 1000);
    const [restored] = tactics.current(now + 1000);
    assert.notEqual(next.partyRef, team.partyRef);
    assert.equal(tactics.accept(selection, now + 1000), false);
    assert.equal(restored.policy, policy);
    assert.equal(restored.version, 1);
    assert.equal(restored.preview, null);
    assert.equal(next.policy, policy === "free" ? "free" : "fixed");
    assert.equal(next.platforms, undefined);
    tactics.finish(now + 1000);
    tactics.finish(now + 1500);
    const changed = tactics.decide(party(now + 2000, 3), now + 2000);
    assert.equal(changed.policy, "fixed");
    assert.equal(tactics.current(now + 2000)[0].version, 0);
    assert.equal(tactics.accept({ ...next, policy }, now + 2000), false);
  });
}

test("仅全员有能力且地形相符的方案进入试行；短时覆盖不足保持，部分采用失败后退回且不反复试行", t => {
  const { tactics, team, now } = fixture(t);
  const [before] = tactics.current(now);
  tactics.accept({ ...team, policy: "experience" }, now);
  tactics.record(before, evidence, now);
  assert.equal(tactics.decide(party(now), now).policy, "fixed");
  tactics.record(tactics.current(now)[0], evidence, now);
  const old = party(now);
  delete old["dev/A"].platform_version;
  assert.equal(tactics.decide(old, now).policy, "fixed");
  const unknown = party(now);
  unknown["dev/B"].terrain_version = "t1-11111111";
  assert.equal(tactics.decide(unknown, now).policy, "fixed");
  const trial = tactics.decide(party(now), now);
  assert.equal(trial.policy, "experience");
  assert.deepEqual(trial.platforms, { "dev/A": evidence.platforms.A, "dev/B": evidence.platforms.B });
  tactics.record(tactics.current(now)[0], { ...evidence, decision: "hold", platforms: {} }, now + 1000);
  assert.deepEqual(tactics.decide(party(now + 1000), now + 1000), trial);
  tactics.failed(team.partyRef, "band_unreachable", now + 1000);
  tactics.record(tactics.current(now + 1000)[0], evidence, now + 2000);
  assert.equal(tactics.decide(party(now + 2000), now + 2000).policy, "fixed");
  assert.match(tactics.current(now + 2000)[0].plan.reason, /band_unreachable/);
});

test("实测采用后可退回自由行动，过期证据和未知地形绝不续签平台", t => {
  const { tactics, team, now } = fixture(t);
  tactics.accept({ ...team, policy: "experience" }, now);
  tactics.record(tactics.current(now)[0], evidence, now);
  tactics.decide(party(now), now);
  const [trial] = tactics.current(now);
  tactics.record(trial, { ...evidence, decision: "adopt" }, now + 65000);
  assert.equal(tactics.decide(party(now + 65000), now + 65000).policy, "experience");
  const [adopted] = tactics.current(now + 65000);
  assert.equal(adopted.plan.trial, false);
  tactics.record(adopted, { ...evidence, decision: "rollback", recommended: "free" }, now + 67000);
  assert.equal(tactics.decide(party(now + 67000), now + 67000).policy, "free");
  for (const [i, elapsed] of [5001, 1000].entries()) {
    const start = now + 70000 + i * 10000;
    tactics.decide(party(start), start);
    tactics.accept({ ...team, policy: "experience" }, start);
    tactics.record(tactics.current(start)[0], evidence, start);
    assert.equal(tactics.decide(party(start), start).policy, "experience");
    const samples = party(start + elapsed);
    if (i) delete samples["dev/B"].terrain_version;
    assert.equal(tactics.decide(samples, start + elapsed).policy, "fixed");
  }
});

test("已采纳超过试行期后，短暂停顿保持分工，恢复清除计时，连续一个保持期缺证才退回", t => {
  const { tactics, team, now } = fixture(t);
  tactics.accept({ ...team, policy: "experience" }, now);
  tactics.record(tactics.current(now)[0], evidence, now);
  const trial = tactics.decide(party(now), now);
  for (let second = 1; second <= 240; second++) {
    const at = now + second * 1000;
    const paused = second < 62 || second === 121 || second >= 180;
    tactics.record(tactics.current(at)[0], { ...evidence, decision: paused ? "hold" : "adopt" }, at);
    const next = tactics.decide(party(at), at);
    if (second < 240) assert.deepEqual(next, trial);
    else assert.equal(next.policy, "fixed");
  }
  assert.match(tactics.current(now + 240000)[0].plan.reason, /连续 60 秒/);
});

test("切换后不沿用上一方案的建议；试行中始终未达到共同证据门槛，最晚两分钟回退", t => {
  const { tactics, team, now } = fixture(t);
  const [fixed] = tactics.current(now);
  tactics.record(fixed, evidence, now);
  tactics.accept({ ...team, policy: "free" }, now);
  tactics.decide(party(now + 100), now + 100);
  tactics.accept({ ...team, policy: "experience" }, now + 100);
  assert.equal(tactics.decide(party(now + 200), now + 200).policy, "free");
  const start = now + 61000;
  tactics.decide(party(start), start);
  tactics.record(tactics.current(start)[0], evidence, start);
  assert.equal(tactics.decide(party(start), start).policy, "experience");
  const [trial] = tactics.current(start);
  tactics.record(trial, { ...evidence, decision: "hold" }, start + 119000);
  assert.equal(tactics.decide(party(start + 119000), start + 119000).policy, "experience");
  assert.equal(tactics.decide(party(start + 120000), start + 120000).policy, "fixed");
  assert.equal(tactics.current(start + 120000)[0].plan.rollback, true);
});

test("手选等宽时后台仍读取共同窗口，预演 150 EXP/分不触发分区", async t => {
  const start = Date.now() - 120000;
  const { root, tactics, team } = fixture(t, start);
  assert.ok(tactics.accept({ ...team, policy: "fixed" }, start));
  const now = start + 120000;
  t.mock.method(Date, "now", () => now);
  tactics.decide(party(now), now);
  let reads = 0;
  const refresh = () => refreshTactics(root, "dev", { async eval(environment, _script, keys) {
    assert.equal(environment, "dev");
    reads++;
    const id = keys[0] === "telemetry:A:samples" ? 1 : 2;
    const rows = Array.from({ length: 121 }, (_, i) => [`${start + i * 1000}-0`, JSON.stringify({
      schema: 1, run: `${String(id).repeat(32)}:1`, seq: i + 1, ts_ms: start + i * 1000, elapsed_ms: i * 1000,
      character_id: id, map_id: 42, scene_generation: id, party_id: 3, party_generation: 1, roster: "t1-abcd1234",
      level: 42, job: 100, equipment: "eq", skill_profile: "skill", phase: "fight", mode: "coordinated", scope: "e:1",
      policy: "fixed", participant_count: 2, positioning: false, terrain_version: terrain, platform: id,
      exp: id === 1 ? i : Math.floor(1.5 * i),
      platforms: [[1, 0, 100, 0, 2], [2, 0, 100, 50, 2]], edges: [],
    }), "1"]);
    return ["", `${now}-0`, rows.length, ...rows];
  } });
  await Promise.all([refresh(), refresh()]);
  assert.equal(reads, 2);
  const [view] = readTactics(root, "dev", now);
  assert.equal(view.preview?.reports.find(r => r.policy === "fixed")?.perMinute, 150);
  assert.equal(view.preview?.decision, "trial");
  assert.equal(tactics.decide(party(now), now).policy, "fixed");
});

test("旧库仅未选择过策略的等宽默认行升级为自动，手动等宽不变，重启不恢复分工", t => {
  for (const version of [0, 1]) {
    const { root, team, now, restart } = fixture(t);
    const db = new DatabaseSync(path.join(root, "private/botfleet/dev/tactics.sqlite"));
    db.prepare("UPDATE tactics SET policy='fixed', version=?").run(version);
    db.close();
    const worker = restart();
    assert.deepEqual(worker.current(now), []);
    const next = worker.decide(party(now), now);
    assert.notEqual(next.partyRef, team.partyRef);
    assert.equal(next.policy, "fixed");
    assert.equal(worker.current(now)[0].policy, version ? "fixed" : "auto");
    assert.equal(worker.current(now)[0].version, version);
  }
});

test("预演读快照未结束时仍可刷新名册，写锁引发的缺席不能让旧控件复活", t => {
  const { root, tactics, team, now } = fixture(t);
  assert.ok(tactics.accept({ ...team, policy: "free" }, now));
  const db = new DatabaseSync(path.join(root, "private/botfleet/dev/tactics.sqlite"));
  try {
    db.exec("BEGIN; SELECT * FROM tactics");
    assert.equal(tactics.decide(party(now + 500), now + 500).policy, "free");
    tactics.finish(now + 500);
    db.exec("ROLLBACK; BEGIN IMMEDIATE");
    assert.equal(tactics.tryUpdate(now + 1000, t => t.finish(now + 1000)), false);
    db.exec("ROLLBACK");
    const next = now + 1500;
    assert.equal(tactics.tryUpdate(next, t => {
      const restored = t.decide(party(next), next);
      assert.notEqual(restored.partyRef, team.partyRef);
      assert.equal(restored.policy, "free");
      assert.equal(t.accept(team, next), false);
    }), true);
    assert.throws(() => tactics.tryUpdate(next, () => db.exec("SELECT * FROM missing_table")), /no such table/);
  } finally {
    db.close();
  }
});

test("间歇接地、每 5 秒一次热力仍能自动试行，基线退出遥测窗口后可采纳并保持", async t => {
  const start = 1_800_000_000_000;
  const { root, tactics } = fixture(t, start);
  let now = start;
  t.mock.method(Date, "now", () => now);
  const refresh = async (seconds: number) => {
    now = start + seconds * 1000;
    tactics.decide(party(now), now);
    await refreshTactics(root, "dev", { async eval(_environment, _script, keys) {
      const id = keys[0] === "telemetry:A:samples" ? 1 : 2;
      const rows = [];
      // After three seconds of handoff only the new generation remains in the reader.
      const assigned = seconds >= 75;
      for (let i = assigned ? 75 : 0; i <= seconds; i++) {
        const ms = i * 1000;
        const heat = i >= 30 && i % 5 === 0 ? {
          from_ms: 0, to_ms: ms, other_players: "seen", party_relation: "teammate", exp_sharing: "unknown",
          cells: [[id, 0, 101, 30000, 60, 30000, 5, 30000, 30000, ms, ms, ms, 30000, 30000]],
        } : undefined;
        rows.push([`${start + ms}-0`, JSON.stringify({
          schema: 1, run: `${String(id).repeat(32)}:1`, seq: i + 1, ts_ms: start + ms, elapsed_ms: ms,
          character_id: id, map_id: 42, scene_generation: id, party_id: 3, party_generation: 1, roster: "t1-abcd1234",
          level: 42, job: 100, equipment: "eq", skill_profile: "skill", phase: "fight", mode: "coordinated",
          scope: assigned ? "e:2" : "e:1", policy: assigned ? "experience" : "fixed", zone: assigned ? `${id}:0:100` : undefined,
          participant_count: 2, positioning: false, terrain_version: terrain, platform: id, hp: 500, hp_margin: 300,
          rope: !assigned && i % 6 === 2 * id,
          exp: assigned ? 72 + 2 * (Math.min(i, 200) - 75) : i, heat,
          platforms: [[1, 0, 100, 0, 2], [2, 0, 100, 50, 2]], edges: [],
        }), "1"]);
      }
      return ["", `${now}-0`, rows.length, ...rows];
    } });
    const preview = tactics.current(now)[0].preview!;
    tactics.decide(party(now), now);
    return { preview, plan: readTactics(root, "dev", now)[0].plan };
  };
  for (let s = 60; s < 72; s += 2) {
    const { plan, preview } = await refresh(s);
    assert.equal(plan.policy, "fixed");
    assert.equal(preview.decision, s % 6 === 0 ? "trial" : "hold", preview.reason);
  }
  const trial = await refresh(72);
  assert.equal(trial.plan.trial, true, trial.preview.reason);
  assert.deepEqual(trial.plan.platforms, { "dev/A": evidence.platforms.A, "dev/B": evidence.platforms.B });
  for (let s = 74; s < 136; s += 2) assert.equal((await refresh(s)).plan.trial, true);
  const adopted = await refresh(136);
  assert.equal(adopted.preview.decision, "adopt", adopted.preview.reason);
  assert.equal(adopted.plan.trial, false);
  assert.equal(adopted.preview.reports.find(r => r.policy === "fixed")?.exp, null);
  for (let s = 140; s <= 200; s += 4) assert.equal((await refresh(s)).plan.since, trial.plan.since);
  let decline = 0;
  for (let s = 204; s <= 300; s += 4) {
    const { plan, preview } = await refresh(s);
    if (!decline && preview.auto?.declined) decline = s;
    if (decline && s - decline >= 60) {
      assert.equal(plan.policy, "fixed");
      assert.match(plan.reason, /持续下降/);
      return;
    }
    assert.equal(plan.since, trial.plan.since);
  }
  assert.fail("实收停滞后没有重新探索等宽区域");
});

function autoFixture(t: TestContext, advisory = false) {
  const { tactics, now, team, root } = fixture(t);
  const members = (at: number) => {
    const group = party(at);
    if (advisory) for (const member of Object.values(group)) member.advisory_version = 1;
    return group;
  };
  if (advisory) tactics.decide(members(now), now, { epoch: "e", generation: 1 });
  const first: HuntPreview = { ...evidence,
    auto: { key: "first", profile: "same", changed: ["A", "B"], members: [] },
    reports: (["fixed", "experience"] as const).map(policy => ({ ...emptyReport(policy, []),
      coveredMs: 60000, settledMs: 60000, exp: 120, perMinute: 120 })),
  };
  const second: HuntPreview = { ...first, auto: { ...first.auto!, key: "second" },
    platforms: { A: evidence.platforms.B, B: evidence.platforms.A } };
  const tick = (second: number, preview: HuntPreview) => {
    const at = now + second * 1000;
    tactics.record(tactics.current(at, "3:42")[0], preview, at);
    tactics.decide(members(at), at);
    return tactics.current(at)[0].plan;
  };
  assert.equal(readTactics(root, "dev", now)[0].policy, "auto");
  for (let i = 60; i < 70; i += 2) assert.equal(tick(i, first).policy, "fixed");
  const trial = tick(70, first);
  assert.equal(trial.trial, true);
  assert.equal(trial.auto?.baseline?.policy, "fixed");
  return { tactics, now, team, tick, first, second, trial, root, members };
}

test("建议平台切手动经验优先：撤掉旧预演，排除交接期间的旧代，硬等宽和首次硬试行仍能对照", async t => {
  const { tactics, now: start, team, tick, first, root, members } = autoFixture(t, true);
  const old = tick(140, { ...first, decision: "hold" });
  assert.equal(old.advisory, true);
  assert.equal(old.policy, "experience");
  let now = start + 140_100;
  t.mock.method(Date, "now", () => now);
  assert.ok(tactics.accept({ ...team, policy: "experience" }, now));
  const [pending] = tactics.current(now);
  // The reader sees the new preference while the outgoing plan still has advisory evidence.
  await refreshTactics(root, "dev", { async eval() { assert.fail("交接前不按手选规则评估旧建议"); } });
  tactics.record(pending, { ...first, decision: "adopt" }, now);
  now = start + 140_500;
  const decide = (generation: number) => tactics.decide(members(now), now, { epoch: "e", generation });
  assert.equal(decide(3).policy, "fixed");
  assert.equal(tactics.current(now)[0].preview, null);
  tactics.record(pending, { ...first, decision: "adopt" }, now + 1);
  assert.equal(tactics.current(now + 1)[0].preview, null);

  const refresh = async (seconds: number) => {
    now = start + seconds * 1000;
    await refreshTactics(root, "dev", { async eval(_env, _script, keys) {
      const id = keys[0] === "telemetry:A:samples" ? 1 : 2;
      const rows = Array.from({ length: seconds + 1 }, (_, i) => {
        const generation = i < 73 ? 1 : i < 144 ? 2 : i < 208 ? 3 : 4;
        const platform = generation % 2 === 0;
        return [`${start + i * 1000}-0`, JSON.stringify({
          schema: 1, run: `${String(id).repeat(32)}:1`, seq: i + 1, ts_ms: start + i * 1000, elapsed_ms: i * 1000,
          wall_precision_ms: 1000, character_id: id, map_id: 42, scene_generation: id, party_id: 3, party_generation: 1,
          roster: "t1-abcd1234", level: 42, job: 100, equipment: "eq", skill_profile: "skill", phase: "fight",
          mode: "coordinated", scope: `e:${generation}`, policy: platform ? "experience" : "fixed",
          zone: platform ? `${id}:0:100` : undefined, participant_count: 2, positioning: false, terrain_version: terrain,
          platform: generation < 3 ? 3 - id : id, platforms: [[1, 0, 100, 0, 2], [2, 0, 100, 50, 2]], edges: [],
          exp: i < 144 ? i * 10 : 1440 + (i - 144) + Math.max(0, i - 208),
        }), "1"];
      });
      return ["", `${now}-0`, rows.length, ...rows];
    } });
    return readTactics(root, "dev", now)[0].preview!;
  };
  now = start + 207_000;
  decide(4);
  const baseline = await refresh(207);
  assert.deepEqual(baseline.reports.map(r => r.coveredMs), [0, 62000, 0]);
  assert.equal(baseline.decision, "trial", baseline.reason);
  assert.equal(decide(4).policy, "experience");
  assert.equal(tactics.current(now)[0].plan.trial, true);
  now = start + 273_000;
  // Keep the current plan eligible for the reader without expiring its preview.
  tactics.record(tactics.current(now, "3:42")[0], { ...baseline, decision: "hold" }, now - 1);
  decide(5);
  const trial = await refresh(273);
  assert.deepEqual(trial.reports.map(r => r.coveredMs), [0, 62000, 64000]);
  assert.equal(trial.decision, "adopt", trial.reason);
  assert.equal(decide(5).policy, "experience");
  assert.equal(tactics.current(now)[0].plan.trial, false);
  assert.ok(!("window" in readTactics(root, "dev", now)[0].plan));
  tactics.finish(now);
  tactics.finish(now + 500);
  now = start + 274_000;
  assert.equal(tactics.decide(members(now), now, { epoch: "new", generation: 1 }).policy, "fixed");
  const reconnected = await refresh(276);
  assert.deepEqual(reconnected.reports.map(r => r.coveredMs), [0, 0, 0]);
});

test("自动从等宽试行、采纳后不重复交接，持续新候选才能再分工，成本过高恢复原平台", t => {
  const { tactics, now, team, tick, first, second, trial } = autoFixture(t);
  const adopted = tick(132, { ...first, decision: "adopt" });
  assert.equal(adopted.trial, false);
  assert.equal(adopted.since, trial.since);
  for (let i = 134; i < 300; i += 2) assert.equal(tick(i, second).since, trial.since);
  const lower = { ...second, auto: { ...second.auto!, declined: true } };
  for (let i = 300; i < 310; i += 2) assert.equal(tick(i, lower).since, trial.since);
  const next = tick(310, lower);
  assert.equal(next.trial, true);
  assert.equal(next.auto?.baseline?.policy, "experience");
  assert.notDeepEqual(next.platforms, trial.platforms);
  assert.equal(tactics.current(now + 310000)[0].preview, null);
  const restored = tick(372, { ...second, decision: "rollback", reason: "换台代价过高" });
  assert.deepEqual(restored.platforms, trial.platforms);
  assert.match(restored.reason, /换台代价过高/);
  for (let i = 374; i <= 436; i += 2) {
    const warming = tick(i, { ...first, decision: "hold", auto: undefined });
    assert.equal(warming.since, restored.since);
  }
  const stable = tick(438, { ...first, decision: "adopt", reason: "保持现有分工" });
  assert.equal(stable.reason, "保持现有分工");
  assert.equal(stable.rollback, undefined);
  for (let i = 440; i <= 490; i += 2) assert.equal(tick(i, second).since, restored.since);
  assert.ok(tactics.accept({ ...team, policy: "fixed" }, now + 490000));
  assert.equal(tick(492, first).policy, "fixed");
});

test("自动试行超时、明确风险或执行失败不重试；缓存或地形失效撤约，重新累积证据才恢复", t => {
  for (const mode of ["timeout", "expired", "terrain", "failed", "unsafe"]) {
    const { tactics, team, now, tick, first } = autoFixture(t);
    const at = now + 76000;
    if (mode === "timeout") {
      assert.equal(tick(190, { ...first, decision: "hold" }).policy, "fixed");
    } else if (mode === "unsafe") {
      assert.equal(tick(76, { ...first, auto: { ...first.auto!, unsafe: true } }).policy, "fixed");
    } else {
      const members = party(at);
      if (mode === "terrain") delete members["dev/A"].terrain_version;
      if (mode === "failed") tactics.failed(team.partyRef, "band_unreachable", at);
      assert.equal(tactics.decide(members, at).policy, "fixed");
    }
    if (mode === "expired" || mode === "terrain") {
      for (let i = 78; i < 146; i += 2) assert.equal(tick(i, first).policy, "fixed");
      assert.equal(tick(146, first).trial, true);
    } else {
      for (let i = 250; i <= 270; i += 2) assert.equal(tick(i, first).policy, "fixed");
    }
  }
});

test("局部候选曾经失败不阻断重探，短暂回暖会重新计算持续下降时间", t => {
  const { tick, first, second } = autoFixture(t);
  const firstAdopted = tick(132, { ...first, decision: "adopt" });
  const lower = { ...second, auto: { ...second.auto!, declined: true } };
  for (let s = 134; s <= 144; s += 2) tick(s, lower);
  const restored = tick(210, { ...second, decision: "rollback" });
  assert.deepEqual(restored.auto?.adopted, firstAdopted.auto?.adopted);
  for (let s = 270; s < 328; s += 2) assert.equal(tick(s, lower).since, restored.since);
  assert.equal(tick(328, { ...first, decision: "adopt" }).since, restored.since);
  for (let s = 330; s < 390; s += 2) assert.equal(tick(s, lower).since, restored.since);
  assert.equal(tick(390, lower).policy, "fixed");
});

test("自动试行时手选自由行动优先，迟到证据不恢复分工；同轮重连仅恢复偏好，新任务重新等宽起步", t => {
  const { tactics, team, now, first } = autoFixture(t);
  const at = now + 70000;
  const [prior] = tactics.current(at);
  assert.ok(tactics.accept({ ...team, policy: "free" }, at));
  tactics.record(prior, { ...first, decision: "adopt" }, at + 500);
  assert.equal(tactics.decide(party(at + 500), at + 500).policy, "free");
  tactics.finish(at + 500);
  tactics.finish(at + 1000);
  const restored = tactics.decide(party(at + 1500), at + 1500);
  assert.equal(restored.policy, "free");
  assert.notEqual(restored.partyRef, prior.partyRef);
  assert.ok(tactics.accept({ ...restored, policy: "auto" }, at + 1500));
  assert.equal(tactics.decide(party(at + 1600), at + 1600).policy, "fixed");
  const members = party(at + 2000);
  members["dev/A"].identity.goal_id = "home:g2";
  assert.equal(tactics.decide(members, at + 2000).policy, "fixed");
  const [fresh] = tactics.current(at + 2000);
  assert.equal(fresh.policy, "auto");
  assert.equal(fresh.version, 0);
  assert.equal(fresh.preview, null);
});

test("不利试行回放：等宽 78 秒 +249，平台 68 秒 +75，回退后多次换格也不重复试行", t => {
  const { tactics, now } = fixture(t);
  // Reproduce the measured totals and waits with synthetic, anonymized timelines.
  const tick = (s: number, cell: number, lower = false) => {
    const at = now + s * 1000;
    const [team] = tactics.current(at, "3:42");
    const { policy, since, auto, platforms, trial } = team.plan;
    const span = Math.min(120, (at - since) / 1000);
    const members = ["A", "B"].map((name, i): Member => {
      const platform = i ? 2 : 1 + cell * 2;
      const total = (trial ? [36, 39] : lower ? [63, 62] : [129, 120])[i];
      return { name, characterId: i + 1, samples: Array.from({ length: span + 1 }, (_, j) => ({
        schema: 1, run: `${String(i + 1).repeat(32)}:1`, seq: s - span + j + 1,
        ts_ms: at - (span - j) * 1000, elapsed_ms: (s - span + j) * 1000,
        character_id: i + 1, map_id: 42, scene_generation: 1, party_id: 3, party_generation: 1, roster: "t1-abcd1234",
        level: 42, job: 100, equipment: "eq", skill_profile: "skill", phase: trial && j < 46 + i ? "wait" : "fight",
        mode: "coordinated", scope: `e:${since}`, policy, participant_count: 2, positioning: false,
        terrain_version: terrain, platform, zone: platforms?.[`dev/${name}`].platforms,
        hp: 500, hp_margin: 300, exp: Math.floor(j * total / (trial ? 68 : 78)), platforms: [[platform, 0, 100, 0, 2]], edges: [],
        heat: j !== span ? undefined : { from_ms: (s - span) * 1000, to_ms: s * 1000,
          other_players: "seen", party_relation: "teammate", exp_sharing: "unknown",
          cells: [[platform, 0, 101, 30000, trial ? 15 : 60, 30000, 5, 30000, 30000,
            s * 1000, s * 1000, s * 1000, 30000, 30000]] },
      })) };
    });
    const preview = previewHunt(members, at, policy, since, !!trial, {
      profile: auto?.profile, baseline: auto?.baseline, adopted: auto?.adopted,
      platforms: platforms && { A: platforms["dev/A"], B: platforms["dev/B"] },
    });
    if (trial) {
      const report = preview.reports.find(r => r.policy === "experience")!;
      assert.equal(report.exp, 75);
      assert.deepEqual(report.members.map(m => m.waitMs), [46000, 47000]);
      assert.equal(preview.decision, "rollback", preview.reason);
    } else {
      assert.equal(preview.decision, "trial", preview.reason);
      assert.equal(!!preview.auto?.declined, lower);
    }
    tactics.record(team, preview, at);
    tactics.decide(party(at), at);
    return tactics.current(at)[0].plan;
  };
  for (let s = 68; s < 78; s += 2) assert.equal(tick(s, 0).policy, "fixed");
  assert.equal(tick(78, 0).trial, true);
  const restored = tick(146, 0);
  assert.equal(restored.policy, "fixed");
  assert.equal(restored.auto?.adopted?.exp, 249);
  for (let s = 206; s < 506; s += 2) {
    const plan = tick(s, Math.floor((s - 206) / 50) + 1);
    assert.equal(plan.since, restored.since);
    assert.equal(plan.policy, "fixed");
  }
  for (let s = 506; s < 566; s += 2) assert.equal(tick(s, 7, s !== 564).policy, "fixed");
  for (let s = 566; s < 626; s += 2) assert.equal(tick(s, 7, true).policy, "fixed");
  const next = tick(626, 7, true);
  assert.equal(next.trial, true);
  assert.equal(next.auto?.baseline?.exp, Math.floor(63 * 120 / 78) + Math.floor(62 * 120 / 78));
});
