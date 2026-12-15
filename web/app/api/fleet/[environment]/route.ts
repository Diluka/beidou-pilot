import { NextRequest, NextResponse } from "next/server";
import { requireAuth } from "@/lib/auth";
import { errorResponse, noStoreHeaders } from "@/lib/http";
import { readFleetView } from "@/lib/coop/views";

export async function GET(request: NextRequest, { params }: { params: Promise<{ environment: string }> }) {
  const authError = requireAuth(request);
  if (authError) return authError;
  const { environment } = await params;
  if (environment !== "dev" && environment !== "live") return errorResponse(new Error("未知分区"));
  const { version, generatedAt, data: fleet } = readFleetView(environment);
  return NextResponse.json({ ok: true, version, generatedAt, serverAt: Date.now(), fleet }, { headers: noStoreHeaders });
}
