import { NextRequest, NextResponse } from "next/server";
import { requireAuth } from "@/lib/auth";
import { errorResponse, noStoreHeaders } from "@/lib/http";
import { readHuntView } from "@/lib/coop/views";

export async function GET(request: NextRequest, { params }: { params: Promise<{ environment: string; name: string }> }) {
  const authError = requireAuth(request);
  if (authError) return authError;
  const { environment, name } = await params;
  try {
    const { version, generatedAt, data: analysis } = await readHuntView(environment, name);
    return NextResponse.json({ ok: true, version, generatedAt, serverAt: Date.now(), analysis }, { headers: noStoreHeaders });
  } catch (error) {
    if (error instanceof Error && !("code" in error)) return errorResponse(error);
    return errorResponse(new Error("无法读取狩猎样本，请检查工作台文件和权限。"), 500);
  }
}
