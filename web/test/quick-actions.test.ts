import assert from "node:assert/strict";
import test from "node:test";
import { parseActionRequest, parseRole } from "../lib/contracts.ts";
import { filterQuests, parseQuestChoices, quickContext, quickJobReceipt } from "../lib/quick-actions.ts";
import { actionSteps } from "../lib/workbenches.ts";

const identity = { instanceId: "20-abc-42", characterId: 22 };

test("快捷动作绑定实例和角色，列表任务使用正整数 ID", () => {
  const role = parseRole("dev", "test-role");
  const request = parseActionRequest({ action: "quest", questId: 123, ...identity });
  assert.deepEqual(actionSteps(role, request).steps[0].arguments,
    ["dev/test-role", "quick", "quest", "123", "--instance-id", "20-abc-42", "--character-id", "22"]);
  for (const action of ["revive", "supply", "quest"]) {
    assert.throws(() => parseActionRequest({ action }), /运行实例/);
    assert.throws(() => parseActionRequest({ action, ...identity, characterId: -1 }), /运行实例/);
  }
  assert.throws(() => parseActionRequest({ ...request, questId: "123" }), /有效任务/);
  assert.throws(() => parseActionRequest({ action: "revive", ...identity, target: "other" }), /未知字段/);
});

test("移动与直接任务只能传结构化目标，CLI 保留单个原样参数", () => {
  const role = parseRole("dev", "test-role");
  const bound = ["--instance-id", "20-abc-42", "--character-id", "22"];
  for (const [kind, target] of [["map", "100000000"], ["npc", "港口 向导"], ["point", "安全地段"]]) {
    const request = parseActionRequest({ action: "move", kind, target, ...identity });
    const [step] = actionSteps(role, request).steps;
    assert.deepEqual(step.arguments, ["dev/test-role", "quick", "move", kind, target, ...bound]);
    assert.equal(step.quickReceipt, true);
  }
  for (const questSelector of ["2132", "新手法师的 第一次修炼"]) {
    const request = parseActionRequest({ action: "quest", questSelector: ` ${questSelector} `, ...identity });
    assert.deepEqual(actionSteps(role, request).steps[0].arguments,
      ["dev/test-role", "quick", "quest", questSelector, ...bound]);
  }
  assert.deepEqual(actionSteps(role, parseActionRequest({ action: "idle", ...identity })).steps[0].arguments,
    ["dev/test-role", "quick", "idle", ...bound]);
  assert.throws(() => parseActionRequest({ action: "idle" }), /运行实例/);
  assert.throws(() => parseActionRequest({ action: "move", kind: "map", target: "-1", ...identity }), /有效/);
  assert.throws(() => parseActionRequest({ action: "move", kind: "player", target: "夏", ...identity }), /目的地类型/);
  assert.throws(() => parseActionRequest({ action: "move", kind: "npc", target: "人\nkind=stop", ...identity }), /有效/);
  assert.throws(() => parseActionRequest({ action: "quest", questSelector: "0", ...identity }), /任务 ID/);
  assert.throws(() => parseActionRequest({ action: "quest", questSelector: "导游", questId: 123, ...identity }), /未知字段/);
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
  assert.deepEqual(quickJobReceipt({ ok: true, data: { status: "already_full", message: "无需补货。" } }),
    { confirmed: true, message: "无需补货。" });
  assert.deepEqual(quickJobReceipt({ ok: false, error: { code: "unknown", message: "尚未确认购买。" } }),
    { confirmed: false, message: "尚未确认购买。" });
});
