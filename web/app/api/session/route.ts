import { NextRequest, NextResponse } from "next/server";
import {
  authState,
  isSecureRequest,
  login,
  requireSameOrigin,
  revokeSession,
  sessionCookie,
  sessionCookieMaxAge,
} from "@/lib/auth";
import { errorResponse, noStoreHeaders, PayloadTooLargeError, readJsonBody } from "@/lib/http";

function setSessionCookie(response: NextResponse, request: NextRequest, value: string): void {
  response.cookies.set(sessionCookie, value, {
    httpOnly: true,
    sameSite: "strict",
    secure: isSecureRequest(request),
    path: "/",
    maxAge: sessionCookieMaxAge,
  });
}

export async function GET(request: NextRequest) {
  const state = authState(request);
  const response = NextResponse.json({ ok: true, ...state }, { headers: noStoreHeaders });
  const value = request.cookies.get(sessionCookie)?.value;
  if (state.authenticated && value) setSessionCookie(response, request, value);
  return response;
}

export async function POST(request: NextRequest) {
  const originError = requireSameOrigin(request);
  if (originError) return originError;
  try {
    const body = await readJsonBody(request, 4096);
    if (typeof body !== "object" || body === null || Array.isArray(body) || !("token" in body)) {
      throw new Error("登录请求缺少 token。");
    }
    const value = login((body as { token: unknown }).token);
    if (!value) return errorResponse(new Error("控制台令牌无效或服务端尚未配置。"), 401);

    const response = NextResponse.json({ ok: true });
    setSessionCookie(response, request, value);
    return response;
  } catch (error) {
    return errorResponse(error, error instanceof PayloadTooLargeError ? 413 : 400);
  }
}

export async function DELETE(request: NextRequest) {
  const originError = requireSameOrigin(request);
  if (originError) return originError;
  revokeSession(request);
  const response = NextResponse.json({ ok: true });
  response.cookies.set(sessionCookie, "", { httpOnly: true, sameSite: "strict", path: "/", maxAge: 0 });
  return response;
}
