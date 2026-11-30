import { NextRequest, NextResponse } from "next/server";
import { requireAuth } from "@/lib/auth";
import { parseRole } from "@/lib/contracts";
import { errorResponse, noStoreHeaders } from "@/lib/http";
import { parseCharacterIdentity } from "@/lib/quick-actions";
import { listQuests } from "@/lib/workbenches";

export async function GET(
  request: NextRequest,
  { params }: { params: Promise<{ environment: string; name: string }> },
) {
  const authError = requireAuth(request);
  if (authError) return authError;
  try {
    const { environment, name } = await params;
    const query = request.nextUrl.searchParams;
    const rawId = query.get("characterId");
    const identity = parseCharacterIdentity(query.get("instanceId"), rawId && /^\d+$/.test(rawId) ? Number(rawId) : null);
    const quests = await listQuests(parseRole(environment, name), identity);
    return NextResponse.json({ ok: true, quests }, { headers: noStoreHeaders });
  } catch (error) {
    return errorResponse(error, 400);
  }
}
