import assert from "node:assert/strict";
import test from "node:test";
import { NextRequest } from "next/server.js";
import { authState, login, revokeSession, sessionCookie, sessionCookieMaxAge } from "../lib/auth.ts";

test("登录会话随机、可撤销且随令牌轮换失效", (context) => {
  assert.equal(sessionCookieMaxAge, 400 * 24 * 60 * 60);
  const previousToken = process.env.BEIDOU_WEB_TOKEN;
  const previousFile = process.env.BEIDOU_WEB_TOKEN_FILE;
  delete process.env.BEIDOU_WEB_TOKEN_FILE;
  process.env.BEIDOU_WEB_TOKEN = "12345";
  assert.equal(login(process.env.BEIDOU_WEB_TOKEN), null);
  assert.equal(authState(new NextRequest("https://console.example/api/session")).configured, false);
  process.env.BEIDOU_WEB_TOKEN = "123456";
  context.after(() => {
    if (previousToken === undefined) delete process.env.BEIDOU_WEB_TOKEN;
    else process.env.BEIDOU_WEB_TOKEN = previousToken;
    if (previousFile === undefined) delete process.env.BEIDOU_WEB_TOKEN_FILE;
    else process.env.BEIDOU_WEB_TOKEN_FILE = previousFile;
  });

  const first = login(process.env.BEIDOU_WEB_TOKEN);
  const second = login(process.env.BEIDOU_WEB_TOKEN);
  assert.ok(first);
  assert.ok(second);
  assert.notEqual(first, second);

  const request = new NextRequest("https://console.example/api/session", {
    headers: { cookie: `${sessionCookie}=${first}` },
  });
  assert.equal(authState(request).authenticated, true);
  revokeSession(request);
  assert.equal(authState(request).authenticated, false);

  const rotatedRequest = new NextRequest("https://console.example/api/session", {
    headers: { cookie: `${sessionCookie}=${second}` },
  });
  process.env.BEIDOU_WEB_TOKEN = "654321";
  assert.equal(authState(rotatedRequest).authenticated, false);
  process.env.BEIDOU_WEB_TOKEN = "123456";
  assert.equal(authState(rotatedRequest).authenticated, false);
});
