import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { parseActionRequest, parseRole, parseWorkbenchListResponse } from "../lib/contracts.ts";
import { actionSteps, listParty, listQuests, workbenchStatus } from "../lib/workbenches.ts";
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

test("工作台查询分别读取当前角色状态、任务和队伍", async () => {
  const temporaryParent = fileURLToPath(new URL("../../tmp/", import.meta.url));
  mkdirSync(temporaryParent, { recursive: true });
  const temporaryRoot = mkdtempSync(path.join(temporaryParent, "issue-590-web-"));
  const originalRoot = process.env.BEIDOU_REPOSITORY_ROOT;
  try {
    mkdirSync(path.join(temporaryRoot, "workbenches"));
    const workbench = path.join(temporaryRoot, "workbenches", "workbench");
    const bot = path.join(temporaryRoot, "private/workbenches/dev/probe/bot");
    mkdirSync(path.join(bot, "queue/done"), { recursive: true });
    mkdirSync(path.join(bot, "queue/rejected"), { recursive: true });
    writeFileSync(path.join(bot, "state.json"), JSON.stringify({ mode: "agent", session_id: "session",
      ts_ms: Date.now(), management: "test", coordination: { character_id: 7 } }));
    writeFileSync(path.join(bot, "targets.json"), JSON.stringify({ hunt_supported: true, character_id: 7,
      map_id: 42, platforms: [], hunt: { phase: "paused", reason: "progress_stale", request_id: "hunt1",
        skill_id: 0, target_id: 0, hits: 0, attacks: 8, version: 4, count: 0 } }));
    writeFileSync(workbench, "#!/bin/sh\nprintf '%s' '{\"ok\":true,\"data\":{\"status\":\"running\",\"instance_id\":\"i\",\"run_id\":\"r\",\"scripts\":[{\"id\":\"session\",\"status\":\"running\",\"control_released\":false,\"module_root\":\"/opt/beidou-pilot/bot\",\"modules\":[{\"name\":\"lib.agent.manager\"}]}]}}'\n");
    chmodSync(workbench, 0o755);
    process.env.BEIDOU_REPOSITORY_ROOT = temporaryRoot;

    const result = await workbenchStatus(role);

    assert.equal(result.code, 0);
    assert.equal(result.bot.ready, true);

    const sample = async (data: object, ready: boolean) => {
      writeFileSync(path.join(bot, "state.json"), JSON.stringify({ mode: "agent", session_id: "session",
        ts_ms: ready ? Date.now() : Date.now() - 6000, management: "test", coordination: { character_id: 7 } }));
      writeFileSync(workbench, `#!/bin/sh\nprintf '%s' '${JSON.stringify({ ok: true, data: { ...data, instance_id: "i", run_id: "r", scripts: [{id: "session", status: "running", control_released: false, module_root: "/opt/beidou-pilot/bot", modules: [{name: "lib.agent.manager"}]}] } })}'\n`);
      return workbenchStatus(role);
    };
    const gap = await sample({ running: true, stage: "STARTING", unavailable: ["原生观察状态尚未恢复有效采样。"] }, true);
    assert.deepEqual(gap.bot, { ready: false, reason: "stale_bridge_state" });
    assert.equal(gap.quick, null);
    assert.equal(gap.targets, null);
    assert.equal(quickActionAvailability({ quick: gap.quick, botReady: false, submitting: false, jobActive: false }).idle, false);
    const active = { running: true, stage: "IN_GAME", instance_id: "i", run_id: "r", character: { id: 7 }, map_id: 42 };
    const bridgeOnly = await sample(active, false);
    assert.equal(bridgeOnly.targets, null);
    const allowed = quickActionAvailability({ quick: bridgeOnly.quick, botReady: false, submitting: false, jobActive: false });
    assert.ok(allowed.idle && !allowed.combat && !allowed.move);
    assert.equal((await sample({ ...active, character: { id: 8 } }, true)).targets, null);
    assert.equal((await sample({ ...active, map_id: 44 }, true)).targets, null);
    assert.equal((await sample(active, true)).targets?.hunt?.reason, "progress_stale");

    const quests = { accepted: [{ id: 123, name: "入门" }], available: [], incomplete: false };
    const party = { instance_id: "i", character_id: 7, map_id: 42, scene_generation: 3, party_generation: 5,
      role: "none", party_id: null, leader_id: null, players_complete: true, players: [], members: [] };
    writeFileSync(workbench, `#!/bin/sh
      case "$*" in
        "dev/probe quick quests") printf '%s' '${JSON.stringify({ ok: true, data: quests })}';;
        "dev/probe quick party list") printf '%s' '${JSON.stringify({ ok: true, data: party })}';;
        *) exit 2;;
      esac\n`);
    assert.deepEqual(await listQuests(role), quests);
    const snapshot = await listParty(role);
    assert.equal(snapshot.characterId, 7);
    assert.equal(snapshot.instanceId, "i");
    assert.equal(snapshot.partyGeneration, 5);
  } finally {
    if (originalRoot === undefined) delete process.env.BEIDOU_REPOSITORY_ROOT;
    else process.env.BEIDOU_REPOSITORY_ROOT = originalRoot;
    rmSync(temporaryRoot, { recursive: true, force: true });
  }
});

test("启动只调用工作台 open，不叠加启动机器人脚本", () => {
  const plan = actionSteps(role, { action: "open", ref: "feature/web" });
  assert.equal(plan.steps.length, 1);
  assert.equal(plan.steps[0]?.program, "/srv/beidou-pilot/workbenches/workbench");
  assert.deepEqual(plan.steps[0]?.arguments, ["dev/probe", "open", "--ref", "feature/web"]);
});

test("重建使用工作台的一等 rebuild 命令并固定 ref", () => {
  const plan = actionSteps(role, { action: "rebuild", ref: "feature/web" });
  assert.equal(plan.steps.length, 1);
  assert.equal(plan.steps[0]?.program, "/srv/beidou-pilot/workbenches/workbench");
  assert.deepEqual(plan.steps[0]?.arguments, ["dev/probe", "rebuild", "--ref", "feature/web"]);
});

test("启动、仅构建与重建只在明确选择时传入 --skip-ci", () => {
  for (const action of ["open", "build", "rebuild"]) {
    for (const skipCi of [undefined, false, true]) {
      const plan = actionSteps(role, parseActionRequest({ action, ref: "feature/web", skipCi }));
      assert.deepEqual(plan.steps[0]?.arguments, [
        "dev/probe", action, "--ref", "feature/web", ...(skipCi ? ["--skip-ci"] : []),
      ]);
    }
    for (const skipCi of ["true", 1, null]) {
      assert.throws(() => parseActionRequest({ action, skipCi }), /skipCi 必须是布尔值/);
    }
  }
  assert.throws(() => parseActionRequest({ action: "close", skipCi: true }), /未知字段/);
  assert.deepEqual(actionSteps(role, parseActionRequest({ action: "open", skipCi: true })).steps[0]?.arguments,
    ["dev/probe", "open", "--skip-ci"]);
});

test("启动和重启可以按工作台镜像复用，保留缺少镜像时的 ref 和 CI 选项", () => {
  for (const action of ["open", "rebuild"]) {
    const body = { action, ref: "feature/web", skipCi: true };
    for (const reuseImage of [undefined, false, true]) {
      const plan = actionSteps(role, parseActionRequest({ ...body, reuseImage }));
      assert.deepEqual(plan.steps[0]?.arguments, [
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
  assert.deepEqual(plan.steps[0]?.arguments, ["dev/probe", "snapshot;", "close"]);
});

test("机器人快捷指令使用内部邮箱模块，不启动独立宿主脚本", () => {
  const plan = actionSteps(role, { action: "bot", kind: "follow", target: "owner", ttl: 10 });
  assert.equal(plan.steps[0]?.program, "internal bot mailbox");
  assert.equal(typeof plan.steps[0]?.run, "function");
});
