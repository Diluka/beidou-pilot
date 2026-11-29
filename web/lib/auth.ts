import crypto from "node:crypto";
import fs from "node:fs";
import { NextResponse } from "next/server.js";
import type { NextRequest } from "next/server.js";

export const sessionCookie = "beidou-workbench-session";
const sessionLifetimeMs = 12 * 60 * 60 * 1000;

interface SessionRecord {
  expiresAt: number;
  tokenFingerprint: string;
}

const globalSessions = globalThis as typeof globalThis & {
  __beidouWebSessions?: Map<string, SessionRecord>;
  __beidouWebTokenFingerprint?: string | null;
};
const sessions = (globalSessions.__beidouWebSessions ??= new Map());

function token(): string | null {
  const configured = process.env.BEIDOU_WEB_TOKEN_FILE
    ? fs.existsSync(process.env.BEIDOU_WEB_TOKEN_FILE)
      ? fs.readFileSync(process.env.BEIDOU_WEB_TOKEN_FILE, "utf8").trim()
      : null
    : process.env.BEIDOU_WEB_TOKEN;
  return configured && configured.length >= 16 ? configured : null;
}

function fingerprint(value: string): string {
  return crypto.createHash("sha256").update(value).digest("base64url");
}

function synchronizeToken(configured: string | null): void {
  const current = configured === null ? null : fingerprint(configured);
  if (globalSessions.__beidouWebTokenFingerprint === undefined) {
    globalSessions.__beidouWebTokenFingerprint = current;
  } else if (globalSessions.__beidouWebTokenFingerprint !== current) {
    sessions.clear();
    globalSessions.__beidouWebTokenFingerprint = current;
  }
}

function equal(left: string, right: string): boolean {
  const leftBuffer = Buffer.from(left);
  const rightBuffer = Buffer.from(right);
  return leftBuffer.length === rightBuffer.length && crypto.timingSafeEqual(leftBuffer, rightBuffer);
}

function pruneSessions(now: number): void {
  for (const [id, session] of sessions) {
    if (session.expiresAt <= now) sessions.delete(id);
  }
}

export function authState(request: NextRequest): { configured: boolean; authenticated: boolean } {
  const configured = token();
  synchronizeToken(configured);
  const now = Date.now();
  pruneSessions(now);
  const session = sessions.get(request.cookies.get(sessionCookie)?.value ?? "");
  return {
    configured: configured !== null,
    authenticated:
      configured !== null && session !== undefined && session.expiresAt > now && session.tokenFingerprint === fingerprint(configured),
  };
}

export function login(candidate: unknown): string | null {
  const configured = token();
  synchronizeToken(configured);
  if (configured === null || typeof candidate !== "string" || !equal(candidate, configured)) return null;
  const now = Date.now();
  pruneSessions(now);
  while (sessions.size >= 128) {
    const oldest = sessions.keys().next().value;
    if (!oldest) break;
    sessions.delete(oldest);
  }
  const id = crypto.randomBytes(32).toString("base64url");
  sessions.set(id, { expiresAt: now + sessionLifetimeMs, tokenFingerprint: fingerprint(configured) });
  return id;
}

export function revokeSession(request: NextRequest): void {
  const id = request.cookies.get(sessionCookie)?.value;
  if (id) sessions.delete(id);
}

export function requireAuth(request: NextRequest): NextResponse | null {
  const state = authState(request);
  if (!state.configured) {
    return NextResponse.json(
      { ok: false, error: { code: "auth_not_configured", message: "服务端须设置至少 16 字符的 BEIDOU_WEB_TOKEN。" } },
      { status: 503 },
    );
  }
  if (!state.authenticated) {
    return NextResponse.json({ ok: false, error: { code: "unauthorized", message: "需要登录工作台控制台。" } }, { status: 401 });
  }
  return null;
}

export function isSecureRequest(request: NextRequest): boolean {
  return (request.headers.get("x-forwarded-proto")?.split(",")[0]?.trim() ?? request.nextUrl.protocol.replace(":", "")) === "https";
}

export function requireSameOrigin(request: NextRequest): NextResponse | null {
  const origin = request.headers.get("origin");
  const host = request.headers.get("host");
  const protocol = request.headers.get("x-forwarded-proto")?.split(",")[0]?.trim() ?? request.nextUrl.protocol.replace(":", "");
  const proxyOrigin = host ? `${protocol}://${host}` : null;
  if (!origin || (origin !== request.nextUrl.origin && origin !== proxyOrigin)) {
    return NextResponse.json({ ok: false, error: { code: "origin_rejected", message: "请求来源不匹配。" } }, { status: 403 });
  }
  return null;
}
