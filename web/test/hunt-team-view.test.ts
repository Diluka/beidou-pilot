import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { appendFileSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
import { NextRequest } from "next/server.js";
import { GET } from "../app/api/fleet/[environment]/hunts/route.ts";
import { login, sessionCookie } from "../lib/auth.ts";
import type { HuntSample } from "../lib/hunt-analysis.ts";
import { readHuntTeamView } from "../lib/hunt-team-view.ts";

const base = 1_800_000_000_000;
const run = "a".repeat(32) + ":1";
function rows(character: number, start: number, duration: number, fields: Partial<HuntSample> = {}) {
  return Array.from({ length: duration + 1 }, (_, i) => {
    const time = base + (start + i) * 1000;
    return JSON.stringify({ schema: 1, run, seq: i + 1, ts_ms: time, elapsed_ms: i * 1000,
      character_id: character, scene_generation: character, map_id: 10, phase: "fight", level: 40, exp: i * 10,
      mode: "party", party_id: 77, party_members: [1, 2], combat_task: "private_marker",
      combat: { at_ms: time, last_seq: i, after_seq: Math.max(0, i - 1),
        events: i ? [[i, time - 10, 0, 100 * character, 1, 0, 1, 0]] : [] }, ...fields }) + "\n";
  }).join("");
}

function fixture(t: TestContext) {
  const root = mkdtempSync(join(tmpdir(), "hunt-team-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  function log(role: string, content: string) {
    const dir = join(root, "private/workbenches", role);
    mkdirSync(join(dir, "bot"), { recursive: true });
    writeFileSync(join(dir, "config.yml"), "");
    const file = join(dir, "bot/hunt.jsonl");
    writeFileSync(file, content);
    return file;
  }
  function read(selection: Parameters<typeof readHuntTeamView>[2] = {}) {
    return readHuntTeamView(root, "dev", selection, base + 10_000);
  }
  return { root, log, read };
}

test("长轮与队友两轮分别求交，整轮含独自狩猎时间；新增尾部后锁定历史不变", async t => {
  const { log, read } = fixture(t);
  log("dev/A", rows(1, 0, 10));
  const file = log("dev/B", rows(2, 1, 3) + rows(2, 5, 0, { seq: 5, end_reason: "stopped" }) +
    rows(2, 6, 2, { run: run + "2" }));
  const latest = await read({ role: "dev/A" });
  assert.ok(latest);
  assert.equal(latest.teams.length, 1);
  assert.deepEqual(latest.rounds.map(r => [r.startMs - base, r.lastMs - base, r.status]),
    [[6000, 8000, "recent"], [1000, 4000, "ended"]]);
  assert.equal(latest.summary?.damage, 600);
  assert.equal(latest.summary?.coveredMs, 2000);
  assert.equal(latest.members[0].full?.combat?.damage, 1000);
  assert.deepEqual(latest.summary?.members.map(m => m.share), [1 / 3, 2 / 3]);
  const locked = { team: latest.team, round: latest.rounds[1].id };
  const history = await read(locked);
  assert.equal(history?.summary?.damage, 900);
  assert.equal(history?.members[1].full?.endReason, "stopped");
  assert.equal(history?.summary?.members[1].report?.endReason, "stopped");
  appendFileSync(file, rows(2, 9, 0, { run: run + "2", seq: 4, elapsed_ms: 3000,
    combat: { at_ms: base + 9000, after_seq: 2, last_seq: 3, events: [[3, base + 8900, 0, 200, 1, 0, 1, 0]] } }));
  assert.deepEqual((await read(locked))?.summary, history?.summary);
  assert.equal((await read({ team: latest.team }))?.summary?.damage, 900);
  assert.equal((await read())?.round, latest.round);
});

test("出手窗口重建只扣除丢失区间，保持同一队伍时段及前后已知伤害", async t => {
  const { log, read } = fixture(t);
  log("dev/A", rows(1, 0, 1) + rows(1, 2, 0, { seq: 3, elapsed_ms: 2000,
    combat: { at_ms: base + 2000, after_seq: 2, last_seq: 2, events: [] } }) + rows(1, 3, 0, {
    seq: 4, elapsed_ms: 3000, combat: { at_ms: base + 3000, after_seq: 2, last_seq: 3,
      events: [[3, base + 2900, 0, 100, 1, 0, 1, 0]] },
  }));
  log("dev/B", rows(2, 0, 3));
  const view = await read();
  assert.equal(view?.rounds.length, 1);
  assert.equal(view?.summary?.coveredMs, 2000);
  assert.equal(view?.summary?.damage, 600);
  assert.deepEqual(view?.summary?.members.map(m => m.report?.combat?.attempts), [2, 2]);
});

test("同队同地图但频道不同，分别展示，不能分配全队伤害占比", async t => {
  const { log, read } = fixture(t);
  log("dev/A", rows(1, 0, 5, { channel: 1, map_name: "练级场" }));
  log("dev/B", rows(2, 0, 5, { channel: 2 }));
  const view = await read({ role: "dev/A" });
  assert.equal(view?.rounds.length, 2);
  assert.equal(view?.rounds.find(r => r.id === view.round)?.mapName, "练级场");
  assert.equal(view?.summary?.observed, 1);
  assert.equal(view?.summary?.members[0].share, null);
});

test("换名册、同队异图和断流不混合；缺样与真实零值分开，旧轮仍可回看", async t => {
  const { log, read } = fixture(t);
  log("dev/A", rows(1, 0, 4) + rows(1, 6, 2, { run: run + "2", party_members: [1, 3] }));
  log("dev/B", rows(2, 0, 4, { map_id: 11 }));
  log("dev/C", rows(3, 6, 2, { party_members: [1, 3] }));
  const view = await read({ role: "dev/A" });
  assert.equal(view?.teams.length, 2);
  assert.equal(view?.summary?.complete, true);
  assert.deepEqual(view?.members.map(m => m.role), ["dev/A", "dev/C"]);
  const other = await read({ role: "dev/B" });
  assert.equal(other?.rounds.length, 2);
  assert.equal(other?.members[1].full?.mapId, 11);
  assert.equal(other?.expected, 2);
  assert.equal(other?.summary?.observed, 1);
  assert.equal(other?.summary?.complete, false);
  assert.deepEqual(other?.summary?.members.map(m => m.share), [null, null]);
  assert.equal(other?.members.filter(m => m.full).length, 1);
  assert.equal(await read({ team: other?.team, round: view?.round }), null);
  log("dev/D", rows(4, 0, 2, { mode: "solo", party_id: undefined, party_members: undefined }) +
    rows(4, 7, 0, { mode: "solo", party_id: undefined, party_members: undefined, seq: 4, elapsed_ms: 7000, gap: true }));
  const solo = await read({ role: "dev/D" });
  assert.equal(solo?.expected, 1);
  assert.equal(solo?.rounds.length, 2);
  assert.equal(solo?.summary?.damage, null);
  assert.equal((await read({ team: solo?.team, round: solo?.rounds[1].id }))?.summary?.damage, 800);
});

test("同队号缺名册也不拼队；旧样本只显示个人原指标；无日志工作台可独立定位", async t => {
  const { log, read } = fixture(t);
  log("dev/A", rows(1, 0, 3, { party_members: undefined, combat: undefined }));
  log("dev/B", rows(2, 0, 3, { party_members: undefined }));
  log("dev/empty", "");
  const old = await read({ role: "dev/A" });
  assert.equal(old?.teams.length, 3);
  assert.equal(old?.members.length, 1);
  assert.equal(old?.members[0].full?.exp.value, 30);
  assert.equal(old?.summary?.damage, null);
  const unknown = await read({ role: "dev/B" });
  assert.equal(unknown?.expected, null);
  assert.equal(unknown?.summary?.members[0].share, null);
  const empty = await read({ role: "dev/empty" });
  assert.equal(empty?.round, null);
  assert.equal(empty?.summary, null);
  assert.ok(empty?.members[0].issue);
});

test("近期客户端身份只用于定位缺样队友，不把该工作台之前的单人轮带入比较", async t => {
  const { root, log, read } = fixture(t);
  log("dev/A", rows(1, 8, 2));
  log("dev/B", rows(2, 0, 3, { mode: "solo", party_id: undefined, party_members: undefined }));
  const runtime = join(root, "private/workbenches/dev/B/runtime/default");
  const bridge = join(runtime, "test/runtime/bridge");
  mkdirSync(bridge, { recursive: true });
  writeFileSync(join(runtime, "host.json"), JSON.stringify({ run_id: "test", character_id: 2 }));
  writeFileSync(join(bridge, "state.json"), JSON.stringify({ run_id: "test", ready: true, observed_at_ms: base + 9900,
    character: { id: 2, party: { status: "joined", id: 77, generation: 1, leader_id: 1, member_ids: [1, 2] } } }));
  const current = await read({ role: "dev/B" });
  assert.deepEqual(current?.members.map(m => [m.role, m.full?.characterId]), [["dev/A", 1], ["dev/B", undefined]]);
  assert.equal(current?.summary?.damage, 200);
  assert.equal(current?.summary?.complete, false);
  assert.equal(current?.members[1].role, (await read({ team: current?.team, round: current?.round }))?.members[1].role);
});

test("旧轮缺样也按当前工作台身份识别机器人字符", async t => {
  const { root, log, read } = fixture(t);
  log("dev/A", rows(1, 0, 3));
  log("dev/B", rows(2, 0, 3, { mode: "solo", party_id: undefined, party_members: undefined }));
  const runtime = join(root, "private/workbenches/dev/B/runtime/default");
  const bridge = join(runtime, "test/runtime/bridge");
  mkdirSync(bridge, { recursive: true });
  writeFileSync(join(runtime, "host.json"), JSON.stringify({ run_id: "test", character_id: 2 }));
  writeFileSync(join(bridge, "state.json"), JSON.stringify({ run_id: "test", ready: true, observed_at_ms: base + 9900,
    character: { id: 2, party: { status: "joined", id: 77, generation: 1, leader_id: 1, member_ids: [1, 2] } } }));
  const view = await read({ role: "dev/A" });
  assert.equal(view?.rounds[0].status, "stale");
  assert.deepEqual(view?.members.map(m => m.role), ["dev/A", "character:2"]);
  assert.equal(view?.members[1].full, null);
  assert.deepEqual(view?.nonBots, []);
  assert.equal(view?.expected, 2);
  assert.equal(view?.summary?.complete, false);
});

test("成员缺项时叠加仅统计有效观测，实测零与全员未知分开", async t => {
  const { log, read } = fixture(t);
  log("dev/A", rows(1, 0, 4, { mesos: 100 }));
  log("dev/B", rows(2, 0, 4));
  const view = await read({ role: "dev/A" });
  assert.deepEqual(view?.summary?.aggregate?.mesos, { value: 0, coveredMs: 4000, perMinute: null });
  assert.deepEqual(view?.summary?.aggregate?.hp, { value: null, coveredMs: 0, perMinute: null });
  assert.equal(view?.summary?.aggregate?.exp.value, 80);
});

test("成员趋势任一时刻未知时叠加在对应时刻断开", async t => {
  const { log, read } = fixture(t);
  function frames(character: number, values: [number, number][]) {
    return values.map(([time, exp], i) => {
      const at = base + time * 1000;
      const seq = i + 1;
      return JSON.stringify({ schema: 1, run, seq, ts_ms: at, elapsed_ms: time * 1000,
        character_id: character, scene_generation: character, map_id: 10, phase: "fight", level: 40, exp,
        mode: "party", party_id: 77, party_members: [1, 2],
        combat: { at_ms: at, last_seq: seq - 1, after_seq: Math.max(0, seq - 2),
          events: seq > 1 ? [[seq - 1, at - 10, 0, 100 * character, 1, 0, 1, 0]] : [] } }) + "\n";
    }).join("");
  }
  log("dev/A", frames(1, [[0, 0], [2, 20], [4, 40]]));
  log("dev/B", frames(2, [[0, 10], [1, 0], [2, 10], [3, 20], [4, 30]]));
  const view = await read({ role: "dev/A" });
  assert.deepEqual(view?.summary?.aggregate?.trend.map(({ elapsedMs, exp }) => [elapsedMs / 1000, exp]),
    [[0, 0], [1, null], [2, 30], [3, 50], [4, 70]]);
});

test("同一工作台换人不复用缺样成员身份；切段不能让攻击序号重放", async t => {
  const { log, read } = fixture(t);
  log("dev/A", rows(1, 0, 3) + rows(2, 4, 3, { run: run + "2" }));
  const latest = await read({ role: "dev/A" });
  assert.deepEqual(latest?.members.map(m => m.role), ["character:1", "dev/A"]);
  const old = await read({ team: latest?.team, round: latest?.rounds[1].id });
  assert.deepEqual(old?.members.map(m => m.role), ["dev/A", "character:2"]);
  log("dev/A", rows(1, 0, 1) + rows(1, 2, 0, { seq: 3, elapsed_ms: 2000 }) + rows(1, 3, 0, {
    seq: 4, elapsed_ms: 3000, combat: { at_ms: base + 3000, after_seq: 0, last_seq: 1,
      events: [[1, base + 2900, 0, 100, 1, 0, 1, 0]] },
  }));
  const replay = await read({ role: "dev/A" });
  assert.equal(replay?.summary?.damage, null);
  assert.equal(replay?.members[0].full?.combat?.damage, 100);
});

test("名册中的非机器人队员不参与覆盖、占比与叠加", async t => {
  const { log, read } = fixture(t);
  log("dev/A", rows(1, 0, 10, { party_members: [1, 2, 3] }));
  log("dev/B", rows(2, 0, 10, { party_members: [1, 2, 3] }));
  const view = await read({ role: "dev/A" });
  assert.deepEqual(view?.nonBots, ["角色 #3"]);
  assert.deepEqual(view?.members.map(m => m.role), ["dev/A", "dev/B"]);
  assert.deepEqual(view?.teams[0].roles, ["dev/A", "dev/B"]);
  assert.match(view?.teams[0].label ?? "", /队伍 #77 · .*、角色 #3/);
  assert.equal(view?.expected, 2);
  assert.equal(view?.summary?.complete, true);
  assert.equal(view?.summary?.damage, 3000);
  assert.deepEqual(view?.summary?.members.map(m => m.share), [1 / 3, 2 / 3]);
  const aggregate = view?.summary?.aggregate;
  assert.equal(aggregate?.combat.damage, 3000);
  assert.equal(aggregate?.combat.attempts, 20);
  assert.equal(aggregate?.combat.dps, 300);
  assert.equal(aggregate?.combat.skills[0].skillId, 0);
  assert.equal(aggregate?.combat.skills[0].attempts, 20);
  assert.equal(aggregate?.exp.value, 200);
  assert.equal(aggregate?.exp.perMinute, null);
  assert.equal(aggregate?.phases.fight, 20_000);
  assert.equal(aggregate?.modes.party.durationMs, 20_000);
  assert.equal(aggregate?.modes.party.exp.value, 200);
  assert.equal(aggregate?.modes.party.exp.coveredMs, 20000);
  assert.equal(aggregate?.samples, 22);
  assert.deepEqual(aggregate?.trend, [[0, 0], [1000, 20], [2000, 40], [3000, 60], [4000, 80],
    [5000, 100], [6000, 120], [7000, 140], [8000, 160], [9000, 180], [10000, 200]]
    .map(([elapsedMs, exp]) => ({ elapsedMs, exp })));
});

test("其他工作台历史中的机器人字符缺样仍计入覆盖，不当作非机器人", async t => {
  const { log, read } = fixture(t);
  log("dev/A", rows(1, 0, 4, { party_members: [1, 2, 3] }));
  log("dev/B", rows(2, 0, 4, { party_members: [1, 2, 3] }));
  log("dev/C", rows(3, 0, 2, { mode: "solo", party_id: undefined, party_members: undefined }));
  const view = await read({ role: "dev/A" });
  assert.deepEqual(view?.nonBots, []);
  assert.deepEqual(view?.members.map(m => m.role), ["dev/A", "dev/B", "character:3"]);
  assert.equal(view?.expected, 3);
  assert.equal(view?.summary?.complete, false);
  assert.deepEqual(view?.summary?.members.map(m => m.share), [null, null, null]);
});

function api(t: TestContext, root: string) {
  const env = process.env;
  process.env = { ...env, BEIDOU_REPOSITORY_ROOT: root, BEIDOU_WEB_TOKEN: randomUUID() };
  delete process.env.BEIDOU_WEB_TOKEN_FILE;
  delete process.env.BEIDOU_WEB_SESSION_FILE;
  t.after(() => { process.env = env; });
  const session = login(process.env.BEIDOU_WEB_TOKEN);
  return function get(environment: string, query = "", cookie = session) {
    const request = new NextRequest(`https://console.example/api/fleet/${environment}/hunts${query}`, {
      headers: { cookie: `${sessionCookie}=${cookie}` },
    });
    return GET(request, { params: Promise.resolve({ environment }) });
  };
}

test("GET 先校验登录，拒绝错区、重复参数和过期锁定；不读其他分区、目录链接或原始身份", async t => {
  const { root, log } = fixture(t);
  const get = api(t, root);
  assert.equal((await get("other", "", "")).status, 401);
  assert.equal((await get("other")).status, 400);
  assert.deepEqual((await (await get("dev")).json()).teams, []);
  log("dev/A", rows(1, 0, 3));
  log("dev/B", rows(2, 0, 3, { map_id: 11 }));
  log("live/B", rows(2, 0, 3));
  symlinkSync(join(root, "private/workbenches/live/B"), join(root, "private/workbenches/dev/link"));
  for (const query of ["?role=live/B", "?role=dev/A&role=dev/A", "?team=a&team=b", "?round=bad"]) {
    assert.equal((await get("dev", query)).status, 400);
  }
  assert.equal((await get("dev", "?role=dev/link")).status, 404);
  const response = await get("dev", "?role=dev/A");
  assert.equal(response.status, 200);
  assert.match(response.headers.get("cache-control") ?? "", /no-store/);
  const body = await response.text();
  assert.doesNotMatch(body, /live\/|dev\/link|private_marker|aaaaaaaaaa|after_seq|party_members|combat_task|private\//);
  const data = JSON.parse(body);
  assert.equal(data.summary.damage, 300);
  assert.equal(data.members[1].full, null);
  assert.equal(data.summary.aggregate.combat.damage, 300);
  assert.deepEqual(data.nonBots, []);
  assert.equal(data.timeline, undefined);
  for (const query of ["scope=bad", "from=1&to=2", "scope=session&scope=session", "scope=session&minutes=1",
    "scope=session&compare=next", "scope=session&from=1", "scope=session&to=1", "scope=session&from=0.5&to=1",
    "scope=session&from=1&to=1", "scope=session&from=1&to=2&minutes=5", "scope=session&from=1&from=2&to=3"]) {
    assert.equal((await get("dev", `?role=dev/A&${query}`)).status, 400, query);
  }
  const sessionQuery = `?scope=session&team=${data.team}&round=${data.round}&compare=before`;
  assert.equal((await get("dev", sessionQuery, "")).status, 401);
  assert.equal((await get("dev", `${sessionQuery}&from=${base - 1}&to=${base + 1}`)).status, 404);
  const selected = await get("dev", `${sessionQuery}&from=${base + 1000}&to=${base + 2000}`);
  const text = await selected.text();
  assert.doesNotMatch(text, /live\/|dev\/link|private_marker|aaaaaaaaaa|after_seq|party_members|combat_task|private\//);
  const report = JSON.parse(text);
  assert.equal(report.summary.damage, 100);
  assert.equal(report.timeline.baseline.damage, 100);
  assert.equal(report.timeline.startMs, base);
  assert.equal(report.round, data.round);
  assert.equal((await get("dev", `?team=${data.team}&round=expired`)).status, 404);
  assert.equal((await get("live", `?team=${data.team}`)).status, 404);
});

test("整场 GET：单点和旧版无战斗样本不缩短队友覆盖，仍能定位个人原轮", async t => {
  const { root, log } = fixture(t);
  const get = api(t, root);
  log("dev/A", rows(1, 0, 60, { potions: 10 }));
  for (const content of [rows(2, 30, 0), rows(2, 30, 5, { combat: undefined })]) {
    log("dev/B", content);
    const response = await get("dev", "?role=dev/B&scope=session");
    assert.equal(response.status, 200);
    const view = await response.json();
    assert.equal(view.rounds.length, 1);
    assert.deepEqual(view.timeline.selection, { startMs: base, lastMs: base + 60000 });
    assert.equal(view.summary.coveredMs, 60000);
    assert.equal(view.summary.damage, 6000);
    assert.equal(view.summary.expPerMinute, 600);
    assert.equal(view.summary.aggregate.potions.perMinute, 0);
    assert.equal(view.summary.observed, 1);
    assert.equal(view.summary.complete, false);
    assert.equal(view.summary.members[0].share, null);
    assert.equal(view.summary.members[1].report, null);
    assert.equal(view.members[1].full.characterId, 2);
  }
  log("dev/B", rows(2, 500, 5, { combat: undefined }));
  const old = await (await get("dev", "?role=dev/B&scope=session")).json();
  assert.equal(old.rounds.length, 2);
  assert.equal(old.members[1].full.exp.value, 50);
  assert.equal(old.summary.damage, null);
});

test("整场累计长轮与多短轮的公共窗口；片段锚点保留整场范围和个人原轮", async t => {
  const { log, read } = fixture(t);
  log("dev/A", rows(1, 0, 100));
  log("dev/B", rows(2, 1, 30) + rows(2, 60, 35, { run: run + "2" }));
  const view = await read({ role: "dev/A", scope: "session" });
  assert.ok(view?.timeline && view.summary);
  assert.equal(view.timeline.segments.length, 2);
  assert.deepEqual(view.timeline.selection, { startMs: base + 1000, lastMs: base + 95000 });
  assert.equal(view.timeline.bins, undefined);
  assert.equal(view.summary.coveredMs, 65000);
  assert.equal(view.summary.damage, 19500);
  assert.equal(view.summary.dps, 300);
  assert.equal(view.summary.aggregate?.exp.value, 1300);
  assert.equal(view.summary.expPerMinute, 1200);
  assert.deepEqual(view.summary.members.map(m => m.share), [1 / 3, 2 / 3]);
  assert.ok(view.timeline.overview.some(b => b.dps === null && b.expPerMinute === null));
  const first = view.rounds[1];
  const selected = await read({ team: view.team, round: first.id, scope: "session", from: first.startMs, to: first.lastMs });
  assert.equal(selected?.timeline?.lastMs, view.timeline.lastMs);
  assert.equal(selected?.timeline?.bins?.[0].expPerMinute, 1200);
  assert.equal(selected?.summary?.damage, 9000);
  assert.equal(selected?.members[0].full?.combat?.damage, 10000);
  assert.equal(selected?.members[1].full?.combat?.damage, 6000);
  assert.equal(selected?.summary?.expPerMinute, null);
  const gap = await read({ team: view.team, scope: "session", from: base + 32000, to: base + 59000 });
  assert.equal(gap?.summary?.damage, null);
  assert.equal(gap?.summary?.coveredMs, 0);
  log("dev/B", rows(2, 60, 35, { run: run + "2" }));
  assert.equal(await read({ team: view.team, round: first.id, scope: "session", from: first.startMs, to: first.lastMs }), null);
});

test("同图单人精确五分钟间隔可合并；更长间隔、换图、换队、换线截断，上一场只取相同身份", async t => {
  const { log, read } = fixture(t);
  const solo = { mode: "solo" as const, party_members: undefined, party_id: undefined, channel: 1 };
  for (const change of [{ map_id: 11 }, { channel: 2 }, { mode: "party" as const, party_id: 77, party_members: [1, 2] }]) {
    log("dev/A", rows(1, 0, 2, solo) + rows(1, 303, 4, { ...solo, run: run + "2" }) +
      rows(1, 310, 2, { ...solo, ...change, run: run + "3" }) + rows(1, 320, 3, { ...solo, run: run + "4" }) +
      rows(1, 623, 2, { ...solo, run: run + "5" }));
    const current = await read({ role: "dev/A", scope: "session", compare: "previous" });
    assert.equal(current?.timeline?.segments.length, 2);
    assert.equal(current?.summary?.damage, 500);
    assert.equal(current?.timeline?.baseline?.damage, 400);
    assert.equal(current?.timeline?.baseline?.startMs, base + 303000);
    const recent = await read({ role: "dev/A", scope: "session", minutes: 5, compare: "before" });
    assert.equal(recent?.timeline?.selection.startMs, base + 325000);
    assert.equal(recent?.summary?.damage, 200);
    assert.equal(recent?.timeline?.baseline, null);
  }
});
