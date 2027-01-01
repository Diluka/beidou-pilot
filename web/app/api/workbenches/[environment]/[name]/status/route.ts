import { NextRequest, NextResponse } from "next/server";
import { requireAuth } from "@/lib/auth";
import { parseRole } from "@/lib/contracts";
import { errorResponse, noStoreHeaders } from "@/lib/http";
import { dashboardStatus, workbenchStatus } from "@/lib/workbenches";

export async function GET(
  request: NextRequest,
  { params }: { params: Promise<{ environment: string; name: string }> },
) {
  const authError = requireAuth(request);
  if (authError) return authError;
  try {
    const { environment, name } = await params;
    const read = request.nextUrl.searchParams.get("activity") === "1" ? dashboardStatus : workbenchStatus;
    const result = await read(parseRole(environment, name));
    return NextResponse.json({ ok: result.code === 0, ...result }, { status: result.code === 0 ? 200 : 409, headers: noStoreHeaders });
  } catch (error) {
    return errorResponse(error, 500);
  }
}
