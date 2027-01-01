import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import path from "node:path";
import test, { type TestContext } from "node:test";
import { fileURLToPath } from "node:url";
import { NextRequest } from "next/server.js";
import { POST } from "../app/api/workbenches/route.ts";
import { POST as maintain } from "../app/api/workbenches/[environment]/[name]/maintenance/route.ts";
import { startJob, withMaintenance } from "../lib/jobs.ts";
import { managementSettings } from "../lib/bot-state.ts";
import { login, sessionCookie } from "../lib/auth.ts";

const origin = "https://console.example";
const binding = { environment: "dev", name: "probe-1", username: "test-user", password: " private-text ", characterId: 42 };
const role = { environment: "dev", name: "probe-1", id: "dev/probe-1" } as const;

function config(directory: string) {
  return JSON.parse(execFileSync("python3", ["-B", "-c", "import json,sys,yaml;json.dump(yaml.safe_load(sys.stdin),sys.stdout)"], {
    input: readFileSync(path.join(directory, "config.yml")), encoding: "utf8",
  })) as unknown;
}

function fixture(t: TestContext) {
  const parent = fileURLToPath(new URL("../../tmp/", import.meta.url));
  mkdirSync(parent, { recursive: true });
  const root = mkdtempSync(path.join(parent, "web-create-"));
  const previous = process.env;
  process.env = { ...previous, BEIDOU_REPOSITORY_ROOT: root, BEIDOU_WEB_TOKEN: "test-token" };
  delete process.env.BEIDOU_WEB_TOKEN_FILE;
  delete process.env.BEIDOU_WEB_SESSION_FILE;
  delete process.env.GIT_DIR;
  delete process.env.GIT_COMMON_DIR;
  mkdirSync(path.join(root, "workbenches"));
  const workbench = path.join(root, "workbenches/workbench");
  writeFileSync(workbench, "#!/bin/sh\nprintf '%s' '{\"ok\":true,\"data\":{\"workbenches\":[{\"id\":\"dev/probe-1\",\"environment\":\"dev\",\"name\":\"probe-1\",\"status\":\"stopped\",\"running\":false,\"error\":null,\"container_id\":null,\"docker_state\":null}]}}'\n");
  chmodSync(workbench, 0o755);
  t.after(() => {
    process.env = previous;
    rmSync(root, { recursive: true, force: true });
  });
  execFileSync("git", ["init", "-q"], { cwd: root });
  const cookie = `${sessionCookie}=${login(process.env.BEIDOU_WEB_TOKEN)}`;
  const post = (payload: unknown, headers = { origin, cookie }) => POST(new NextRequest(`${origin}/api/workbenches`, {
    method: "POST", headers, body: typeof payload === "string" ? payload : JSON.stringify(payload),
  }));
  return { root, post, cookie, directory: path.join(root, "private/workbenches/dev/probe-1") };
}

test("创建仅绑定已有角色，初始化邮箱和脚本目录，不启动；同名请求仅有一个成功", async t => {
  const { root, post, directory } = fixture(t);
  const responses = await Promise.all([post(binding), post(binding)]);
  assert.deepEqual(responses.map(r => r.status).sort(), [201, 409]);
  const success = responses.find(r => r.status === 201)!;
  assert.deepEqual(await success.json(), { ok: true, workbench: { environment: "dev", name: "probe-1", id: "dev/probe-1" } });
  assert.deepEqual(readdirSync(directory).sort(), ["bot", "config.yml", "scripts"]);
  assert.equal(statSync(path.join(directory, "config.yml")).mode & 0o777, 0o600);
  assert.equal((await post({ ...binding, username: "other" })).status, 409);
  assert.deepEqual(config(directory), {
    account: { username: binding.username, password: binding.password, character_id: 42 }, bot: { management: [] },
  });
  for (const child of ["scripts", "bot/queue/done", "bot/queue/rejected", "bot/queue/move-results", "bot/maps"]) {
    assert.ok(statSync(path.join(directory, child)).isDirectory());
  }
  assert.equal(existsSync(path.join(directory, "runtime")), false);
  const settings = await managementSettings(role);
  assert.equal(settings.targetJob, null);
  assert.deepEqual(settings.enabled, []);
  assert.match(settings.revision, /^:0:[0-9a-f]{16}$/);
  assert.equal((await post({ ...binding, environment: "live", password: undefined })).status, 201);
  assert.deepEqual(config(path.join(root, "private/workbenches/live/probe-1")), {
    account: { username: binding.username, character_id: 42 }, bot: { management: [] },
  });
});

test("时空裂缝单独授权，不沿用废都开关", async t => {
  const { post } = fixture(t);
  assert.equal((await post(binding)).status, 201);
  const initial = await managementSettings(role);
  const before = await managementSettings(role, { ...initial, enabled: ["quest"] });
  assert.deepEqual(before.enabled, ["quest"]);
  const after = await managementSettings(role, { ...before, enabled: ["lpq", "party"] });
  assert.deepEqual(after.enabled, ["party", "lpq"]);
});

test("托管只改授权和目标，按心跳顺序回显，非法输入不改配置也不返回凭据", async t => {
  const { post, directory } = fixture(t);
  assert.equal((await post(binding)).status, 201);
  const file = path.join(directory, "config.yml");
  const { revision } = await managementSettings(role);
  const result = await managementSettings(role, { enabled: ["sp", "hunt"], targetJob: 112, revision });
  assert.deepEqual(result, await managementSettings(role));
  assert.deepEqual(Object.keys(result).sort(), ["enabled", "revision", "targetJob"]);
  assert.match(result.revision, /^hunt,sp:112:[0-9a-f]{16}$/);
  assert.equal(statSync(file).mode & 0o777, 0o600);
  assert.deepEqual(config(directory), {
    account: { username: binding.username, password: binding.password, character_id: 42 },
    bot: { management: ["hunt", "sp"], target_job: 112 },
  });
  const before = readFileSync(file);
  for (const input of [{ enabled: ["sp"] }, { enabled: ["advance"] }, { enabled: ["hunt", "hunt"] },
    { enabled: ["unknown"] }, { enabled: [], account: {} }, { enabled: [], targetJob: 9 }]) {
    await assert.rejects(managementSettings(role, { targetJob: null, revision: result.revision, ...input }), /托管|模块|职业|target_job/);
    assert.deepEqual(readFileSync(file), before);
  }
  writeFileSync(file, "account: [private-text");
  await assert.rejects(managementSettings(role), error => !String(error).includes("private-text"));
});

test("未迁移工作台拒绝保存，不补建可触发旧授权的机器人邮箱", async t => {
  const { directory } = fixture(t);
  mkdirSync(directory, { recursive: true });
  writeFileSync(path.join(directory, "account.json"), JSON.stringify({ username: "legacy", character_id: 42 }), { mode: 0o600 });
  await assert.rejects(managementSettings(role, { enabled: ["cash"], targetJob: null, revision: ":0:1234567890abcdef" }));
  for (const child of ["bot", "scripts", "config.yml"]) assert.equal(existsSync(path.join(directory, child)), false);
});

test("同名工作台换绑后拒绝旧草稿和无版本的授权，重新读取后才允许保存", async t => {
  const { post, directory } = fixture(t);
  assert.equal((await post(binding)).status, 201);
  const draft = await managementSettings(role);
  const file = path.join(directory, "config.yml");
  writeFileSync(file, "account: {username: other, character_id: 43}\n");
  const before = readFileSync(file);
  await assert.rejects(managementSettings(role, { ...draft, enabled: ["cash"] }), /刷新/);
  await assert.rejects(managementSettings(role, { enabled: ["cash"], targetJob: null }));
  assert.deepEqual(readFileSync(file), before);
  const current = await managementSettings(role);
  assert.deepEqual(current.enabled, []);
  const saved = await managementSettings(role, { ...current, enabled: ["hunt"] });
  assert.deepEqual(saved.enabled, ["hunt"]);
  assert.deepEqual(config(directory), { account: { username: "other", character_id: 43 }, bot: { management: ["hunt"] } });
});

test("未登录、跨源、超长和不合法的绑定不写盘，错误不回显凭据", async t => {
  const { root, post, cookie } = fixture(t);
  assert.equal((await post(binding, { origin, cookie: "" })).status, 401);
  assert.equal((await post(binding, { origin: "https://other.example", cookie })).status, 403);
  assert.equal((await post({ ...binding, password: "x".repeat(8193) })).status, 413);
  for (const invalid of [
    '{"password":private-text}', { environment: "other" }, { name: "../escape" }, { name: "-bot" }, { username: " " },
    { password: "private-text\n" }, { password: "   " }, { password: 123 }, { characterId: 0 }, { characterId: 2147483648 }, { characterId: 1.2 },
    { characterId: undefined }, { characterId: "42" }, { command: "open" },
  ]) {
    const result = await post(typeof invalid === "string" ? invalid : { ...binding, ...invalid });
    assert.equal(result.status, 400);
    assert.doesNotMatch(await result.text(), /test-user|private-text/);
  }
  assert.equal(existsSync(path.join(root, "private")), false);
});

test("不沿符号链接写凭据；创建失败不公开半成品，允许修复后重试", async t => {
  const { root, post, directory } = fixture(t);
  const zone = path.dirname(directory);
  mkdirSync(path.dirname(zone), { recursive: true });
  symlinkSync(root, zone);
  assert.equal((await post(binding)).status, 500);
  assert.equal(existsSync(path.join(root, binding.name)), false);
  rmSync(zone);
  assert.equal((await post(binding)).status, 201);
});

test("工作台维护需要登录、同源和精确删除确认；与该角色作业互斥", async t => {
  const { post, cookie, directory } = fixture(t);
  assert.equal((await post(binding)).status, 201);
  const params = Promise.resolve({ environment: binding.environment, name: binding.name });
  const request = (body: unknown, headers = { origin, cookie }) => maintain(new NextRequest(
    `${origin}/api/workbenches/dev/probe-1/maintenance`, { method: "POST", headers, body: JSON.stringify(body) },
  ), { params });
  const repair = { action: "repair" };
  const archive = { action: "archive", confirmation: binding.name };
  assert.equal((await request(archive, { origin, cookie: "" })).status, 401);
  assert.equal((await request(archive, { origin: "https://other.example", cookie })).status, 403);
  assert.equal((await request({ action: "archive" })).status, 400);
  assert.equal((await request({ ...archive, confirmation: "other" })).status, 400);
  assert.equal((await request({ action: "open" })).status, 400);
  assert.equal((await request({ ...archive, confirmation: "a".repeat(1025) })).status, 413);
  await withMaintenance("dev/probe-1", async () => {
    await assert.rejects(startJob("dev/probe-1", "open", "启动", []), /运行中的/);
    assert.match(await (await request(repair)).text(), /运行中的/);
  });
  assert.ok(existsSync(directory));
  assert.deepEqual(await (await request(repair)).json(), { ok: true, ...repair, backup: null, changes: [] });
  const file = path.join(directory, "config.yml");
  const before = readFileSync(file);
  chmodSync(file, 0o644);
  rmSync(path.join(directory, "bot"), { recursive: true });
  assert.equal((await request(repair)).status, 200);
  assert.equal(statSync(file).mode & 0o777, 0o600);
  assert.deepEqual(readFileSync(file), before);
  for (const child of ["bot/maps", "bot/queue/done", "bot/queue/rejected", "bot/queue/move-results"]) {
    assert.ok(statSync(path.join(directory, child)).isDirectory());
  }
  const archived = await (await request(archive)).json();
  assert.equal(archived.ok, true);
  assert.equal(archived.action, "archive");
  assert.match(archived.backup, /\.trash\/.*\/dev\/probe-1/);
  assert.deepEqual(readFileSync(path.resolve(directory, "../..", archived.backup, "config.yml")), before);
  assert.deepEqual(archived.changes, ["已归档整个工作台，可从归档目录手动恢复"]);
});
