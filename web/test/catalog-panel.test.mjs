import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { formFixture, nodes } from "./form-fixture.mjs";

const row = {
  id: "dev/alpha", name: "alpha", status: "stopped", freshness: "historical", source: "client",
  characterId: 42, characterName: "小青", job: 0, level: 5, mapId: 123, channel: 2,
  observedAt: 1700000000000, channelAt: 1700000000000, skillsAt: 1690000000000, equipmentAt: null,
  skillsFreshness: "historical", equipmentFreshness: "unknown",
  skillsComplete: true, equipmentComplete: false, skills: [], equipment: [],
};
const result = (items, extra = {}) => ({ ok: true, items, total: items.length, unknownCount: 0, collectedAt: 1700000001000, ...extra });
const button = (tree, label) => nodes(tree, "button").find(node => node.props.children === label).props;

function panel(t) {
  const fixture = formFixture("catalog-panel");
  const selected = [];
  const requests = [];
  t.mock.method(globalThis, "fetch", (url, init) => new Promise(resolve => {
    assert.equal(init.cache, "no-store");
    const parsed = new URL(url, "https://example.org");
    assert.equal(parsed.pathname, "/api/workbenches/catalog");
    requests.push({ params: Object.fromEntries(parsed.searchParams), signal: init.signal,
      reply: async body => { resolve({ ok: body.ok, json: async () => body }); await setImmediate(); } });
  }));
  const render = () => fixture.render({ environment: "dev", roles: [row], onSelect: id => selected.push(id) });
  let cleanup;
  function load() {
    cleanup?.();
    render();
    cleanup = fixture.mountEffect();
    return requests.at(-1);
  }
  return { render, load, selected, click: label => button(render(), label).onClick() };
}

test("按编号和等级筛选并翻页，详情仅按名称查全量，选中原工作台", async t => {
  const page = panel(t);
  const initial = page.load();
  assert.deepEqual(initial.params, { environment: "dev", offset: "0", limit: "20" });
  const fields = { job: "0", minLevel: "1", maxLevel: "9", skillId: "100", equipmentId: "200" };
  const form = nodes(page.render(), "form")[0];
  assert.deepEqual(nodes(form, "input").map(node => node.props.name), Object.keys(fields));
  t.mock.method(globalThis, "FormData", function () { return new Map(Object.entries(fields)); });
  form.props.onSubmit({ preventDefault() {} });
  const search = page.load();
  assert.deepEqual(search.params, { ...initial.params, ...fields });
  await search.reply(result([row], { total: 21, unknownCount: 2 }));
  assert.match(JSON.stringify(page.render()), /2 个无法判断是否匹配/);
  page.click("下一页");
  const next = page.load();
  assert.deepEqual(next.params, { ...search.params, offset: "20" });
  await next.reply(result([row], { total: 21 }));
  nodes(page.render(), "button").find(node => JSON.stringify(node).includes("小青")).props.onClick();
  const detail = page.load();
  assert.deepEqual(detail.params, { environment: "dev", name: "alpha" });
  await detail.reply(result([{ ...row, skills: [{ id: 300, name: "跳跃", level: 1 }], equipment: [{ id: 401, name: null, slot: -11 }] }]));
  const text = JSON.stringify(page.render());
  for (const value of ["历史记录", "跳跃", "401", "未核对", "实例停止不代表账号空闲"]) assert.ok(text.includes(value));
  assert.doesNotMatch(text, /无装备/);
  page.click("选中工作台");
  assert.deepEqual(page.selected, [row.id]);
  page.click("返回列表");
  assert.deepEqual(page.load().params, next.params);
});

test("刷新立即隐藏旧档案，迟到的响应不覆盖新结果，失败可重试", async t => {
  const page = panel(t);
  const old = page.load();
  page.click("刷新档案");
  await page.load().reply(result([row]));
  assert.equal(old.signal.aborted, true);
  await old.reply(result([]));
  assert.match(JSON.stringify(page.render()), /小青/);
  page.click("刷新档案");
  assert.doesNotMatch(JSON.stringify(page.render()), /小青/);
  await page.load().reply({ ok: false, error: { message: "请登录" } });
  assert.equal(nodes(page.render(), "p").find(n => n.props.role === "alert").props.children, "请登录");
  page.click("刷新档案");
  await page.load().reply(result([]));
  assert.match(JSON.stringify(page.render()), /没有符合条件/);
});

test("档案入口随控制台切区，选中后收起面板并显示对应操作", async t => {
  const page = formFixture("dashboard");
  const workbenches = ["first", "alpha"].map(name => ({ id: `dev/${name}`, name, environment: "dev", running: false }));
  t.mock.method(globalThis, "fetch", async url => ({ ok: true, json: async () =>
    url === "/api/session" ? { authenticated: true, configured: true } : { workbenches } }));
  page.render();
  t.after(page.mountEffect(0));
  await setImmediate();
  const catalog = () => nodes(page.render(), "./catalog-panel");
  button(page.render(), "角色档案").onClick();
  assert.equal(catalog()[0].props.environment, "live");
  button(page.render(), "开发服").onClick();
  button(page.render(), "刷新列表").onClick();
  await setImmediate();
  assert.equal(catalog()[0].props.environment, "dev");
  assert.deepEqual(catalog()[0].props.roles, workbenches);
  catalog()[0].props.onSelect(row.id);
  assert.equal(catalog().length, 0);
  assert.equal(nodes(page.render(), "h1")[0].props.children, "alpha");
});
