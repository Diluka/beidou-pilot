import assert from "node:assert/strict";
import test from "node:test";
import { formFixture, nodes } from "./form-fixture.mjs";
import { actionSteps } from "../lib/workbenches.ts";
import { parseActionRequest, parseRole } from "../lib/contracts.ts";

const { render, reset } = formFixture("destination-form");
const maps = [
  { id: 200080200, name: "通天塔<20层>", region: "天空之城" },
  { id: 20001, name: "蘑菇村村民家", region: "小蜗牛" },
  { id: 30001, name: "蘑菇村村民家", region: "蜗牛花园" },
];

test("目的地输入：地图 ID、NPC 名称与地点名都映射到 quick move", () => {
  reset();
  const calls = [];
  const props = { disabled: false, run: (...args) => calls.push(args) };
  let form = render(props);
  assert.equal(form.props.children[0].props.value, "map");
  assert.equal(form.props.children[2].props.disabled, true);
  form.props.children[1].props.onChange({ target: { value: "100000000" } });
  form = render(props);
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls, [["map", "100000000"]]);

  reset();
  form = render(props);
  form.props.children[0].props.onChange({ target: { value: "npc" } });
  form = render(props);
  form.props.children[1].props.onChange({ target: { value: " 导师 " } });
  form = render(props);
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls[1], ["npc", "导师"]);

  reset();
  form = render(props);
  form.props.children[0].props.onChange({ target: { value: "point" } });
  form = render(props);
  form.props.children[1].props.onChange({ target: { value: "安全地段" } });
  form = render(props);
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls[2], ["point", "安全地段"]);
});

test("同名地图按地区和 ID 区分，鼠标和键盘选择只填写目标，改写、切换类型不沿用旧值", async (t) => {
  reset();
  t.mock.method(globalThis, "fetch", async (url) => {
    assert.equal(url, "/api/maps");
    return Response.json({ maps });
  });
  const calls = [];
  const props = { disabled: false, run: (kind, target) => {
    const action = parseActionRequest({ action: "move", kind, target });
    calls.push(actionSteps(parseRole("dev", "demo"), action).steps[0].arguments);
  } };
  const input = () => nodes(render(props), "input")[0].props;
  const change = value => input().onChange({ target: { value } });
  const key = (key, isComposing = false) => input().onKeyDown({ key, nativeEvent: { isComposing }, preventDefault() {} });
  const submit = () => render(props).props.onSubmit({ preventDefault() {} });
  await input().onFocus();
  change("蘑菇村村民家");
  const options = nodes(render(props), "li");
  assert.equal(options.length, 2);
  assert.match(JSON.stringify(options[1]), /30001.*蜗牛花园/);
  assert.equal(nodes(render(props), "button")[0].props.disabled, true);
  submit();
  options[1].props.onClick();
  assert.equal(input()["aria-expanded"], false);
  assert.equal(calls.length, 0);
  submit();
  assert.deepEqual(calls, [["dev/demo", "quick", "move", "map", "30001"]]);
  change("通天塔20");
  submit();
  assert.equal(calls.length, 1);
  key("ArrowDown");
  assert.equal(input()["aria-activedescendant"], "picker-200080200");
  key("Enter", true);
  assert.equal(input().value, "通天塔20");
  key("Escape");
  assert.equal(input()["aria-expanded"], false);
  key("ArrowDown");
  key("Enter");
  assert.equal(calls.length, 1);
  assert.equal(input().value, "通天塔<20层>");
  submit();
  assert.deepEqual(calls[1], ["dev/demo", "quick", "move", "map", "200080200"]);
  nodes(render(props), "select")[0].props.onChange({ target: { value: "npc" } });
  assert.equal(input().value, "");
  submit();
  assert.equal(calls.length, 2);
});

test("地图资料失败、中文输入法组合和禁用状态不会误提交，仍可直接输入未收录编号", async (t) => {
  reset();
  t.mock.method(globalThis, "fetch", async () => new Response(null, { status: 503 }));
  const calls = [];
  const props = { disabled: false, run: (...args) => calls.push(args) };
  const input = () => nodes(render(props), "input")[0].props;
  const submit = () => render(props).props.onSubmit({ preventDefault() {} });
  await input().onFocus();
  for (const value of ["", "0", "1234567890", "地图", "5e4", "-50"]) {
    input().onChange({ target: { value } });
    submit();
  }
  assert.match(JSON.stringify(render(props)), /地图目录暂不可用/);
  input().onCompositionStart();
  input().onChange({ target: { value: " 123456789 " } });
  submit();
  input().onCompositionEnd();
  render({ ...props, disabled: true }).props.onSubmit({ preventDefault() {} });
  assert.equal(calls.length, 0);
  submit();
  assert.deepEqual(calls, [["map", "123456789"]]);
});
