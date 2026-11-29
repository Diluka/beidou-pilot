import { NextRequest } from "next/server";
import { requireAuth } from "@/lib/auth";
import { parseRole } from "@/lib/contracts";
import { errorResponse, noStoreHeaders } from "@/lib/http";
import { workbenchLogs } from "@/lib/workbenches";

export async function GET(
  request: NextRequest,
  { params }: { params: Promise<{ environment: string; name: string }> },
) {
  const authError = requireAuth(request);
  if (authError) return authError;
  try {
    const source = request.nextUrl.searchParams.get("source") ?? "container";
    if (source !== "container" && source !== "bot") throw new Error("日志来源只支持 container 或 bot。");
    const lines = Number(request.nextUrl.searchParams.get("lines") ?? "200");
    if (!Number.isInteger(lines) || lines < 1 || lines > 2000) throw new Error("日志行数须为 1 至 2000。");
    const { environment, name } = await params;
    return new Response(await workbenchLogs(parseRole(environment, name), source, lines), {
      headers: { ...noStoreHeaders, "Content-Type": "text/plain; charset=utf-8" },
    });
  } catch (error) {
    return errorResponse(error, 400);
  }
}
