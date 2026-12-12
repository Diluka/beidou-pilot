import assert from "node:assert/strict";
import test from "node:test";
import { parseMoveTargets, parsedMoveTargets, quickContext } from "../lib/quick-actions.ts";
import { formFixture, nodes } from "./form-fixture.mjs";

const { render, reset } = formFixture("hunt-form");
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
const props = { disabled: false, botReady: true, quick, targets: parseMoveTargets(scene) };
const submit = (form) => form.props.onSubmit({ preventDefault() {} });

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
    [{ botReady: false }, /等待新框架/], [{ targets: null }, /旧行为机器人/],
    [{ targets: parseMoveTargets({ ...scene, hunt_supported: undefined }) }, /重新构建客户端/],
    [{ quick: { ...quick, characterId: 23 } }, /不符/], [{ quick: { ...quick, mapId: 2 } }, /不符/],
  ]) {
    const form = render({ ...props, targets: parseMoveTargets({ ...scene, hunt: progress }), ...changes });
    assert.match(JSON.stringify(form), message);
    assert.doesNotMatch(JSON.stringify(form), /清理当前区域|开始全图狩猎/);
  }
  for (const changes of [{ disabled: true }, { quick: { ...quick, hp: 0 } }]) {
    assert.equal(nodes(render({ ...props, ...changes }), "button")[0].props.disabled, true);
  }
});

test("受理不代表出手；显示最新一轮的真实改道、战斗、等待、暂停与停止原因", () => {
  reset();
  const options = { ...props, acceptedId: "hunt1", submittedRun: "run" };
  const rebuilt = render({ ...options, quick: { ...quick, runId: "new-run" } });
  assert.doesNotMatch(JSON.stringify(rebuilt), /尚未读到进展/);
  assert.equal(nodes(rebuilt, "button")[0].props.disabled, false);
  const pending = render(options);
  assert.match(JSON.stringify(pending), /已受理.*尚未读到进展/);
  assert.doesNotMatch(JSON.stringify(pending), /已停止|已请求攻击|完成/);
  const previous = render({ ...options, targets: parseMoveTargets({ ...scene,
    hunt: { ...progress, request_id: "older", phase: "stopped" } }) });
  assert.doesNotMatch(JSON.stringify(previous), /狩猎已停止/);
  assert.equal(nodes(previous, "button")[0].props.disabled, true);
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
    ["stopped", "directive_unavailable", /已停止.*无法发布狩猎指令/], ["stopped", "character_changed", /已停止.*角色已变化/],
    ["stopped", "handler_error", /已停止.*狩猎指挥异常/], ["stopped", "executor_missing", /已停止.*执行器未就绪/],
    ["stopped", "hp_floor", /已停止.*停止下限.*开始全图狩猎/],
    ["stopped", "superseded", /已停止.*切换到新指令/],
  ]) {
    const targets = parsedMoveTargets(parseMoveTargets({ ...scene, mobs: [{ object_id: 7, label: "蓝蜗牛" }],
      hunt: { ...progress, phase, reason, x: -30, y: 100, platform: 5 } }));
    const text = JSON.stringify(render({ ...options, targets }));
    assert.match(text, message);
    assert.doesNotMatch(text, /击杀|另一轮/);
    if (phase !== "stopped") {
      assert.match(text, /上方「停止」/);
      assert.doesNotMatch(text, /开始全图狩猎/);
    }
  }
  const other = render({ ...options, targets: parseMoveTargets({ ...scene, hunt: { ...progress, request_id: "hunt2" } }) });
  assert.match(JSON.stringify(other), /另一轮狩猎/);
});
