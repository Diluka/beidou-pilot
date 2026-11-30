import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import test from "node:test";

const authUrl = new URL("../lib/auth.ts", import.meta.url).href;

function runAuthProcess(script: string, sessionFile: string, token: string): string {
  const environment: NodeJS.ProcessEnv = {
    ...process.env,
    BEIDOU_WEB_SESSION_FILE: sessionFile,
    BEIDOU_WEB_TOKEN: token,
  };
  delete environment.BEIDOU_WEB_TOKEN_FILE;
  const result = spawnSync(process.execPath, ["--input-type=module", "--eval", script], {
    cwd: new URL("..", import.meta.url),
    encoding: "utf8",
    env: environment,
  });
  assert.equal(result.status, 0, result.stderr);
  return result.stdout.trim();
}

function login(sessionFile: string, token: string): string {
  return runAuthProcess(
    `import { login } from ${JSON.stringify(authUrl)}; const id = login(process.env.BEIDOU_WEB_TOKEN); if (!id) process.exit(2); process.stdout.write(id);`,
    sessionFile,
    token,
  );
}

function authenticated(sessionFile: string, token: string, id: string): boolean {
  return runAuthProcess(
    `import { NextRequest } from "next/server.js"; import { authState, sessionCookie } from ${JSON.stringify(authUrl)}; const request = new NextRequest("https://console.example/api/session", { headers: { cookie: sessionCookie + "=" + ${JSON.stringify(id)} } }); process.stdout.write(String(authState(request).authenticated));`,
    sessionFile,
    token,
  ) === "true";
}

test("持久会话跨进程恢复且退出后保持撤销", (context) => {
  const directory = mkdtempSync(path.join(tmpdir(), "beidou-web-auth-"));
  const sessionFile = path.join(directory, "sessions.json");
  const token = "persistent-secret";
  context.after(() => rmSync(directory, { recursive: true, force: true }));

  const id = login(sessionFile, token);
  assert.equal(authenticated(sessionFile, token, id), true);
  assert.equal(statSync(sessionFile).mode & 0o777, 0o600);
  assert.doesNotMatch(readFileSync(sessionFile, "utf8"), new RegExp(token));

  runAuthProcess(
    `import { NextRequest } from "next/server.js"; import { revokeSession, sessionCookie } from ${JSON.stringify(authUrl)}; revokeSession(new NextRequest("https://console.example/api/session", { headers: { cookie: sessionCookie + "=" + ${JSON.stringify(id)} } }));`,
    sessionFile,
    token,
  );
  assert.equal(authenticated(sessionFile, token, id), false);
});

test("控制台令牌轮换跨进程清除旧会话", (context) => {
  const directory = mkdtempSync(path.join(tmpdir(), "beidou-web-auth-"));
  const sessionFile = path.join(directory, "sessions.json");
  context.after(() => rmSync(directory, { recursive: true, force: true }));

  const id = login(sessionFile, "first-secret");
  assert.equal(authenticated(sessionFile, "second-secret", id), false);
  assert.equal(authenticated(sessionFile, "first-secret", id), false);
});
