import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import path from "node:path";
import test, { type TestContext } from "node:test";
import { fileURLToPath } from "node:url";
import { NextRequest } from "next/server.js";
import { POST } from "../app/api/workbenches/route.ts";
import { login, sessionCookie } from "../lib/auth.ts";

const origin = "https://console.example";
const binding = { environment: "dev", name: "probe-1", username: "test-user", password: " private-text ", characterId: 42 };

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
  t.after(() => {
    process.env = previous;
    rmSync(root, { recursive: true, force: true });
  });
  execFileSync("git", ["init", "-q"], { cwd: root });
  mkdirSync(path.join(root, "tools"));
  const botctl = path.join(root, "tools/botctl");
  copyFileSync(new URL("../../tools/botctl", import.meta.url), botctl);
  const cookie = `${sessionCookie}=${login(process.env.BEIDOU_WEB_TOKEN)}`;
  const post = (payload: unknown, headers = { origin, cookie }) => POST(new NextRequest(`${origin}/api/workbenches`, {
    method: "POST", headers, body: typeof payload === "string" ? payload : JSON.stringify(payload),
  }));
  return { root, botctl, post, cookie, directory: path.join(root, "private/workbenches/dev/probe-1") };
}

test("创建仅绑定已有角色，初始化邮箱和脚本目录，不启动；同名请求仅有一个成功", async t => {
  const { root, post, directory, botctl } = fixture(t);
  const responses = await Promise.all([post(binding), post(binding)]);
  assert.deepEqual(responses.map(r => r.status).sort(), [201, 409]);
  const success = responses.find(r => r.status === 201)!;
  assert.deepEqual(await success.json(), { ok: true, workbench: { environment: "dev", name: "probe-1", id: "dev/probe-1" } });
  const account = path.join(directory, "account.json");
  assert.equal(statSync(account).mode & 0o777, 0o600);
  assert.equal((await post({ ...binding, username: "other" })).status, 409);
  assert.deepEqual(JSON.parse(readFileSync(account, "utf8")), {
    username: binding.username, password: binding.password, character_id: 42,
  });
  for (const child of ["scripts", "bot/queue/done", "bot/queue/rejected", "bot/maps"]) {
    assert.ok(statSync(path.join(directory, child)).isDirectory());
  }
  assert.equal(existsSync(path.join(directory, "runtime")), false);
  const settings = JSON.parse(execFileSync(botctl, ["settings", "dev/probe-1"], { cwd: root, encoding: "utf8" }));
  assert.equal(settings.targetJob, null);
  for (const key of ["hunt", "sp", "advance", "sell_equipment", "cash"]) assert.ok(settings.enabled.includes(key));
  assert.equal((await post({ ...binding, environment: "live", password: undefined })).status, 201);
  const live = path.join(root, "private/workbenches/live/probe-1/account.json");
  assert.deepEqual(JSON.parse(readFileSync(live, "utf8")), { username: binding.username, character_id: 42 });
});

test("未登录、跨源、超长和不合法的绑定不写盘，错误不回显凭据", async t => {
  const { root, post, cookie } = fixture(t);
  assert.equal((await post(binding, { origin, cookie: "" })).status, 401);
  assert.equal((await post(binding, { origin: "https://other.example", cookie })).status, 403);
  assert.equal((await post({ ...binding, password: "x".repeat(8193) })).status, 413);
  for (const invalid of [
    '{"password":private-text}', { environment: "other" }, { name: "../escape" }, { name: "-bot" }, { username: " " },
    { password: "private-text\n" }, { password: 123 }, { characterId: 0 }, { characterId: 2147483648 }, { characterId: 1.2 },
    { characterId: undefined }, { characterId: "42" }, { command: "open" },
  ]) {
    const result = await post(typeof invalid === "string" ? invalid : { ...binding, ...invalid });
    assert.equal(result.status, 400);
    assert.doesNotMatch(await result.text(), /test-user|private-text/);
  }
  assert.equal(existsSync(path.join(root, "private")), false);
});

test("不沿符号链接写凭据；安装失败不公开半成品，允许修复后重试", async t => {
  const { root, post, directory, botctl } = fixture(t);
  const zone = path.dirname(directory);
  mkdirSync(path.dirname(zone), { recursive: true });
  symlinkSync(root, zone);
  assert.equal((await post(binding)).status, 500);
  assert.equal(existsSync(path.join(root, binding.name)), false);
  rmSync(zone);
  writeFileSync(botctl, '#!/bin/sh\nprintf "private-text" >&2\nexit 1\n');
  const result = await post(binding);
  assert.equal(result.status, 500);
  assert.doesNotMatch(await result.text(), /private-text|test-user/);
  assert.equal(existsSync(directory), false);
  copyFileSync(new URL("../../tools/botctl", import.meta.url), botctl);
  assert.equal((await post(binding)).status, 201);
});
