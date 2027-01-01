import assert from "node:assert/strict";
import test from "node:test";
import { inGame, testRepository } from "./client-fixture.ts";
import type { ClientReply } from "../lib/client-service.ts";
import { parseActionRequest, parseRole, parseWorkbenchListResponse } from "../lib/contracts.ts";
import { actionSteps, dashboardStatus, listParty, listQuests, workbenchStatus } from "../lib/workbenches.ts";
import { quickActionAvailability } from "../lib/quick-actions.ts";

process.env.BEIDOU_REPOSITORY_ROOT = "/srv/beidou-pilot";
const role = parseRole("dev", "probe");

test("批量工作台摘要在边界转换为 Web 合同", () => {
  assert.deepEqual(
    parseWorkbenchListResponse({
      ok: true,
      command: "list",
      data: {
        workbenches: [
          {
            environment: "dev",
            name: "probe",
            id: "dev/probe",
            status: "running",
            running: true,
            container_id: "client-1",
            docker_state: "running",
            error: null,
          },
        ],
      },
    }),
    [
      {
        environment: "dev",
        name: "probe",
        id: "dev/probe",
        status: "running",
        running: true,
        containerId: "client-1",
        dockerState: "running",
        error: null,
      },
    ],
  );
});

test("批量工作台摘要拒绝矛盾的状态", () => {
  assert.throws(
    () => parseWorkbenchListResponse({
      ok: true,
      data: {
        workbenches: [
          {
            environment: "dev",
            name: "probe",
            id: "dev/probe",
            status: "stopped",
            running: true,
            container_id: null,
            docker_state: null,
            error: null,
          },
        ],
      },
    }),
    /运行标记不一致/,
  );
});

test("工作台查询分别读取当前角色状态、任务和队伍", async t => {
  const active = inGame();
  const targets = { ...active.targets, hunt_supported: true,
    hunt: { phase: "paused", reason: "progress_stale", request_id: "hunt1",
      skill_id: 0, target_id: 0, hits: 0, attacks: 8, version: 4, count: 0 } };
  const quests = { accepted: [{ id: 123, name: "入门" }], available: [], incomplete: false };
  const party = { instance_id: "i", character_id: 7, map_id: 42, scene_generation: 3, party_generation: 5,
    role: "none", party_id: null, leader_id: null, players_complete: true, players: [], members: [] };
  let status: ClientReply = { ...active, targets, bot: { ...active.bot, management: "test" } };
  await testRepository(t).serve(role.name, ({ action }) => {
    if (action === "quests") return { ok: true, data: quests };
    if (action === "party") return { ok: true, data: party };
    assert.equal(action, "status");
    return status;
  });
  const result = await workbenchStatus(role);
  assert.equal(result.code, 0);
  assert.deepEqual(result.bot, { ...active.bot, management: "test" });
  assert.equal(result.targets?.hunt?.reason, "progress_stale");

  status = { ...active, targets, data: { running: true, run_id: active.data.run_id, instance_id: "i", stage: "STARTING",
    unavailable: ["原生观察状态尚未恢复有效采样。"] } };
  const gap = await workbenchStatus(role);
  assert.deepEqual(gap.bot, { ready: false, reason: "stale_bridge_state" });
  assert.equal(gap.quick, null);
  assert.equal(gap.targets, null);
  assert.equal(quickActionAvailability({ quick: gap.quick, botReady: false, submitting: false }).idle, false);
  status = { ...active, targets, bot: { ready: false, reason: "state_stale" } };
  const bridgeOnly = await workbenchStatus(role);
  assert.equal(bridgeOnly.targets, null);
  const allowed = quickActionAvailability({ quick: bridgeOnly.quick, botReady: false, submitting: false });
  assert.ok(allowed.idle && !allowed.combat && !allowed.move);
  for (const mismatch of [{ character_id: 8 }, { map_id: 44 }]) {
    status = { ...active, targets: { ...targets, ...mismatch } };
    assert.equal((await workbenchStatus(role)).targets, null);
  }
  assert.deepEqual(await listQuests(role), quests);
  const snapshot = await listParty(role);
  assert.equal(snapshot.characterId, 7);
  assert.equal(snapshot.instanceId, "i");
  assert.equal(snapshot.partyGeneration, 5);
});

test("面板不依赖目标列表，按当前角色和场景补读活动与地点", async t => {
  const active = inGame();
  let status: ClientReply = { ...active, targets: null };
  const sample = { character_id: 7, map_id: 42, scene_generation: 5,
    location: { map_id: 42, map_name: "射手村", channel: 1 }, activity: { kind: "idle", phase: "idle", extra: "private" } };
  let facts: ClientReply = { ok: true, data: sample };
  const requests = await testRepository(t).serve(role.name, request => request.action === "status" ? status : facts);
  const before = Date.now();
  const first = await dashboardStatus(role);
  assert.deepEqual(requests, [{ action: "status" }, { action: "facts", sections: ["activity", "location"] }]);
  assert.ok(first.activity && first.activity.checkedAt >= before && first.activity.checkedAt <= Date.now());
  assert.deepEqual(first.activity, { kind: "idle", phase: "idle", mapName: "射手村", channel: 1,
    mapId: 42, checkedAt: first.activity.checkedAt });
  facts = { ok: true, data: { ...sample, location: { ...sample.location, map_id: 9 } } };
  const partial = await dashboardStatus(role);
  assert.equal(partial.activity?.kind, "idle");
  assert.equal(partial.activity?.mapName, undefined);
  status = active;
  for (const mismatch of [{ character_id: 8 }, { map_id: 43 }, { scene_generation: 6 }]) {
    facts = { ok: true, data: { ...sample, ...mismatch } };
    const changed = await dashboardStatus(role);
    assert.equal(changed.activity, null);
    assert.equal(changed.targets, null);
  }
  for (const activity of [null, { kind: "idle", phase: "active" }, { kind: "unknown", phase: "idle" }]) {
    facts = { ok: true, data: { ...sample, activity } };
    assert.equal((await dashboardStatus(role)).activity, null);
  }
  for (const code of ["chat_character_changed", "character_changed", "bridge_identity_changed", "target_changed"]) {
    facts = { ok: false, error: { code, message: "现场已变化" } };
    assert.equal((await dashboardStatus(role)).targets, null);
  }
  facts = { ok: false, error: { code: "usage", message: "旧客户端" } };
  const legacy = await dashboardStatus(role);
  assert.equal(legacy.activity, null);
  assert.equal(legacy.targets?.mapId, 42);
  status = { ...active, bot: { ready: false, reason: "state_stale" } };
  requests.length = 0;
  assert.equal((await dashboardStatus(role)).activity, null);
  assert.deepEqual(requests, [{ action: "status" }]);
});

function hostStep(plan: ReturnType<typeof actionSteps>) {
  assert.equal(plan.steps.length, 1);
  const [step] = plan.steps;
  assert.ok("program" in step);
  assert.equal(step.program, "/srv/beidou-pilot/workbenches/workbench");
  return step;
}

test("启动只调用工作台 open，不叠加启动机器人脚本", () => {
  const plan = actionSteps(role, { action: "open", ref: "feature/web" });
  assert.deepEqual(hostStep(plan).arguments, ["dev/probe", "open", "--ref", "feature/web"]);
});

test("重建使用工作台的一等 rebuild 命令并固定 ref", () => {
  const plan = actionSteps(role, { action: "rebuild", ref: "feature/web" });
  assert.deepEqual(hostStep(plan).arguments, ["dev/probe", "rebuild", "--ref", "feature/web"]);
});

test("启动、仅构建与重建只在明确选择时传入 --skip-ci", () => {
  for (const action of ["open", "build", "rebuild"]) {
    for (const skipCi of [undefined, false, true]) {
      const plan = actionSteps(role, parseActionRequest({ action, ref: "feature/web", skipCi }));
      assert.deepEqual(hostStep(plan).arguments, [
        "dev/probe", action, "--ref", "feature/web", ...(skipCi ? ["--skip-ci"] : []),
      ]);
    }
    for (const skipCi of ["true", 1, null]) {
      assert.throws(() => parseActionRequest({ action, skipCi }), /skipCi 必须是布尔值/);
    }
  }
  assert.throws(() => parseActionRequest({ action: "close", skipCi: true }), /未知字段/);
  assert.deepEqual(hostStep(actionSteps(role, parseActionRequest({ action: "open", skipCi: true }))).arguments,
    ["dev/probe", "open", "--skip-ci"]);
});

test("启动和重启可以按工作台镜像复用，保留缺少镜像时的 ref 和 CI 选项", () => {
  for (const action of ["open", "rebuild"]) {
    const body = { action, ref: "feature/web", skipCi: true };
    for (const reuseImage of [undefined, false, true]) {
      const plan = actionSteps(role, parseActionRequest({ ...body, reuseImage }));
      assert.deepEqual(hostStep(plan).arguments, [
        "dev/probe", action, "--ref", "feature/web", "--skip-ci", ...(reuseImage ? ["--reuse-image"] : []),
      ]);
    }
    assert.throws(() => parseActionRequest({ ...body, reuseImage: "true" }), /reuseImage 必须是布尔值/);
  }
  assert.throws(() => parseActionRequest({ action: "build", reuseImage: true }), /未知字段/);
  assert.equal(actionSteps(role, { action: "rebuild", ref: "main", reuseImage: true }).label, "重启 dev/probe");
});

test("CLI 参数以数组传入，不经过 shell", () => {
  const plan = actionSteps(role, {
    action: "cli",
    commandLine: "snapshot; close",
    arguments: ["snapshot;", "close"],
  });
  assert.deepEqual(hostStep(plan).arguments, ["dev/probe", "snapshot;", "close"]);
});

test("机器人快捷指令直接传结构化请求，拒绝旧邮箱指令", () => {
  const request = parseActionRequest({ action: "bot", kind: "follow", target: "owner", ttl: 10 });
  const sessionId = "b".repeat(32);
  assert.throws(() => parseActionRequest({ ...request, sessionId }));
  const { steps } = actionSteps(role, request, undefined, sessionId);
  assert.equal(steps.length, 1);
  const [step] = steps;
  assert.ok("request" in step);
  assert.deepEqual(step.role, role);
  assert.deepEqual(step.request, { ...request, sessionId });
  for (const kind of ["follow", "status", "kpq"]) {
    const body = { action: "bot", kind, ...(kind === "follow" && { target: "owner" }) };
    const [command] = actionSteps(role, parseActionRequest(body), undefined, sessionId).steps;
    assert.ok("request" in command);
    assert.deepEqual(command.request, { ...body, sessionId, ttl: kind === "kpq" ? 10 : 300 });
  }
  for (const kind of ["hunt", "stay", "stop"]) assert.throws(() => parseActionRequest({ action: "bot", kind }));
});
