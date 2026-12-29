import { type NextRequest, NextResponse } from "next/server.js";
import { requireAuth } from "../../../../../lib/auth.ts";
import { readChatLog } from "../../../../../lib/coop/chat-log-reader.ts";
import { errorResponse, noStoreHeaders } from "../../../../../lib/http.ts";

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export async function GET(request: NextRequest, { params }: { params: Promise<{ environment: string }> }) {
  const denied = requireAuth(request);
  if (denied) return denied;
  const { environment } = await params;
  if (environment !== "dev" && environment !== "live") return errorResponse(new Error("未知分区"));
  const ids = request.nextUrl.searchParams.getAll("id");
  const sessions = request.nextUrl.searchParams.getAll("session");
  if ([ids, sessions].some(values => values.length > 1 || values.some(value => !uuid.test(value)))) {
    return errorResponse(new Error("日志编号无效"));
  }
  const view = await readChatLog(environment, ids[0]?.toLowerCase(), sessions[0]?.toLowerCase());
  return NextResponse.json({ ok: true, ...view }, { headers: noStoreHeaders });
}
