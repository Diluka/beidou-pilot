import { NextRequest, NextResponse } from "next/server";
import { requireAuth } from "@/lib/auth";
import { errorResponse, noStoreHeaders } from "@/lib/http";
import { repositoryRoot } from "@/lib/processes";
import { fleetView } from "@/lib/fleet/status";
import { webEnabled } from "@/lib/fleet/protocol";
import type { FleetView } from "@/lib/fleet-view";

export async function GET(request: NextRequest, { params }: { params: Promise<{ environment: string }> }) {
  const authError = requireAuth(request);
  if (authError) return authError;
  const { environment } = await params;
  if (environment !== "dev" && environment !== "live") return errorResponse(new Error("未知分区"));
  let fleet: FleetView;
  try {
    fleet = fleetView(repositoryRoot(), environment);
  } catch (error) {
    console.error(`[botfleet:${environment}] 快照读取失败`, error);
    fleet = {
      environment, enabled: webEnabled(environment), service: "error", ageMs: null, validForMs: 0,
      owner: null, error: "无法核实协调状态，请检查状态文件或目录权限。", groups: [], bots: [],
    };
  }
  return NextResponse.json({ ok: true, fleet }, { headers: noStoreHeaders });
}
