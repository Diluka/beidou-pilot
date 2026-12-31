import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import path from "node:path";
import test, { type TestContext } from "node:test";
import { fileURLToPath } from "node:url";
import { collectCatalog } from "../lib/catalog/collector.ts";
import { managementSettings } from "../lib/bot-state.ts";
import { queryCatalog, DETAIL_MS, POLL_MS } from "../lib/catalog/query.ts";
import type { WorkbenchEnvironment, WorkbenchSummary } from "../lib/contracts.ts";
import { mainCheckout } from "../lib/processes.ts";
import { clientCharacterId } from "../lib/workbench-config.ts";

function fixture(t: TestContext) {
  const parent = fileURLToPath(new URL("../../tmp/", import.meta.url));
  mkdirSync(parent, { recursive: true });
  const root = mkdtempSync(path.join(parent, "catalog-"));
  const previous = process.env;
  process.env = { ...previous, BEIDOU_REPOSITORY_ROOT: root, BEIDOU_WEB_SESSION_FILE: path.join(root, "state/sessions.json") };
  t.after(() => {
    process.env = previous;
    rmSync(root, { recursive: true, force: true });
  });
  function client(name: string, environment: WorkbenchEnvironment = "dev") {
    const id = `${environment}/${name}`;
    const role: WorkbenchSummary = { name, id, environment, status: "running", running: true,
      containerId: "container", dockerState: "running", error: null };
    const directory = path.join(root, "private/workbenches", id);
    const account = path.join(directory, "config.yml");
    const runtime = path.join(directory, "runtime/default");
    mkdirSync(runtime, { recursive: true });
    writeFileSync(account, "account:\n  username: private-user\n  password: private-password\n  character_id: 7\n", { mode: 0o600 });
    function publish({ run = "run1", actor = "弓手", level = 41, cid = 7, time = Date.now(), ready = true } = {}) {
      const bridge = path.join(runtime, run, "runtime/bridge");
      mkdirSync(bridge, { recursive: true });
      writeFileSync(path.join(runtime, "host.json"), JSON.stringify({ run_id: run, container_id: "container", character_id: cid }));
      writeFileSync(path.join(bridge, "state.json"), JSON.stringify({ run_id: run, instance_id: "instance", ready,
        character: { id: cid, name: actor, job: 310, level }, observed_at_ms: time, map_id: 0 }));
    }
    publish();
    const stopped: WorkbenchSummary = { ...role, running: false, status: "stopped", containerId: null, dockerState: null };
    return { role, stopped, directory, account, publish };
  }
  return { root, client };
}

function details() {
  return {
    checkedAt: Date.now(),
    facts: { character_id: 7, name: "弓手",
      skills: { complete: true, items: [{ id: 1001, name: null, level: 2 }] },
      equipment: { complete: false, items: [{ id: 1002001, name: "帽子", slot: -1 }] } },
    stage: { stage: "IN_GAME" as const, character: { id: 7 }, client: { run_id: "run1" }, instance_id: "instance", channel: 2 },
  };
}
const read = async () => details();
const missing = async () => ({ checkedAt: Date.now(), facts: undefined, stage: undefined });
const dev = { environment: "dev" } as const;

test("按分区、职业、等级和已学技能筛选；列表不展开无关条目，未知不算不满足", async t => {
  const { root, client } = fixture(t);
  const a = client("alpha"), b = client("beta"), other = client("alpha", "live");
  b.publish({ cid: 8 });
  other.publish({ level: 50 });
  const roles = [b.role, other.role, a.role];
  const calls: string[] = [];
  await collectCatalog(root, "dev", roles, async id => { calls.push(id); return details(); });
  await collectCatalog(root, "live", roles, read);
  assert.deepEqual(calls, ["dev/alpha"]);
  const results = await queryCatalog({ ...dev, job: 310, minLevel: 41, maxLevel: 41, skillId: 1001, equipmentId: 1002001 });
  assert.equal(results.total, 1);
  assert.equal(results.unknownCount, 1);
  assert.equal(results.items[0].channel, 2);
  assert.equal(results.items[0].skills[0].level, 2);
  assert.equal(results.items[0].equipment[0].slot, -1);
  assert.doesNotMatch(JSON.stringify(results), /private-|container|config.yml|run1/);
  assert.equal((await queryCatalog({ environment: "live", name: "alpha" })).items[0].level, 50);
  assert.equal((await queryCatalog({ ...dev, skillId: 2000 })).unknownCount, 1);
  assert.equal((await queryCatalog({ ...dev, equipmentId: 42 })).unknownCount, 2);
  assert.equal((await queryCatalog({ ...dev, equipmentId: 42, minLevel: 42 })).unknownCount, 1);
  assert.equal((await queryCatalog({ ...dev, offset: 1, limit: 1 })).items[0].name, "beta");
  assert.deepEqual((await queryCatalog(dev)).items[0].skills, []);
  assert.equal((await queryCatalog({ ...dev, name: "alpha" })).items[0].skills.length, 1);
});

test("更改托管不影响在线和离线档案，同名同 CID 的重建工作台不继承旧读数", async t => {
  const { root, client } = fixture(t);
  execFileSync("git", ["init", "-q"], { cwd: root });
  const a = client("alpha");
  const detail = async () => (await queryCatalog({ ...dev, name: "alpha" })).items[0];
  await collectCatalog(root, "dev", [a.role], read);
  const before = await detail();
  const initial = await managementSettings(a.role);
  const saved = await managementSettings(a.role, { ...initial, enabled: ["hunt"] });
  assert.deepEqual(await detail(), before);
  a.publish({ level: 43 });
  await collectCatalog(root, "dev", [a.role], async () => assert.fail("同一角色不应丢失已采集的详情"));
  const online = await detail();
  assert.equal(online.level, 43);
  assert.equal(online.freshness, "current");
  assert.deepEqual(online.skills, before.skills);
  await collectCatalog(root, "dev", [a.stopped], missing);
  const history = await detail();
  rmSync(path.join(a.directory, "runtime/default/host.json"));
  await managementSettings(a.role, { ...saved, enabled: [] });
  assert.deepEqual(await detail(), history);
  await collectCatalog(root, "dev", [a.stopped], missing);
  assert.deepEqual(await detail(), history);
  renameSync(a.directory, `${a.directory}-archived`);
  const rebuilt = client("alpha");
  assert.equal(await detail(), undefined);
  await collectCatalog(root, "dev", [rebuilt.stopped], missing);
  assert.deepEqual((await detail()).skills, []);
});

test("已核对的绑定和无效配置均按文件版本缓存，重复采集和查询不调用 Python", async t => {
  const { root, client } = fixture(t);
  const a = client("a"), b = client("b"), c = client("c");
  writeFileSync(b.account, "account: {}\n");
  writeFileSync(c.account, "account: {username: unbound}\n");
  const roles = [a.role, b.role, c.role];
  await collectCatalog(root, "dev", roles, read);
  // 档案对损坏和待绑定配置都没有编号，客户端服务须先核实两者的区别。
  assert.equal(await clientCharacterId(b.directory), undefined);
  assert.equal(await clientCharacterId(c.directory), null);
  process.env.PATH = root;
  assert.equal(await clientCharacterId(a.directory), 7);
  assert.equal(await clientCharacterId(b.directory), undefined);
  assert.equal(await clientCharacterId(c.directory), null);
  await collectCatalog(root, "dev", roles, read);
  assert.deepEqual((await queryCatalog(dev)).items.map(row => row.characterId), [7, null, null]);
});

test("关闭后从磁盘查询历史，补采停机期间更新的运行", async t => {
  const { root, client } = fixture(t);
  const a = client("alpha");
  await collectCatalog(root, "dev", [a.role], read);
  const before = (await queryCatalog({ ...dev, name: "alpha" })).items[0];
  const inactive = async () => collectCatalog(root, "dev", [a.stopped], async () => assert.fail("不能进入离线实例"));
  await inactive();
  assert.deepEqual((await queryCatalog({ ...dev, name: "alpha" })).items[0], { ...before, status: "stopped", freshness: "historical",
    skillsFreshness: "historical", equipmentFreshness: "historical" });
  a.publish({ run: "run2", level: 42 });
  await inactive();
  const history = (await queryCatalog(dev)).items[0];
  assert.equal(history.level, 42);
  assert.equal(history.channel, null);
  assert.equal(history.freshness, "historical");
  assert.equal((await queryCatalog({ ...dev, skillId: 1001 })).unknownCount, 1);
});

test("旧读数不属于复用编号的新人物、换绑或归档后重建的同名工作台", async t => {
  const { root, client } = fixture(t);
  const a = client("alpha");
  await collectCatalog(root, "dev", [a.role], read);
  a.publish({ actor: "新手", run: "other" });
  await collectCatalog(root, "dev", [a.role], missing);
  assert.equal((await queryCatalog(dev)).items[0].characterName, "新手");
  assert.equal((await queryCatalog({ ...dev, skillId: 1001 })).total, 0);
  assert.equal((await queryCatalog({ ...dev, equipmentId: 1002001 })).unknownCount, 1);
  renameSync(a.account, `${a.account}.old`);
  writeFileSync(a.account, "account: {username: changed, character_id: 999}\n", { mode: 0o600 });
  assert.equal((await queryCatalog(dev)).total, 0);
  await collectCatalog(root, "dev", [a.role], read);
  assert.equal((await queryCatalog(dev)).items[0].characterId, null);
  renameSync(a.directory, `${a.directory}-archived`);
  assert.equal((await queryCatalog(dev)).total, 0);
  client("alpha");
  assert.equal((await queryCatalog(dev)).total, 0);
  await collectCatalog(root, "dev", [], read);
  assert.equal((await queryCatalog(dev)).total, 0);
});

test("慢查询期间身份改变或两端掉线仍轮转，过期和失败不刷新事实", async t => {
  const { root, client } = fixture(t);
  let now = Date.now();
  t.mock.method(Date, "now", () => now);
  const clients = [client("a"), client("b"), client("c")];
  const roles = clients.map(c => c.role);
  const calls: string[] = [];
  await collectCatalog(root, "dev", roles, async id => {
    calls.push(id);
    clients.find(c => c.role.id === id)!.publish({ ready: false });
    return details();
  });
  for (const c of clients) c.publish();
  await collectCatalog(root, "dev", roles, async id => { calls.push(id); return details(); });
  assert.deepEqual(calls, ["dev/a", "dev/b", "dev/c"]);
  assert.equal((await queryCatalog({ ...dev, skillId: 1001 })).total, 1);
  now += DETAIL_MS + 1;
  clients[2].publish();
  await collectCatalog(root, "dev", roles, missing);
  const c = (await queryCatalog({ ...dev, name: "c" })).items[0];
  assert.equal(c.freshness, "current");
  assert.equal(c.skillsFreshness, "historical");
  assert.equal((await queryCatalog({ ...dev, name: "c", skillId: 1002 })).unknownCount, 1);
  now += 4 * POLL_MS;
  assert.equal((await queryCatalog({ ...dev, name: "c" })).items[0].status, "unknown");
  assert.equal((await queryCatalog({ ...dev, name: "c" })).items[0].freshness, "historical");
});

test("链接工作树使用主检出；不接受链接账号、其他容器和采集中途换绑", async t => {
  const { root, client } = fixture(t);
  execFileSync("git", ["init", "-q"], { cwd: root });
  const linked = path.join(root, "linked");
  execFileSync("git", ["worktree", "add", "-q", "--orphan", linked], { cwd: root });
  process.env.BEIDOU_REPOSITORY_ROOT = linked;
  assert.equal(await mainCheckout(), root);
  const a = client("a"), b = client("b"), c = client("c");
  renameSync(a.account, `${a.account}.saved`);
  symlinkSync(`${a.account}.saved`, a.account);
  b.role.containerId = "wrong";
  await collectCatalog(root, "dev", [a.role, b.role, c.role], async id => {
    assert.equal(id, "dev/c");
    renameSync(c.account, `${c.account}.saved`);
    writeFileSync(c.account, "account: {username: changed, character_id: 9}\n", { mode: 0o600 });
    return details();
  });
  assert.equal((await queryCatalog({ ...dev, skillId: 1001 })).unknownCount, 3);
});
