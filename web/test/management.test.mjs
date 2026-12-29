import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { formFixture, nodes } from "./form-fixture.mjs";
import { needsRoute, presets, presetName } from "../lib/management.ts";

test("仅狩猎不需要路线，全权托管包括装备、宠物与消费，自定义可只补货", () => {
  assert.deepEqual(presets.仅狩猎, ["hunt", "potions", "buffs"]);
  assert.equal(needsRoute([...presets.仅狩猎, "ap"]), false);
  assert.equal(needsRoute(presets.自动练级), true);
  assert.equal(presetName([...presets.仅狩猎, "restock"]), "自定义");
  for (const key of ["pet_buy", "cash", "buy_equipment", "equip", "sell_items", "sell_equipment", "buff_items"]) {
    assert.ok(presets.全权托管.includes(key));
    assert.ok(!presets.自动练级.includes(key));
  }
});

test("全权托管开启指导书兑换和消耗栏扩容，均可单独关闭", async t => {
  const panel = formFixture("management-panel");
  const render = () => panel.render({ endpoint: "/api/workbenches/dev/test", running: false });
  let settings = { enabled: presets.全权托管, targetJob: 112 };
  t.mock.method(globalThis, "fetch", async (_, init) => {
    if (init.method === "POST") settings = JSON.parse(init.body);
    return { ok: true, json: async () => ({ ok: true, settings }) };
  });
  render();
  t.after(panel.mountEffect());
  await setImmediate();
  for (const [key, title] of [["manuals", "兑换北斗卫星指导书"], ["expand", "用点券扩充消耗栏"]]) {
    assert.ok(presets.全权托管.includes(key));
    assert.ok(!presets.仅狩猎.includes(key) && !presets.自动练级.includes(key));
    const input = nodes(render(), "label").find(node => node.props.children[1] === title).props.children[0];
    assert.equal(input.props.checked, true);
    input.props.onChange({ target: { checked: false } });
    const before = settings.enabled;
    nodes(render(), "button").find(node => node.props.children === "保存托管设置").props.onClick();
    await setImmediate();
    assert.deepEqual(settings.enabled, before.filter(item => item !== key));
    assert.equal(presetName(settings.enabled), "自定义");
  }
});

test("保存不冒充已应用，按主控心跳核对当前预设和技能", async t => {
  const panel = formFixture("management-panel");
  const endpoint = "/api/workbenches/dev/test";
  const bot = { ready: true, management: "hunt:0" };
  const render = () => panel.render({ endpoint, running: true, bot, targets: {
    huntLoadoutSupported: true, skills: [{ id: 1, name: "弩箭", level: 1, unavailableReason: "weapon_mismatch" }],
  } });
  t.mock.method(globalThis, "fetch", async (url, init) => {
    assert.equal(url, `${endpoint}/management`);
    if (init.method === "POST") assert.deepEqual(JSON.parse(init.body), { enabled: presets.仅狩猎, targetJob: null });
    const enabled = init.method ? presets.仅狩猎 : ["hunt"];
    const revision = init.method ? `${enabled}:0:abcdef0123456789` : `${enabled}:0`;
    return { ok: true, json: async () => ({ ok: true, settings: { enabled, targetJob: null, revision } }) };
  });
  render();
  t.after(panel.mountEffect());
  await setImmediate();
  const click = label => nodes(render(), "button").find(({ props }) => props.children === label).props.onClick();
  click("仅狩猎");
  click("保存托管设置");
  await setImmediate();
  assert.match(JSON.stringify(render()), /等待主控确认/);
  bot.management = "hunt,potions,buffs:0:0123456789abcdef";
  assert.match(JSON.stringify(render()), /等待主控确认/);
  bot.management = "hunt,potions,buffs:0:abcdef0123456789";
  assert.match(JSON.stringify(render()), /已生效/);
  assert.match(JSON.stringify(render()), /角色条件不满足/);
  bot.ready = false;
  assert.doesNotMatch(JSON.stringify(render()), /已生效/);
});
