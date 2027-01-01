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
  assert.partialDeepStrictEqual(actionSteps(role, parseActionRequest({ action: "revive" })).steps[0],
    { role, request: { action: "revive" } });
  assert.throws(() => parseActionRequest({ action: "revive", target: "other" }), /未知字段/);
});

test("两个分区都只提交一次绑定角色的补给，等待期限覆盖主控执行和收尾", () => {
  const request = parseActionRequest({ action: "supply" });
  for (const environment of ["live", "dev"]) {
    const role = parseRole(environment, "test-role");
    const { steps } = actionSteps(role, request);
    assert.equal(steps.length, 1);
    assert.partialDeepStrictEqual(steps[0], { role, request: { action: "supply" } });
    assert.equal(steps[0].timeoutMs, 65 * 60_000);
  }
});

test("抽奖默认一张，整批只发一次，拒绝非整数、超限和外部身份", () => {
  const role = parseRole("dev", "draw");
  assert.deepEqual(parseActionRequest({ action: "gacha" }), { action: "gacha", count: 1, pool: 1 });
  const request = parseActionRequest({ action: "gacha", count: 100, pool: 10 });
  const { steps, label } = actionSteps(role, request);
  assert.match(label, /诺特勒斯号 100 次/);
  assert.deepEqual(steps, [{ role, request: { action: "gacha", count: 100, pool: 10 }, timeoutMs: 30 * 60_000 }]);
  for (const count of [0, -1, 101, 1.5, "10", null, true, NaN, Infinity]) {
    assert.throws(() => parseActionRequest({ action: "gacha", count }), /次数/);
  }
  for (const pool of [0, 11, 2.3, null, "3"]) assert.throws(() => parseActionRequest({ action: "gacha", pool }), /地点/);
  assert.throws(() => parseActionRequest({ action: "gacha", characterId: 42 }), /未知字段/);
});

test("只在活着、已入图、可发令且无本轮抽奖时允许抽奖；等待结果仍可停止和换目标", () => {
  const state = { quick: { ...identity, runId: "current-run", hp: 100 }, botReady: true, submitting: false };
  assert.equal(quickActionAvailability(state).gacha, true);
  for (const hp of [null, 0]) assert.equal(quickActionAvailability({ ...state, quick: { ...state.quick, hp } }).gacha, false);
  assert.equal(quickActionAvailability({ ...state, activeAction: "rebuild" }).gacha, false);
  assert.equal(quickActionAvailability({ ...state, submitting: true }).gacha, false);
  assert.partialDeepStrictEqual(quickActionAvailability({ ...state, activeAction: "gacha" }),
    { gacha: false, idle: true, move: true, combat: true });
});

test("抽奖必须有可核对的次数、地点、余券和停止原因，排队与受理不作完成凭证", () => {
  const receipt = (fields: object) => quickJobReceipt({ ok: true, data: {
    requested: 100, drawn: 100, pool: 1, remaining: 1, status: "completed", message: "opaque", ...fields,
  } }, "gacha");
  assert.match(receipt({})!.message, /射手村.*已抽 100\/100 次.*剩余 1 张券.*完成/);
  assert.match(receipt({ drawn: 2, requested: 2, awards: "超级药水 ×2" })!.message, /获得：超级药水 ×2/);
  assert.match(receipt({ drawn: 2, requested: 2, unidentified: 1, awards: "超级药水 ×1" })!.message,
    /已抽 2\/2.*1 次已扣券，奖品待核对.*获得：超级药水 ×1/);
  assert.match(receipt({ status: "insufficient_tickets", drawn: 0, remaining: 0 })!.message, /0\/100.*券不足/);
  assert.match(receipt({ status: "inventory_full", drawn: 2 })!.message, /2\/100.*空间不足/);
  for (const fields of [{ requested: 101 }, { status: "unknown" }, { status: "accepted" }, { status: "queued", request_id: "f".repeat(32) },
    { pool: 11 }, { drawn: 10 }, { drawn: 101 }, { remaining: -1 }, { status: "inventory_full" },
    { status: "insufficient_tickets", drawn: 1 }, { status: "inventory_full", drawn: 0.5 }]) {
    assert.equal(receipt(fields), null);
  }
});

test("抽奖阻断仅接受抽奖步骤和有效尝试次数，不改变不明结果", () => {
  const stop = (step: string, attempts: unknown) => quickJobReceipt({ ok: false, error: {
    code: "gacha_unconfirmed", message: "未确认", details: { workflow: { step, attempts, reason: "inventory_changed" } },
  } }, "gacha")!;
  for (const attempts of [0, 100]) {
    const receipt = stop("inventory_scroll", attempts);
    assert.equal(receipt.confirmed, false);
    assert.equal(receipt.errorCode, "gacha_unconfirmed");
    assert.deepEqual(receipt.workflow, { step: "滚动到百宝券", attempts, reason: "inventory_changed" });
  }
  for (const attempts of [true, "1", 1.5, -1, 101]) assert.equal(stop("ticket_draw", attempts).workflow, undefined);
  for (const step of ["book_confirm", "private", "constructor"]) assert.equal(stop(step, 1).workflow, undefined);
});

test("移动保留原样目标，停止只允许由服务指定原请求号", () => {
  const role = parseRole("dev", "test-role");
  for (const [kind, target] of [["map", "100000000"], ["npc", "港口 向导"],
    ["platform", "12"], ["player", "队友"], ["portal", "3"]]) {
    const request = parseActionRequest({ action: "move", kind, target });
    const [step] = actionSteps(role, request).steps;
    assert.partialDeepStrictEqual(step, { role, request: { action: "move", kind, target } });
  }
  const id = "e".repeat(32);
  assert.partialDeepStrictEqual(actionSteps(role, { action: "idle" }, id).steps[0], { role, request: { action: "idle", ifRequestId: id } });
  assert.throws(() => parseActionRequest({ action: "idle", ifRequestId: id }), /未知字段/);
  assert.throws(() => parseActionRequest({ action: "idle", target: "other" }), /未知字段/);
  assert.throws(() => parseActionRequest({ action: "move", kind: "map", target: "-1" }), /有效/);
  assert.throws(() => parseActionRequest({ action: "move", kind: "map", target: "100000000", avoidDamage: true }), /当前地图参照物/);
  assert.throws(() => parseActionRequest({ action: "move", kind: "unknown", target: "夏" }), /目的地类型/);
  assert.throws(() => parseActionRequest({ action: "move", kind: "npc", target: "人\nkind=stop" }), /有效/);
});

test("已入图的空闲角色可查询任务，补给和移动需要主控就绪", () => {
  const state = { quick: { ...identity, runId: "current-run", hp: 100 }, botReady: false,
    submitting: false };
  const available = quickActionAvailability(state);
  assert.deepEqual(available, { busy: false, botCommands: false, move: false, combat: false, idle: true, supply: false, gacha: false, revive: false, quests: true });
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

test("控制作业可互相切换，复活只允许停止，启停和提交中保持互斥", () => {
  const state = { quick: { ...identity, runId: "current-run", hp: 0 }, botReady: true,
    submitting: false };
  assert.equal(quickActionAvailability(state).idle, true);
  const allBusy = { busy: true, botCommands: false, move: false, combat: false, idle: true, supply: false, gacha: false, revive: false, quests: false };
  assert.deepEqual(quickActionAvailability({ ...state, activeAction: "revive" }), allBusy);
  for (const activeAction of ["move", "bot", "idle", "combat", "hunt", "supply"] as const) {
    assert.deepEqual(quickActionAvailability({ ...state, activeAction }),
      { ...allBusy, botCommands: true, move: true, combat: true, supply: true });
  }
  const submitting = { ...allBusy, idle: false };
  assert.deepEqual(quickActionAvailability({ ...state, submitting: true }), submitting);
  assert.deepEqual(quickActionAvailability({ ...state, activeAction: "open" }), submitting);
  assert.deepEqual(quickActionAvailability({ ...state, activeAction: "move", submitting: true }), submitting);
  assert.deepEqual(quickActionAvailability({ ...state, quick: { ...state.quick, mapUnavailable: true } }),
    { ...allBusy, busy: false, botCommands: true, supply: true });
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
  for (const [action, status] of [["move", "arrived"], ["combat", "cleared"], ["hunt", "accepted"]] as const) {
    assert.equal(quickJobReceipt({ ok: true, data: { status, message: "无请求号" } }, action), null);
  }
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
  for (const options of [{}, { avoidDamage: true, hpFloor: 1 }, { avoidDamage: false, skillId: 4001344, hpFloor: 0 },
    { areaSkillId: 1001005 }, { skillId: 1001004, areaSkillId: 1001005, avoidDamage: false, hpFloor: 0.2 }]) {
    const step = plan(options);
    assert.ok("request" in step);
    assert.deepEqual(step.request, { action: "hunt", ...options });
  }
  for (const hpFloor of [-1, 1.1, NaN, "0.3", null]) assert.throws(() => plan({ hpFloor }), /HP 下限/);
  for (const skillId of [0, -1, 1.2, "1", 2_147_483_648]) assert.throws(() => plan({ skillId }), /技能 ID/);
  for (const areaSkillId of [0, -1, 1.2, "1", 2_147_483_648, null]) assert.throws(() => plan({ areaSkillId }), /技能 ID/);
  assert.throws(() => plan({ skillId: 1001004, areaSkillId: 1001004 }), /同一个技能 ID/);
  for (const action of ["move", "combat", "bot"]) {
    assert.throws(() => parseActionRequest({ action, areaSkillId: 1001005 }), /未知字段/);
  }
  assert.throws(() => plan({ avoidDamage: 0 }), /布尔/);
  assert.throws(() => plan({ skillId: 123, proximityRange: 200 }), /未知字段/);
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

test("战斗与移动减伤提交结构化参数，自动选择不固定技能，开发接口仍可指定射程", () => {
  const role = parseRole("dev", "test-role");
  const automatic = parseActionRequest({ action: "move", kind: "platform", target: "5", avoidDamage: true });
  assert.throws(() => parseActionRequest({ action: "move", kind: "platform", target: "5", skillId: 2001005 }), /勾选/);
  assert.partialDeepStrictEqual(actionSteps(role, automatic).steps[0], { request: { avoidDamage: true } });
  assert.ok(!("skillId" in automatic));
  const moving = parseActionRequest({ action: "move", kind: "npc", target: "向导",
    avoidDamage: true, skillId: 4001002, proximityRange: 90 });
  const combat = parseActionRequest({ action: "combat", mode: "area_continuous", halfWidth: 200, halfHeight: 120,
    skillId: 4001002, proximityRange: 90, hpFloor: 0.3 });
  const objects = parseActionRequest({ action: "combat", mode: "objects", halfWidth: 200, halfHeight: 120,
    objectIds: "7,9" });
  for (const request of [moving, combat, objects]) {
    const [step] = actionSteps(role, request).steps;
    assert.ok("request" in step);
    assert.deepEqual(step.request, request);
  }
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
    const plan = (extra: Record<string, unknown>) => actionSteps(role, parseActionRequest({ ...base, ...extra })).steps[0];
    assert.partialDeepStrictEqual(plan(selection), { request: { ...base, ...selection } });
    const plain = plan({});
    assert.ok("request" in plain && !("mobIds" in plain.request));
    assert.throws(() => plan({ mobIds: "1" }), /当前地图/);
    if (base.action === "hunt") assert.partialDeepStrictEqual(plan({ mapId: 1 }), { request: { action: "hunt", mapId: 1 } });
    else assert.throws(() => plan({ mapId: 1 }), /主攻/);
    for (const mapId of [null, "1", -1, 1.2, 2147483648]) assert.throws(() => plan({ ...selection, mapId }), /当前地图/);
    const ids = Array.from({ length: 32 }, (_, i) => i + 1).join(",");
    assert.partialDeepStrictEqual(plan({ mobIds: ids, mapId: 1 }), { request: { mobIds: ids } });
    for (const mobIds of [1, [], "", "1,", " 1", "1\n", "-1", "01", "0", "1,1", "2147483648", "1，2", ids + ",33"]) {
      assert.throws(() => plan({ mobIds, mapId: 1 }), /主攻/);
    }
  }
  for (const extra of [{ objectIds: "7" }, { mode: "objects", objectIds: "7" }, { skillId: 1, proximityRange: 35 }]) {
    assert.throws(() => parseActionRequest({ ...combat, ...selection, ...extra }), /主攻/);
  }
});
