import { NextRequest, NextResponse } from "next/server";
import { requireAuth } from "@/lib/auth";
import { parseRole } from "@/lib/contracts";
import { errorResponse, noStoreHeaders } from "@/lib/http";
import { listQuests } from "@/lib/workbenches";

export async function GET(
  request: NextRequest,
  { params }: { params: Promise<{ environment: string; name: string }> },
) {
  const authError = requireAuth(request);
  if (authError) return authError;
  try {
    const { environment, name } = await params;
    const quests = await listQuests(parseRole(environment, name));
    return NextResponse.json({ ok: true, quests }, { headers: noStoreHeaders });
  } catch (error) {
    return errorResponse(error, 400);
  }
}
