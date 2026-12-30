import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { NextResponse } from "next/server.js";
import type { NextRequest } from "next/server.js";

export const sessionCookie = "beidou-workbench-session";
export const sessionCookieMaxAge = 400 * 24 * 60 * 60;

interface SessionRecord {
  tokenFingerprint: string;
}

interface SessionState {
  file: string | null;
  sessions: Map<string, SessionRecord>;
  tokenFingerprint?: string | null;
}

const globalSessions = globalThis as typeof globalThis & {
  __beidouWebSessionState?: SessionState;
};

function token(): string | null {
  const configured = process.env.BEIDOU_WEB_TOKEN_FILE
    ? fs.existsSync(process.env.BEIDOU_WEB_TOKEN_FILE)
      ? fs.readFileSync(process.env.BEIDOU_WEB_TOKEN_FILE, "utf8").trim()
      : null
    : process.env.BEIDOU_WEB_TOKEN;
  return configured && configured.length >= 6 ? configured : null;
}

function fingerprint(value: string): string {
  return crypto.createHash("sha256").update(value).digest("base64url");
}

function loadSessions(file: string): Map<string, SessionRecord> {
  if (!fs.existsSync(file)) return new Map();
  const parsed: unknown = JSON.parse(fs.readFileSync(file, "utf8"));
  if (typeof parsed !== "object" || parsed === null || !("version" in parsed) || !("sessions" in parsed)) {
    throw new Error("Web 登录会话文件格式无效。");
  }
  const stored = parsed as { version: unknown; sessions: unknown };
  if (stored.version !== 1 || !Array.isArray(stored.sessions)) throw new Error("Web 登录会话文件版本无效。");
  const sessions = new Map<string, SessionRecord>();
  for (const entry of stored.sessions) {
    if (!Array.isArray(entry) || entry.length !== 2 || typeof entry[0] !== "string" ||
        typeof entry[1] !== "object" || entry[1] === null || !("tokenFingerprint" in entry[1]) ||
        typeof entry[1].tokenFingerprint !== "string") {
      throw new Error("Web 登录会话记录格式无效。");
    }
    sessions.set(entry[0], { tokenFingerprint: entry[1].tokenFingerprint });
  }
  return sessions;
}

function state(): SessionState {
  const file = process.env.BEIDOU_WEB_SESSION_FILE?.trim() || null;
  const current = globalSessions.__beidouWebSessionState;
  if (current?.file === file) return current;
  const next = { file, sessions: file ? loadSessions(file) : new Map<string, SessionRecord>() };
  globalSessions.__beidouWebSessionState = next;
  return next;
}

function persistSessions(current: SessionState): void {
  if (!current.file) return;
  const directory = path.dirname(current.file);
  fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
  const temporary = path.join(directory, `.${path.basename(current.file)}.${process.pid}.${crypto.randomBytes(8).toString("hex")}.tmp`);
  try {
    fs.writeFileSync(temporary, `${JSON.stringify({ version: 1, sessions: [...current.sessions] })}\n`, {
      encoding: "utf8",
      flag: "wx",
      mode: 0o600,
    });
    fs.renameSync(temporary, current.file);
    fs.chmodSync(current.file, 0o600);
  } finally {
    if (fs.existsSync(temporary)) fs.unlinkSync(temporary);
  }
}

function synchronizeToken(configured: string | null, current: SessionState): void {
  const nextFingerprint = configured === null ? null : fingerprint(configured);
  if (current.tokenFingerprint === undefined) {
    current.tokenFingerprint = nextFingerprint;
    const before = current.sessions.size;
    for (const [id, session] of current.sessions) {
      if (session.tokenFingerprint !== nextFingerprint) current.sessions.delete(id);
    }
    if (current.sessions.size !== before) persistSessions(current);
  } else if (current.tokenFingerprint !== nextFingerprint) {
    current.sessions.clear();
    current.tokenFingerprint = nextFingerprint;
    persistSessions(current);
  }
}

function equal(left: string, right: string): boolean {
  const leftBuffer = Buffer.from(left);
  const rightBuffer = Buffer.from(right);
  return leftBuffer.length === rightBuffer.length && crypto.timingSafeEqual(leftBuffer, rightBuffer);
}

export function authState(request: NextRequest): { configured: boolean; authenticated: boolean } {
  const configured = token();
  const current = state();
  synchronizeToken(configured, current);
  const session = current.sessions.get(request.cookies.get(sessionCookie)?.value ?? "");
  return {
    configured: configured !== null,
    authenticated: configured !== null && session?.tokenFingerprint === fingerprint(configured),
  };
}

export function login(candidate: unknown): string | null {
  const configured = token();
  const current = state();
  synchronizeToken(configured, current);
  if (configured === null || typeof candidate !== "string" || !equal(candidate, configured)) return null;
  while (current.sessions.size >= 128) {
    const oldest = current.sessions.keys().next().value;
    if (!oldest) break;
    current.sessions.delete(oldest);
  }
  const id = crypto.randomBytes(32).toString("base64url");
  current.sessions.set(id, { tokenFingerprint: fingerprint(configured) });
  persistSessions(current);
  return id;
}

export function revokeSession(request: NextRequest): void {
  const current = state();
  synchronizeToken(token(), current);
  const id = request.cookies.get(sessionCookie)?.value;
  if (id && current.sessions.delete(id)) persistSessions(current);
}

export function requireAuth(request: NextRequest): NextResponse | null {
  const current = authState(request);
  if (!current.configured) {
    return NextResponse.json(
      { ok: false, error: { code: "auth_not_configured", message: "服务端须设置至少 6 字符的 BEIDOU_WEB_TOKEN。" } },
      { status: 503 },
    );
  }
  if (!current.authenticated) {
    return NextResponse.json({ ok: false, error: { code: "unauthorized", message: "需要登录工作台控制台。" } }, { status: 401 });
  }
  return null;
}

// MCP 每次请求单独校验令牌，不读取或创建浏览器会话。
export function requireMcpAuth(request: NextRequest): NextResponse | null {
  const configured = token();
  if (!configured) return new NextResponse(null, { status: 503 });
  const bearer = /^Bearer +(.+)$/i.exec(request.headers.get("authorization") ?? "");
  if (!bearer || !equal(bearer[1], configured)) {
    return new NextResponse(null, { status: 401, headers: { "WWW-Authenticate": "Bearer" } });
  }
  return request.headers.has("origin") ? requireSameOrigin(request) : null;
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
