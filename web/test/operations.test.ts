import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
import { setTimeout } from "node:timers/promises";
import { startJob } from "../lib/jobs.ts";
import { cancelOperation, getOperation, listOperations, parseOperationRole, readOperation, submitOperation } from "../lib/operations.ts";

function fixture(t: TestContext, name: string) {
  const root = mkdtempSync(join(tmpdir(), "beidou-ops-"));
  const previous = process.env;
  process.env = { ...previous, BEIDOU_REPOSITORY_ROOT: root };
  delete process.env.BEIDOU_WEB_SESSION_FILE;
  t.after(() => {
    process.env = previous;
    rmSync(root, { recursive: true, force: true });
  });
  mkdirSync(join(root, "workbenches"));
  const bot = join(root, "private/workbenches/dev", name, "bot");
  mkdirSync(join(bot, "queue/done"), { recursive: true });
  mkdirSync(join(bot, "queue/rejected"), { recursive: true });
  writeFileSync(join(bot, "state.json"), JSON.stringify({ mode: "agent", session_id: "session", ts_ms: Date.now(), coordination: { character_id: 2 } }));
  writeFileSync(join(bot, "targets.json"), JSON.stringify({ map_id: 1, character_id: 2, platforms: [] }));
  writeFileSync(join(root, "workbenches/workbench"), `#!/usr/bin/env node
const fs = require('node:fs');
const [, , role, kind, action, option, target] = process.argv;
const request_id = 'e'.repeat(32);
const handoff = fs.existsSync('handoff');
const gap = fs.existsSync('gap');
const session = 'f'.repeat(32);
const emit = data => console.log(JSON.stringify({ok:true, command:kind, data}));
if (kind === 'status') {
  if (fs.existsSync('scene-loading')) process.exit(2);
  const send = () => emit({running:true, stage:gap?'STARTING':'IN_GAME', run_id:fs.existsSync('new-run')?'other':'first',
    instance_id:gap && !fs.existsSync('mismatch')?undefined:'native', character:{id:2,hp:10,credential:'private-value'}, native_values_valid:!gap, map_id:gap?null:1});
  if (!fs.existsSync('wait')) send();
  else { fs.writeFileSync('checking',''); const loop=setInterval(()=>{
    if (fs.existsSync('resume')) {clearInterval(loop);send();}
  },10); setTimeout(()=>process.exit(1),4000).unref(); }
} else if (kind === 'script' && action === 'status') {
  if (handoff) emit({instance_id:fs.existsSync('mismatch')?'other':'native',run_id:'first',ready:!gap,
    command_session_id:fs.existsSync('unbound')?null:session, character_id:fs.existsSync('changed')?3:2,
    scene_generation:5,map_id:gap?null:1,scripts:[{id:session,status:'completed',control_released:true,
      module_root:'/opt/beidou-pilot/bot',modules:[{name:'lib.agent.manager'}]}, {id:'potion',status:'running'}]});
  else emit({instance_id:'native', run_id:fs.existsSync('new-run')?'other':'first',
    scripts:[{id:'session',status:'running',control_released:false,module_root:'/opt/beidou-pilot/bot',modules:[{name:fs.existsSync('status-reason')?'unknown.module':'lib.agent.manager'}]}]});
} else if (kind === 'snapshot') emit({stage:'IN_GAME',running:true,character:{id:2},raw:'private-value',login:'private-value'});
else {
  fs.appendFileSync('commands',JSON.stringify(process.argv.slice(2))+'\\n');
  if (handoff) emit({status:'queued',message:'已排队',request_id:action==='idle'?'b'.repeat(32):request_id,
    target_request_id:action==='idle'?target:undefined});
  else if (action === 'hunt') emit({status:'accepted',message:'已受理', request_id});
  else if (action === 'idle') emit({status:'idle',message:'待命',target_request_id:target});
  else process.exit(2);
}
`, { mode: 0o700 });
  return { role: parseOperationRole(`dev/${name}`), root };
}

async function finish(id: string) {
  for (let i = 0; i < 200; i++) {
    const { job } = getOperation(id);
    if (job.finishedAt) return job;
    await setTimeout(15);
  }
  return assert.fail("作业未完成");
}

test("不同入口读同一作业，定向停止只传被取消的原始请求号", async t => {
  const { root, role } = fixture(t, "hunt-target");
  const { job } = await submitOperation(role, { action: "hunt" }, "agent");
  assert.equal((await finish(job.id)).canCancel, true);
  const { job: stop } = await cancelOperation(job.id, "web");
  assert.equal((await finish(stop.id)).status, "succeeded");
  assert.equal(getOperation(job.id).job.status, "cancelled");
  const { jobs } = listOperations(role);
  assert.deepEqual(jobs.map(j => [j.action, j.source, j.targetJobId]), [["idle", "web", job.id], ["hunt", "agent", undefined]]);
  assert.equal("output" in jobs[0], false);
  await assert.rejects(cancelOperation(job.id, "agent"), { code: "not_cancellable" });
  assert.deepEqual(readFileSync(join(root, "commands"), "utf8").trim().split("\n").map(line => JSON.parse(line)),
    [[role.id, "quick", "hunt"], [role.id, "quick", "idle", "--if-request-id", "e".repeat(32)]]);
});

test("交接时主控不就绪仍可排队，定向取消排队不把原作业改成已停止", async t => {
  const { role, root } = fixture(t, "deferred");
  writeFileSync(join(root, "handoff"), "");
  const { status } = await readOperation(role);
  assert.equal(status?.bot.ready, false);
  assert.equal(status?.bot.canReceive, true);
  assert.equal(status?.targets, null);
  const { job } = await submitOperation(role, { action: "hunt" }, "agent");
  assert.partialDeepStrictEqual(await finish(job.id), { status: "deferred", canCancel: true, requestId: "e".repeat(32) });
  writeFileSync(join(root, "scene-loading"), "");
  const { job: stop } = await cancelOperation(job.id, "web");
  assert.partialDeepStrictEqual(await finish(stop.id), { status: "deferred", targetJobId: job.id, requestId: "b".repeat(32) });
  assert.equal(getOperation(job.id).job.status, "deferred");
  const queue = join(root, "private/workbenches", role.id, "bot/queue");
  writeFileSync(join(queue, "rejected", "e".repeat(32)), "rejected=cancelled\n");
  writeFileSync(join(queue, "done", "b".repeat(32)), "ok\n");
  assert.equal(getOperation(job.id).job.status, "cancelled");
  assert.equal(getOperation(stop.id).job.status, "succeeded");
  assert.deepEqual(readFileSync(join(root, "commands"), "utf8").trim().split("\n").map(line => JSON.parse(line)),
    [[role.id, "quick", "hunt"], [role.id, "quick", "idle", "--if-request-id", "e".repeat(32)]]);
});

test("交接后核对移动终态，受理不是到达，已到达的请求不能再取消", async t => {
  const { role, root } = fixture(t, "arrival");
  writeFileSync(join(root, "handoff"), "");
  const { job } = await submitOperation(role, { action: "move", kind: "map", target: "42" }, "agent");
  const queued = await finish(job.id);
  const queue = join(root, "private/workbenches", role.id, "bot/queue");
  writeFileSync(join(queue, "done", queued.requestId!), "ok\n");
  assert.equal(getOperation(job.id).job.status, "deferred");
  mkdirSync(join(queue, "move-results"));
  writeFileSync(join(queue, "move-results", queued.requestId!), "ok\n");
  assert.partialDeepStrictEqual(listOperations(role).jobs[0], { status: "succeeded", canCancel: false });
  await assert.rejects(cancelOperation(job.id, "web"), { code: "not_cancellable" });
});

test("无图时只允许有绑定身份且不依赖地图的指令，直投邮箱携带交接会话", async t => {
  const { role, root } = fixture(t, "gap");
  for (const key of ["gap", "handoff"]) writeFileSync(join(root, key), "");
  const { status } = await readOperation(role);
  assert.equal(status?.quick?.mapUnavailable, true);
  assert.equal(status?.quick?.hp, null);
  await assert.rejects(submitOperation(role, { action: "bot", kind: "follow", target: "owner", ttl: 0 }, "agent"),
    { code: "invalid_action" });
  for (const action of [{ action: "hunt" }, { action: "move", kind: "npc", target: "门卫" }, { action: "bot", kind: "hunt" },
    { action: "revive" }, { action: "party-leave", sceneGeneration: 2, partyGeneration: 1 }]) {
    await assert.rejects(submitOperation(role, action, "web"), { code: "not_in_game" });
  }
  for (const action of [{ action: "move", kind: "map", target: "42" }, { action: "supply" }, { action: "bot", kind: "follow", target: "owner" }]) {
    const { job } = await submitOperation(role, action, "agent");
    assert.equal((await finish(job.id)).status, "deferred");
  }
  const content = readFileSync(join(root, "private/workbenches", role.id, "bot/queue/slot1.cmd"), "utf8");
  assert.match(content, /kind=follow\nttl=300\nsource=host\ncreated_ms=\d+\nsession_id=f{32}\ncharacter_id=2\ntarget=owner\n/);
  for (const key of ["changed", "mismatch", "unbound", "new-run"]) {
    writeFileSync(join(root, key), "");
    await assert.rejects(submitOperation(role, { action: "supply" }, "agent"), { code: "not_in_game" });
    rmSync(join(root, key));
  }
});

test("重启后按原作业取消不会改成无条件停止，其他角色看不到作业", async t => {
  const { root, role } = fixture(t, "different-run");
  const { job } = await submitOperation(role, { action: "hunt" }, "web");
  await finish(job.id);
  writeFileSync(join(root, "new-run"), "");
  await assert.rejects(cancelOperation(job.id, "agent"), { code: "target_changed" });
  assert.equal(readFileSync(join(root, "commands"), "utf8").trim().split("\n").length, 1);
  assert.deepEqual(listOperations(parseOperationRole("live/different-run")).jobs, []);
});

test("狩猎等到受理才能定向停止；后续只读状态作业不夺走原请求", async t => {
  const { role, root } = fixture(t, "delayed-hunt");
  const { job } = await startJob(role.id, "hunt", "狩猎", [{
    program: process.execPath, display: "hunt", timeoutMs: 4000, arguments: ["-e", `
      const request_id = 'a'.repeat(32);
      console.error('BEIDOU_REQUEST_ID=' + request_id);
      const timer = setInterval(() => {
        if (!require('node:fs').existsSync('accept')) return;
        clearInterval(timer);
        console.log(JSON.stringify({ok:true,data:{request_id,status:'accepted',message:'已受理'}}));
      }, 10);
    `],
  }], { source: "agent", runId: "first" });
  try {
    await t.waitFor(() => assert.ok(getOperation(job.id).job.requestId));
    await assert.rejects(cancelOperation(job.id, "web"), { code: "not_cancellable" });
  } finally {
    writeFileSync(join(root, "accept"), "");
  }
  assert.equal((await finish(job.id)).status, "accepted");
  const status = await startJob(role.id, "bot", "机器人 status", [{
    program: process.execPath, display: "status", timeoutMs: 4000,
    arguments: ["-e", "console.log(JSON.stringify({id:'check',slot:1,receipt:'done',content:'ok'}))"],
  }]);
  await finish(status.job.id);
  assert.equal(getOperation(job.id).job.canCancel, true);
  assert.equal(listOperations(role).jobs[1].canCancel, true);
});

test("操作预查期间另一个入口已停止，迟到的旧命令不再派发", async t => {
  const { root, role } = fixture(t, "preflight");
  writeFileSync(join(root, "wait"), "");
  const blocked = assert.rejects(submitOperation(role, { action: "hunt" }, "agent"), { code: "job_conflict" });
  const stop = await submitOperation(role, { action: "idle" }, "web");
  await finish(stop.job.id);
  writeFileSync(join(root, "resume"), "");
  await blocked;
  assert.deepEqual(listOperations(role).jobs.map(job => job.action), ["idle"]);
});

test("内部调用复用参数和现场校验，状态及快照不透传调试与登录信息", async t => {
  const { role } = fixture(t, "views");
  const { status } = await readOperation(role);
  const { snapshot } = await readOperation(role, "snapshot");
  assert.equal(status?.quick?.characterId, 2);
  assert.deepEqual(snapshot?.character, { id: 2 });
  assert.doesNotMatch(JSON.stringify({ status, snapshot }), /private-value/);
  for (const id of ["dev/x/y", "dev/../x", "other/test", "dev"]) assert.throws(() => parseOperationRole(id), { code: "invalid_role" });
  await assert.rejects(submitOperation(role, { action: "revive" }, "director"), { code: "not_dead" });
  await assert.rejects(submitOperation(role, { action: "close", source: "director" }, "agent"), { code: "invalid_action" });
  assert.equal(listOperations(role).jobs.length, 0);
});

test("脚本占用不允许普通委派穿过未知控制会话", async t => {
  const { root, role } = fixture(t, "ambiguous");
  writeFileSync(join(root, "status-reason"), "unknown_script_running");
  await assert.rejects(submitOperation(role, { action: "supply" }, "agent"), { code: "script_ambiguous" });
  await assert.rejects(submitOperation(role, { action: "party-leave", sceneGeneration: 1, partyGeneration: 1 }, "agent"), { code: "script_ambiguous" });
});
