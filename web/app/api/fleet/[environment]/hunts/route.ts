import { type NextRequest, NextResponse } from "next/server.js";
import { requireAuth } from "../../../../../lib/auth.ts";
import { errorResponse, noStoreHeaders } from "../../../../../lib/http.ts";
import { readHuntTeamView } from "../../../../../lib/hunt-team-view.ts";
import { repositoryRoot } from "../../../../../lib/processes.ts";

export async function GET(request: NextRequest, { params }: { params: Promise<{ environment: string }> }) {
  const denied = requireAuth(request);
  if (denied) return denied;
  const { environment } = await params;
  if (environment !== "dev" && environment !== "live") return errorResponse(new Error("未知分区"));
  const query = request.nextUrl.searchParams;
  const role = query.get("role"), team = query.get("team"), round = query.get("round");
  const scope = query.get("scope"), compare = query.get("compare"), minutes = query.get("minutes");
  const from = query.get("from"), to = query.get("to");
  const timestamp = (s: string | null) => s !== null && /^\d+$/.test(s) && Number(s) <= 8640000000000000;
  if (["role", "team", "round", "scope", "compare", "minutes", "from", "to"].some(key => query.getAll(key).length > 1) ||
      (role !== null && !role.startsWith(`${environment}/`)) || team === "" || round === "" ||
      (round !== null && !team && !(scope === "session" && role)) ||
      (scope !== null && scope !== "session") || (!scope && [compare, minutes, from, to].some(value => value !== null)) ||
      (compare !== null && compare !== "previous" && compare !== "before") ||
      (minutes !== null && minutes !== "5" && minutes !== "15") ||
      ((from !== null || to !== null) && (minutes || !timestamp(from) || !timestamp(to) || Number(from) >= Number(to)))) {
    return errorResponse(new Error("分区、工作台或时段参数无效。"));
  }
  const view = await readHuntTeamView(repositoryRoot(), environment, { role, team, round,
    scope: scope ?? undefined, compare: compare ?? undefined, minutes: minutes === "5" ? 5 : minutes === "15" ? 15 : undefined,
    from: from === null ? undefined : Number(from), to: to === null ? undefined : Number(to),
  }).catch(error => {
    console.error(`[hunts:${environment}] 狩猎记录读取失败`, error);
    return errorResponse(new Error("无法读取狩猎记录。"), 500);
  });
  if (view instanceof NextResponse) return view;
  if (!view) return errorResponse(new Error("工作台、队伍或时段已不可用，请重新选择。"), 404);
  return NextResponse.json(view, { headers: noStoreHeaders });
}
