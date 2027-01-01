import assert from "node:assert/strict";
import test from "node:test";
import { currentGoal, parseMoveTargets, parsedMoveTargets, quickContext } from "../lib/quick-actions.ts";
import { formFixture, nodes } from "./form-fixture.mjs";

const { render: form, reset } = formFixture("hunt-form");
const panel = formFixture("goal-panel");
function resolve({ quick, targets, botReady, acceptedId, submittedRun, previousId }) {
  return currentGoal(quick, botReady ? targets : null, submittedRun === quick.runId ? acceptedId : undefined, previousId);
}
const render = form;
function renderGoal(props) {
  return panel.render({ goal: resolve(props), ready: props.botReady });
}
const scene = {
  character_id: 22, map_id: 1, platforms: [], hunt_supported: true,
  skills: [{ id: 4001344, name: "双飞斩", level: 16 }], auto_skill_id: 4001344,
};
const quick = quickContext({ ok: true, data: {
  running: true, stage: "IN_GAME", run_id: "run", instance_id: "instance", map_id: 1,
  character: { id: 22, hp: 100 }, native_values_valid: true,
} });
const progress = { request_id: "hunt1", phase: "fight", version: 1, count: 2, attacks: 3, hits: 2,
  target_id: 7, skill_id: 4001344, hp_floor: 0.3, avoid_damage: false };
const props = { disabled: false, botReady: true, quick, targets: parseMoveTargets(scene),
  selection: { control: null, valid: true, preference: {} } };
const submit = (form) => form.props.onSubmit({ preventDefault() {} });

test("交接时的狩猎绑定点击时显示的地图，不随主控切到落点地图", () => {
  reset();
  const calls = [];
  const card = form({ ...props, targets: null, handoff: true, botReady: false, run: value => calls.push(value) });
  const button = nodes(card, "button")[0];
  assert.equal(button.props.disabled, false);
  button.props.onClick();
  assert.deepEqual(calls, [{ mapId: 1 }]);
});

const single = { id: 1001004, name: "强力攻击", level: 12, kind: "single" };
const area = { id: 1001005, name: "群体攻击", level: 10, kind: "area" };
const loadout = { ...scene, hunt_loadout_supported: true, skills: [single, area],
  auto_skill_id: single.id, auto_area_skill_id: area.id };
const choose = (form, index, id) => nodes(form, "select")[index].props.onChange({ target: { value: String(id) } });

test("狩猎分别展示单体和群攻，留空自动双选，手选时绝不补另一项", () => {
  reset();
  const calls = [];
  const options = { ...props, targets: parsedMoveTargets(parseMoveTargets(loadout)), run: (value) => calls.push(value) };
  const initial = render(options);
  const [first, second] = nodes(initial, "select");
  assert.match(JSON.stringify(first), /自动选择 · 强力攻击/);
  assert.doesNotMatch(JSON.stringify(first), /群体攻击/);
  assert.match(JSON.stringify(second), /自动选择 · 群体攻击/);
  assert.doesNotMatch(JSON.stringify(second), /强力攻击/);
  submit(initial);
  choose(initial, 1, area.id);
  const areaOnly = render(options);
  assert.match(JSON.stringify(nodes(areaOnly, "select")[0]), /不使用/);
  assert.match(JSON.stringify(nodes(areaOnly, "select")[1]), /自动选择 · 群体攻击/);
  submit(areaOnly);
  choose(areaOnly, 0, single.id);
  submit(render(options));
  choose(render(options), 1, "");
  const singleOnly = render(options);
  assert.doesNotMatch(JSON.stringify(nodes(singleOnly, "select")[1]), /自动选择/);
  submit(singleOnly);
  choose(singleOnly, 0, "");
  submit(render(options));
  assert.deepEqual(calls, [
    { avoidDamage: true }, { avoidDamage: true, areaSkillId: area.id },
    { avoidDamage: true, skillId: single.id, areaSkillId: area.id },
    { avoidDamage: true, skillId: single.id }, { avoidDamage: true },
  ]);
});

test("只有群攻或只有单体时也能自动开始；缺资源可等，失效的手选技能不静默替换", () => {
  reset();
  const calls = [];
  const view = (changes = {}) => render({ ...props, targets: parseMoveTargets({ ...loadout, ...changes }),
    run: (value) => calls.push(value) });
  const onlyArea = { auto_skill_id: undefined, combat_unavailable: "no_attack_skill", skills: [area] };
  const auto = view(onlyArea);
  assert.equal(nodes(auto, "button")[0].props.disabled, false);
  assert.doesNotMatch(JSON.stringify(auto), /未学会/);
  submit(auto);
  submit(view({ auto_area_skill_id: undefined, skills: [single] }));
  const neither = view({ ...onlyArea, auto_area_skill_id: undefined, skills: [] });
  assert.equal(nodes(neither, "button")[0].props.disabled, true);
  submit(neither);
  const lowMp = { ...onlyArea, auto_area_skill_id: undefined, skills: [{ ...area, unavailable_reason: "mp_insufficient" }] };
  assert.match(JSON.stringify(view(lowMp)), /等待资源恢复/);
  choose(auto, 1, area.id);
  const manual = view(lowMp);
  assert.equal(nodes(nodes(manual, "select")[1], "option")[1].props.disabled, false);
  submit(manual);
  choose(manual, 0, single.id);
  submit(view({ skills: [single, ...lowMp.skills], auto_area_skill_id: undefined }));
  for (const skills of [[single], [single, { ...area, kind: "single" }],
    [single, { ...area, unavailable_reason: "weapon_mismatch" }],
    [{ ...single, unavailable_reason: "skill_kind_mismatch" }, ...lowMp.skills]]) {
    const form = view({ skills });
    assert.equal(nodes(form, "button")[0].props.disabled, true);
    submit(form);
  }
  assert.deepEqual(calls, [{ avoidDamage: true }, { avoidDamage: true }, { avoidDamage: true, areaSkillId: area.id },
    { avoidDamage: true, skillId: single.id, areaSkillId: area.id }]);
});

test("按自定义 HP 下限提交群攻以便复核；回到旧客户端时只提供一个技能栏", () => {
  reset();
  const calls = [];
  const run = (value) => calls.push(value);
  const targets = parseMoveTargets({ ...loadout, auto_area_skill_id: undefined,
    skills: [single, { ...area, unavailable_reason: "hp_floor" }] });
  const initial = render({ ...props, targets, run });
  assert.match(JSON.stringify(initial), /按默认 HP 下限暂不可用/);
  choose(initial, 1, area.id);
  nodes(initial, "input")[0].props.onChange({ target: { value: "0.15" } });
  submit(render({ ...props, targets, run }));
  const singleSlot = render({ ...props, run });
  assert.equal(nodes(singleSlot, "select").length, 1);
  assert.doesNotMatch(JSON.stringify(singleSlot), /群攻技能|不使用/);
  submit(singleSlot);
  assert.deepEqual(calls, [{ avoidDamage: true, areaSkillId: area.id, hpFloor: 0.15 }, { avoidDamage: true, hpFloor: 0.15 }]);
});

test("只按实际狩猎进度展示当前战术，不推测未报告的行为", () => {
  reset();
  for (const [tactic, label] of [["single", "单体攻击"], ["area", "群体攻击"], ["jump_throw", "跳镖"],
    ["cross_platform", "跨台攻击"], ["spacing", "拉开距离"], [undefined, null], ["future", null]]) {
    const targets = parseMoveTargets({ ...loadout, hunt: { ...progress, skill_id: area.id, tactic } });
    const text = JSON.stringify(renderGoal({ ...props, targets }));
    assert.match(text, /群体攻击.*已请求攻击/);
    if (label) assert.ok(text.includes(`策略：${label}`));
    else assert.doesNotMatch(text, /策略：/);
  }
});

test("默认一键开始，无需已见活怪；可手选技能、设下限和关闭沿途防御", () => {
  reset();
  const calls = [];
  const options = { ...props, run: (value) => calls.push(value) };
  let form = render(options);
  assert.match(JSON.stringify(form), /自动选择 · 双飞斩.*开始全图狩猎/);
  submit(form);
  nodes(form, "select")[0].props.onChange({ target: { value: "4001344" } });
  nodes(form, "input")[0].props.onChange({ target: { value: "0.5" } });
  nodes(form, "input")[1].props.onChange({ target: { checked: false } });
  submit(render(options));
  assert.deepEqual(calls, [{ avoidDamage: true }, { skillId: 4001344, hpFloor: 0.5, avoidDamage: false }]);
  for (const value of ["-1", "1.1", "x"]) {
    nodes(form, "input")[0].props.onChange({ target: { value } });
    form = render(options);
    assert.equal(nodes(form, "button")[0].props.disabled, true);
    submit(form);
  }
  nodes(form, "input")[0].props.onChange({ target: { value: "" } });
  form = render({ ...options, targets: parseMoveTargets({ ...scene, skills: [] }) });
  assert.match(JSON.stringify(form), /请改为自动选择/);
  submit(form);
  assert.equal(calls.length, 2);
});

test("自动选技可等待临时资源恢复，仍需先学会可用技能", () => {
  reset();
  for (const reason of ["mp_insufficient", "projectile_ammo_unverified", "no_attack_skill"]) {
    const targets = parseMoveTargets({ ...scene, auto_skill_id: undefined, combat_unavailable: reason });
    const form = render({ ...props, targets });
    assert.equal(nodes(form, "button")[0].props.disabled, reason === "no_attack_skill");
    assert.match(JSON.stringify(form), reason === "no_attack_skill" ? /未学会/ : /等待资源恢复/);
  }
});

test("未就绪、旧版、角色或地图不匹配时，不显示残留进度，也不发起新狩猎", () => {
  reset();
  for (const [changes, message] of [
    [{ botReady: false }, /等待机器人就绪/], [{ targets: null }, /发布当前地图/],
    [{ targets: parseMoveTargets({ ...scene, hunt_supported: undefined }) }, /重新构建客户端/],
    [{ quick: { ...quick, characterId: 23 } }, /不符/], [{ quick: { ...quick, mapId: 2 } }, /不符/],
  ]) {
    const form = render({ ...props, targets: parseMoveTargets({ ...scene, hunt: progress }), ...changes });
    assert.match(JSON.stringify(form), message);
    assert.doesNotMatch(JSON.stringify(form), /清理当前区域|开始全图狩猎/);
    assert.doesNotMatch(JSON.stringify(renderGoal({ ...props, targets: parseMoveTargets({ ...scene, hunt: progress }), ...changes })), /清理当前区域/);
  }
  for (const changes of [{ disabled: true }, { quick: { ...quick, hp: 0 } }]) {
    assert.equal(nodes(render({ ...props, ...changes }), "button")[0].props.disabled, true);
  }
});

test("受理不代表出手；显示最新一轮的真实改道、战斗、等待、暂停与停止原因", () => {
  reset();
  const options = { ...props, acceptedId: "hunt1", submittedRun: "run", previousId: "older" };
  const rebuilt = render({ ...options, quick: { ...quick, runId: "new-run" } });
  assert.doesNotMatch(JSON.stringify(renderGoal({ ...options, quick: { ...quick, runId: "new-run" } })), /尚未读到进展/);
  assert.equal(nodes(rebuilt, "button")[0].props.disabled, false);
  const pending = renderGoal(options);
  assert.match(JSON.stringify(pending), /已受理.*尚未读到进展/);
  assert.doesNotMatch(JSON.stringify(pending), /已停止|已请求攻击|完成/);
  for (const phase of ["stopped", "paused"]) {
    const old = { ...options, targets: parseMoveTargets({ ...scene,
      hunt: { ...progress, request_id: "older", phase, reason: "progress_stale" } }) };
    const text = JSON.stringify(renderGoal(old));
    assert.match(text, /已受理.*尚未读到进展/);
    assert.doesNotMatch(text, /暂停|已请求攻击|已停止/);
    assert.equal(nodes(render(old), "button")[0].props.disabled, false);
  }
  for (const [phase, reason, message] of [
    ["starting", "", /准备狩猎/],
    ["travel", "field_moved", /已调整接战位置/],
    ["travel", "better_field", /前往下一群.*改道.*平台 5.*目标区域 2 只.*目的地 \(-30, 100\).*只赶路/],
    ["fight", "nearby", /清理当前区域.*区内可选 2 只.*双飞斩.*蓝蜗牛.*已请求攻击.*3.*观察到目标掉血.*2/],
    ["wait", "no_candidates", /等待目标.*暂时没有/], ["scout", "scouting", /探查刷怪点/],
    ["wait", "no_monsters", /暂未看到活怪.*等待刷新/],
    ["wait", "no_reachable_field", /看得到怪物.*没有可到达的攻击位置/],
    ["paused", "mp_insufficient", /暂停.*魔力不足/], ["paused", "monsters_incomplete", /暂停.*怪物信息未读全/],
    ["paused", "movement_priority", /暂停.*等待当前移动结束/], ["paused", "terrain_unavailable", /暂停.*地形信息/],
    ["paused", "progress_stale", /狩猎暂停.*尚未收到最新狩猎进度/],
    ["paused", "executor_recheck", /狩猎暂停.*等待移动和战斗重新确认/],
    ["observing", "slow_updates", /更新较慢.*暂时无法确认当前动作/],
    ["stopped", "directive_unavailable", /已停止.*无法发布狩猎指令/], ["stopped", "character_changed", /已停止.*角色已变化/],
    ["stopped", "handler_error", /已停止.*狩猎指挥异常/], ["stopped", "executor_missing", /已停止.*执行器未就绪/],
    ["stopped", "hp_floor", /上次目标.*已停止.*停止下限/],
    ["stopped", "superseded", /已停止.*切换到新指令/],
  ]) {
    const targets = parsedMoveTargets(parseMoveTargets({ ...scene, mobs: [{ object_id: 7, label: "蓝蜗牛" }],
      hunt: { ...progress, phase, reason, x: -30, y: 100, platform: 5 } }));
    const text = JSON.stringify(renderGoal({ ...options, targets }));
    assert.match(text, message);
    assert.doesNotMatch(text, /击杀|另一轮/);
    if (reason === "progress_stale" || reason === "executor_recheck" || reason === "slow_updates") {
      assert.doesNotMatch(text, /准备狩猎|已停止|平台 5|蓝蜗牛|已请求攻击/);
    }
    const controls = JSON.stringify(render({ ...options, targets }));
    assert.doesNotMatch(controls, /已请求攻击|指令版本|平台 5/);
    assert.match(controls, /开始全图狩猎/);
    assert.equal(nodes(render({ ...options, targets }), "button")[0].props.disabled, false);
  }
  const other = renderGoal({ ...options, targets: parseMoveTargets({ ...scene, hunt: { ...progress, request_id: "hunt2" } }) });
  assert.match(JSON.stringify(other), /清理当前区域.*已请求攻击/);
  assert.doesNotMatch(JSON.stringify(other), /另一轮狩猎|hint warning|尚未读到进展|准备狩猎/);
  const stopped = { ...options, targets: parseMoveTargets({ ...scene,
    hunt: { ...progress, request_id: "resumed-hunt-2", phase: "stopped", reason: "executor_missing" } }) };
  assert.match(JSON.stringify(renderGoal(stopped)), /上次目标.*已停止.*执行器未就绪/);
  assert.doesNotMatch(JSON.stringify(renderGoal(stopped)), /另一轮狩猎|hint warning/);
  assert.equal(nodes(render(stopped), "button")[0].props.disabled, false);
});
