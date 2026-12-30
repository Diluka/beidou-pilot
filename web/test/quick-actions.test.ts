import assert from "node:assert/strict";
import test from "node:test";
import { parseActionRequest, parseRole } from "../lib/contracts.ts";
import { combatReason, filterQuests, parsedMoveTargets, parseMoveTargets, parseQuestChoices, quickActionAvailability, quickContext, quickJobReceipt } from "../lib/quick-actions.ts";
import { actionSteps } from "../lib/workbenches.ts";

const identity = { instanceId: "20-abc-42", characterId: 22 };

test("移动目标区分已发布的空列表与缺失数据", () => {
  assert.deepEqual(parseMoveTargets({ map_id: 1, platforms: [], npcs: [], players: [] }),
    { mapId: 1, options: [], mobs: [], skills: [] });
  assert.equal(parseMoveTargets(null), null);
  assert.equal(parseMoveTargets({ map_id: 1 }), null);
  assert.deepEqual(parseMoveTargets({ map_id: 1, platforms: [], npcs: [{ name: "向导", label: "向导" }] }), {
    mapId: 1, options: [{ kind: "npc", target: "向导", label: "向导" }], mobs: [], skills: [],
  });
  assert.deepEqual(parseMoveTargets({ map_id: 1, platforms: [], portals: [
    { index: 3, name: "east", label: "传送门 east" },
    { index: 4, name: "sp", label: "传送门 sp" },
  ] }), {
    mapId: 1, options: [
      { kind: "portal", target: "3", label: "传送门 east" },
      { kind: "portal", target: "4", label: "传送门 sp" },
    ], mobs: [], skills: [],
  });
  assert.deepEqual(parseMoveTargets({ map_id: 1, platforms: [], npcs: [], players: [],
    mobs: [{ object_id: 7, label: "怪物 7", hp_percent: 60 }, { object_id: "bad" }],
    skills: [{ id: 4001334, name: "二连击", level: 3 }, { id: "bad" }] }), {
    mapId: 1, options: [], mobs: [{ objectId: 7, label: "怪物 7", hpPercent: 60 }],
    skills: [{ id: 4001334, name: "二连击", level: 3, masterLevel: null }],
  });
});

test("战斗状态新字段与旧数据兼容", () => {
  assert.match(combatReason("skill_resource_unavailable"), /技能资源和桥版本/);
  const targets = parseMoveTargets({ map_id: 1, platforms: [], auto_skill_id: 0,
    skills: [{ id: 1, level: 1, unavailable_reason: "武器不符" }],
    combat: { phase: "positioning", reason: "out_of_range_x", skill_id: 0, target_id: 7, attacks: 2, hits: 1, request_id: "abc" },
    escort: { phase: "travelling", reason: "route_clear", skill_id: 0, target_id: 0, attacks: 0, hits: 0, request_id: "move" },
  });
  assert.equal(targets?.autoSkillId, 0);
  const area = parseMoveTargets({ map_id: 1, platforms: [], character_x: -120, character_y: 575,
    mobs: [{ object_id: 8, x: 102, y: 515 }],
  });
  assert.deepEqual(area?.mobs[0].offset, { x: 222, y: 60 });
  assert.equal(parseMoveTargets({ map_id: 1, platforms: [], combat_unavailable: "skills_unavailable" })?.combatUnavailable, "skills_unavailable");
  assert.equal(targets?.skills[0].unavailableReason, "武器不符");
  assert.deepEqual(targets?.combat, { phase: "positioning", reason: "out_of_range_x", skillId: 0, targetId: 7, attacks: 2, hits: 1, requestId: "abc" });
  assert.equal(parsedMoveTargets(targets)?.combat?.requestId, "abc");
  assert.deepEqual(parsedMoveTargets(targets)?.escort, {
    phase: "travelling", reason: "route_clear", skillId: 0, targetId: 0, attacks: 0, hits: 0, requestId: "move",
  });
});

test("快捷动作由工作台指定当前角色，复活无需目标", () => {
  const role = parseRole("dev", "test-role");
  assert.deepEqual(actionSteps(role, parseActionRequest({ action: "revive" })).steps[0].arguments,
    [role.id, "quick", "revive"]);
  assert.throws(() => parseActionRequest({ action: "revive", target: "other" }), /未知字段/);
});

test("两个分区都只提交一次绑定角色的补给，等待期限覆盖主控执行和收尾", () => {
  const request = parseActionRequest({ action: "supply" });
  for (const environment of ["live", "dev"]) {
    const role = parseRole(environment, "test-role");
    const { steps } = actionSteps(role, request);
    assert.equal(steps.length, 1);
    assert.deepEqual(steps[0].arguments, [role.id, "quick", "supply"]);
    assert.equal(steps[0].quickReceipt, true);
    assert.equal(steps[0].timeoutMs, 65 * 60_000);
  }
});

test("移动只能传结构化目标，CLI 保留单个原样参数", () => {
  const role = parseRole("dev", "test-role");
  for (const [kind, target] of [["map", "100000000"], ["npc", "港口 向导"], ["point", "安全地段"],
    ["platform", "12"], ["player", "队友"], ["portal", "3"]]) {
    const request = parseActionRequest({ action: "move", kind, target });
    const [step] = actionSteps(role, request).steps;
    assert.deepEqual(step.arguments, ["dev/test-role", "quick", "move", kind, target]);
    assert.equal(step.quickReceipt, true);
  }
  assert.deepEqual(actionSteps(role, parseActionRequest({ action: "idle" })).steps[0].arguments,
    ["dev/test-role", "quick", "idle"]);
  assert.throws(() => parseActionRequest({ action: "idle", target: "other" }), /未知字段/);
  assert.throws(() => parseActionRequest({ action: "move", kind: "map", target: "-1" }), /有效/);
  for (const [kind, target] of [["map", "100000000"], ["point", "桥头"]]) {
    assert.throws(() => parseActionRequest({ action: "move", kind, target, avoidDamage: true }), /当前地图参照物/);
  }
  assert.throws(() => parseActionRequest({ action: "move", kind: "unknown", target: "夏" }), /目的地类型/);
  assert.throws(() => parseActionRequest({ action: "move", kind: "npc", target: "人\nkind=stop" }), /有效/);
});

test("已入图的空闲角色可查询任务，补给和移动需要主控就绪", () => {
  const state = { quick: { ...identity, runId: "current-run", hp: 100 }, botReady: false,
    submitting: false };
  const available = quickActionAvailability(state);
  assert.deepEqual(available, { busy: false, botCommands: false, mapCommands: false, move: false, combat: false, idle: true, supply: false, revive: false, quests: true });
  const beforeEntry = quickActionAvailability({ ...state, quick: null, botReady: true });
  assert.equal(beforeEntry.supply, false);
  assert.equal(beforeEntry.quests, false);
  assert.equal(beforeEntry.move, false);
  const ready = quickActionAvailability({ ...state, botReady: true });
  assert.equal(ready.botCommands, true);
  assert.equal(ready.supply, true);
  assert.equal(ready.move, true);
  assert.equal(ready.idle, true);
  assert.equal(quickActionAvailability({ ...state, quick: { ...state.quick, hp: 0 } }).revive, true);
});

test("控制回执等待中仍可发令，生命周期、复活和组队操作保持互斥", () => {
  const state = { quick: { ...identity, runId: "current-run", hp: 0 }, botReady: true,
    submitting: false };
  assert.equal(quickActionAvailability(state).idle, true);
  const blocked = { busy: true, botCommands: false, mapCommands: false, move: false, combat: false, idle: false, supply: false, revive: false, quests: false };
  for (const activeAction of ["move", "combat", "hunt", "supply", "bot", "idle"] as const) {
    assert.deepEqual(quickActionAvailability({ ...state, activeAction }),
      { ...blocked, botCommands: true, mapCommands: true, move: true, combat: true, idle: true, supply: true });
    assert.deepEqual(quickActionAvailability({ ...state, activeAction, submitting: true }), blocked);
  }
  assert.deepEqual(quickActionAvailability({ ...state, activeAction: "revive" }), { ...blocked, idle: true });
  assert.deepEqual(quickActionAvailability({ ...state, activeAction: "open" }), blocked);
  assert.deepEqual(quickActionAvailability({ ...state, activeAction: "party-invite" }), blocked);
  assert.deepEqual(quickActionAvailability({ ...state, submitting: true }), blocked);
});

test("交接可收件只开放地图无关控制，不开放本图目标或战斗", () => {
  const state = { quick: { ...identity, runId: "handoff", hp: 100 }, botReady: false, canReceive: true, submitting: false };
  const available = quickActionAvailability(state);
  assert.equal(available.botCommands, true);
  assert.equal(available.mapCommands, false);
  assert.equal(available.move, false);
  assert.equal(available.combat, false);
  assert.equal(available.supply, true);
  assert.equal(available.idle, true);
  assert.equal(available.revive, false);
});

test("死亡须由当前入图角色及有效读数确认", () => {
  const data = { running: true, stage: "IN_GAME", run_id: "current-run", instance_id: identity.instanceId,
    character: { id: 22, hp: 0 }, native_values_valid: true };
  assert.deepEqual(quickContext({ ok: true, data }), { ...identity, runId: "current-run", hp: 0 });
  assert.equal(quickContext({ ok: true, data: { ...data, native_values_valid: false } })?.hp, null);
  assert.equal(quickContext({ ok: true, data: { ...data, running: false } }), null);
  assert.equal(quickContext({ ok: true, data: { ...data, instance_id: null } }), null);
});

test("任务可按名字和 ID 筛选且保持原分组", () => {
  const quests = parseQuestChoices({ accepted: [{ id: 100, name: "冒险第一步" }],
    available: [{ id: 200, name: "冒险准备" }, { id: 201, name: "蘑菇" }], incomplete: false });
  assert.deepEqual(filterQuests(quests, "冒险"), { ...quests, available: [{ id: 200, name: "冒险准备" }] });
  assert.deepEqual(filterQuests(quests, " 201 "), { ...quests, accepted: [], available: [{ id: 201, name: "蘑菇" }] });
  assert.throws(() => parseQuestChoices({ accepted: [], available: [{ id: "22" }], incomplete: false }), /选项/);
});

test("只有结构化游戏结果可以标为确认，HTTP 受理不计成功", () => {
  assert.equal(quickJobReceipt({ ok: true, job: { status: "queued" } }), null);
  assert.equal(quickJobReceipt({ receipt: "done", content: "ok" }, "bot")?.confirmed, true);
  assert.equal(quickJobReceipt({ status: "queued", message: "等待接收。" }, "bot"), null);
  const queued = { status: "queued", message: "等待接收。", request_id: "r1" };
  assert.equal(quickJobReceipt({ ok: true, data: queued }, "revive"), null);
  assert.equal(quickJobReceipt({ ok: true, data: queued }, "move")?.confirmed, false);
  assert.equal(quickJobReceipt({ ok: true, data: { ...queued, request_id: "" } }, "combat"), null);
  assert.deepEqual(quickJobReceipt({ ok: true, data: { status: "completed", message: "补给完成。" } }, "supply"),
    { confirmed: true, message: "补给完成。", supplyStatus: "completed" });
  assert.deepEqual(quickJobReceipt({ ok: false, error: { code: "unknown", message: "尚未确认购买。" } }),
    { confirmed: false, message: "尚未确认购买。", errorCode: "unknown" });
});

test("只有待命终态才确认停止，只有明确无主控的回执才提供恢复建议", () => {
  const stopped = (data: object) => quickJobReceipt({ ok: true, data }, "idle");
  for (const status of ["accepted", "completed", "unknown"]) {
    assert.equal(stopped({ status, message: "其他操作结果。" }), null);
  }
  assert.deepEqual(stopped({ status: "idle", message: "已待命。" }), { confirmed: true, message: "已待命。" });
  const noManager = { confirmed: true, message: "当前任务已停止，机器人主控未运行。", noActiveManager: true };
  assert.deepEqual(stopped({ status: "idle", message: "已待命。", manager_running: false }), noManager);
  assert.deepEqual(stopped({ status: "idle", message: "机器人已在安全待命。" }), noManager);
  const failed = (message: string, details?: object) => quickJobReceipt({ ok: false,
    error: { code: "idle_not_confirmed", message, details } }, "idle");
  for (const result of [failed("无法待命。", { reason: "no_active_session" }),
    failed("当前没有执行会话，且协调者尚未确认安全待命。")]) {
    assert.equal(result?.confirmed, false);
    assert.equal(result.noActiveManager, true);
  }
  assert.equal(failed("待命结果未确认，请核对机器人状态。", { request_id: "sent" })?.noActiveManager, undefined);
});

test("全图狩猎不指定技能和下限时沿用默认值；可关闭转场防御并单独指定技能", () => {
  const role = parseRole("dev", "hunter");
  const plan = (options = {}) => actionSteps(role, parseActionRequest({ action: "hunt", ...options })).steps[0];
  const base = [role.id, "quick", "hunt"];
  assert.deepEqual(plan().arguments, base);
  assert.equal(plan().quickReceipt, true);
  assert.deepEqual(plan({ avoidDamage: true, hpFloor: 1 }).arguments, [...base, "--hp-floor", "1"]);
  assert.deepEqual(plan({ avoidDamage: false, skillId: 4001344, hpFloor: 0 }).arguments,
    [...base, "--skill-id", "4001344", "--hp-floor", "0", "--no-avoid-damage"]);
  assert.deepEqual(plan({ areaSkillId: 1001005 }).arguments, [...base, "--area-skill-id", "1001005"]);
  assert.deepEqual(plan({ skillId: 1001004, areaSkillId: 1001005, avoidDamage: false, hpFloor: 0.2 }).arguments,
    [...base, "--skill-id", "1001004", "--area-skill-id", "1001005", "--hp-floor", "0.2", "--no-avoid-damage"]);
  for (const hpFloor of [-1, 1.1, NaN, "0.3", null]) assert.throws(() => plan({ hpFloor }), /HP 下限/);
  for (const skillId of [0, -1, 1.2, "1", 2_147_483_648]) assert.throws(() => plan({ skillId }), /技能 ID/);
  for (const areaSkillId of [0, -1, 1.2, "1", 2_147_483_648, null]) assert.throws(() => plan({ areaSkillId }), /技能 ID/);
  assert.throws(() => plan({ skillId: 1001004, areaSkillId: 1001004 }), /同一个技能 ID/);
  for (const action of ["move", "combat", "bot"]) {
    assert.throws(() => parseActionRequest({ action, areaSkillId: 1001005 }), /未知字段/);
  }
  assert.throws(() => plan({ avoidDamage: 0 }), /布尔/);
  assert.throws(() => plan({ skillId: 123, proximityRange: 200 }), /未知字段/);
  assert.deepEqual(actionSteps(role, parseActionRequest({ action: "bot", kind: "hunt" })).steps[0].arguments,
    ["send", role.id, "--kind", "hunt", "--ttl", "300"]);
  assert.deepEqual(parseActionRequest({ action: "bot", kind: "follow", target: "owner", ttl: 10 }),
    { action: "bot", kind: "follow", target: "owner", ttl: 10 });
});

test("新版状态只接纳已识别的技能栏，旧数据保留单选，群攻自动预览拒绝非正整数", () => {
  const payload = { map_id: 5, platforms: [], hunt_supported: true, hunt_loadout_supported: true,
    auto_skill_id: 0, auto_area_skill_id: 1001005,
    skills: [{ id: 1001005, name: "群体攻击", level: 10, kind: "area" }, { id: 20, level: 1 }, { id: 30, level: 1, kind: "other" }],
  };
  const targets = parsedMoveTargets(parseMoveTargets(payload));
  assert.equal(targets?.huntLoadoutSupported, true);
  assert.equal(targets?.autoAreaSkillId, 1001005);
  assert.equal(targets?.autoSkillId, 0);
  assert.deepEqual(targets?.skills, [{ id: 1001005, name: "群体攻击", level: 10, masterLevel: null, kind: "area" }]);
  assert.equal(parseMoveTargets({ ...payload, hunt_loadout_supported: undefined })?.autoAreaSkillId, undefined);
  for (const auto_area_skill_id of [0, -3, 1.2, "2", 2_147_483_648, null]) {
    assert.equal(parseMoveTargets({ ...payload, auto_area_skill_id })?.autoAreaSkillId, undefined);
  }
  assert.match(combatReason("skill_kind_mismatch"), /类型.*不符/);
});

test("战斗与移动减伤映射到 quick 命令，自动选择不固定技能，开发接口仍可指定射程", () => {
  const role = parseRole("dev", "test-role");
  const automatic = parseActionRequest({ action: "move", kind: "platform", target: "5", avoidDamage: true });
  assert.throws(() => parseActionRequest({ action: "move", kind: "platform", target: "5", skillId: 2001005 }), /勾选/);
  assert.deepEqual(actionSteps(role, automatic).steps[0].arguments, ["dev/test-role", "quick", "move", "platform", "5", "--avoid-damage"]);
  const moving = parseActionRequest({ action: "move", kind: "npc", target: "向导",
    avoidDamage: true, skillId: 4001002, proximityRange: 90 });
  assert.deepEqual(actionSteps(role, moving).steps[0].arguments, ["dev/test-role", "quick", "move", "npc", "向导",
    "--avoid-damage", "--skill-id", "4001002", "--proximity-range", "90"]);
  const combat = parseActionRequest({ action: "combat", mode: "area_continuous", halfWidth: 200, halfHeight: 120,
    skillId: 4001002, proximityRange: 90, hpFloor: 0.3 });
  assert.deepEqual(actionSteps(role, combat).steps[0].arguments, ["dev/test-role", "quick", "combat",
    "--mode", "area_continuous", "--half-width", "200", "--half-height", "120",
    "--skill-id", "4001002", "--proximity-range", "90", "--hp-floor", "0.3"]);
  const objects = parseActionRequest({ action: "combat", mode: "objects", halfWidth: 200, halfHeight: 120,
    objectIds: "7,9" });
  assert.deepEqual(actionSteps(role, objects).steps[0].arguments, ["dev/test-role", "quick", "combat",
    "--mode", "objects", "--half-width", "200", "--half-height", "120", "--object-ids", "7,9"]);
  assert.throws(() => parseActionRequest({ action: "combat", mode: "objects", halfWidth: 200, halfHeight: 120 }), /object_id/);
  assert.throws(() => parseActionRequest({ action: "combat", mode: "bad", halfWidth: 200, halfHeight: 120 }), /战斗模式/);
  assert.throws(() => parseActionRequest({ action: "combat", mode: "area_continuous", halfWidth: 1, halfHeight: 120 }), /区域半宽/);
  assert.throws(() => parseActionRequest({ action: "combat", mode: "area_continuous", halfWidth: 200,
    halfHeight: 120, proximityRange: 90 }), /技能 ID/);
  assert.throws(() => parseActionRequest({ action: "move", kind: "npc", target: "向导", avoidDamage: "yes" }), /布尔/);
});

test("status 返回的已解析 targets 只做形状校验，不会二次解析", () => {
  const parsed = { mapId: 1, options: [{ kind: "npc", target: "甲", label: "甲" }], mobs: [], skills: [] };
  assert.deepEqual(parsedMoveTargets(parsed), parsed);
  assert.equal(parsedMoveTargets({ map_id: 1, platforms: [] }), null);
  assert.equal(parsedMoveTargets({ mapId: 1, options: [] }), null);
});

test("主攻模板按 ID 去重，数量不累加，零只和缺名仍保留，旧客户端不启用", () => {
  const progress = { phase: "fight", request_id: "r1", skill_id: 1, target_id: 2, hits: 3, attacks: 4,
    version: 5, count: 1, mob_ids: "100100,100101" };
  const payload = { platforms: [], map_id: 0, mob_filter_supported: true,
    mobs: [{ object_id: 9, template_id: 100101 }, { object_id: 10, template_id: 0 }],
    mob_types: [{ template_id: 100100, count: 0 }, { template_id: 100101, count: 3 },
      { template_id: 100101, name: "蓝蜗牛", count: 3 }, { template_id: 0, count: 3 },
      { template_id: 4, count: -1 }, { template_id: "5", count: 1 }],
    hunt: progress, combat: progress, escort: progress };
  const targets = parsedMoveTargets(parseMoveTargets(payload));
  assert.deepEqual(targets?.mobTypes, [{ templateId: 100100, count: 0 }, { templateId: 100101, name: "蓝蜗牛", count: 3 }]);
  assert.equal(targets?.mobs[0].templateId, 100101);
  assert.equal(targets?.mobs[1].templateId, undefined);
  assert.equal(targets?.hunt?.mobIds, "100100,100101");
  assert.equal(targets?.combat?.mobIds, "100100,100101");
  assert.equal(targets?.escort?.mobIds, undefined);
  assert.equal(parseMoveTargets({ ...payload, mob_filter_supported: false })?.mobTypes, undefined);
  assert.deepEqual(parseMoveTargets({ ...payload, mob_types: [] })?.mobTypes, []);
  assert.match(combatReason("no_matching_monsters"), /主攻.*刷新/);
  assert.match(combatReason("window_blocked"), /对话或商店窗口.*停止/);
  assert.match(combatReason("reward_scene_changed"), /未恢复/);
});

test("主攻偏好与地图绑定，全图与区域共用格式，禁止混用实例或代理射程", () => {
  const role = parseRole("dev", "mob-demo");
  const combat = { action: "combat", mode: "area_single", halfWidth: 200, halfHeight: 120 };
  const selection = { mobIds: "100100,100101", mapId: 0 };
  for (const base of [{ action: "hunt" }, combat, { ...combat, mode: "area_continuous" }]) {
    const plan = (extra: Record<string, unknown>) => actionSteps(role, parseActionRequest({ ...base, ...extra })).steps[0].arguments;
    assert.deepEqual(plan(selection).slice(-4), ["--mob-ids", "100100,100101", "--target-map-id", "0"]);
    assert.ok(!plan({}).includes("--mob-ids"));
    assert.throws(() => plan({ mobIds: "1" }), /当前地图/);
    assert.throws(() => plan({ mapId: 1 }), /主攻/);
    for (const mapId of [null, "1", -1, 1.2, 2147483648]) assert.throws(() => plan({ ...selection, mapId }), /当前地图/);
    const ids = Array.from({ length: 32 }, (_, i) => i + 1).join(",");
    assert.ok(plan({ mobIds: ids, mapId: 1 }).includes(ids));
    for (const mobIds of [1, [], "", "1,", " 1", "1\n", "-1", "01", "0", "1,1", "2147483648", "1，2", ids + ",33"]) {
      assert.throws(() => plan({ mobIds, mapId: 1 }), /主攻/);
    }
  }
  for (const extra of [{ objectIds: "7" }, { mode: "objects", objectIds: "7" }, { skillId: 1, proximityRange: 35 }]) {
    assert.throws(() => parseActionRequest({ ...combat, ...selection, ...extra }), /主攻/);
  }
});
