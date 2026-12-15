import type { NextRequest } from "next/server.js";
import { requireAuth, requireSameOrigin } from "../../../../../lib/auth.ts";
import { errorResponse, noStoreHeaders, readJsonBody, PayloadTooLargeError } from "../../../../../lib/http.ts";
import { repositoryRoot } from "../../../../../lib/processes.ts";
import { project, TacticsStore, type Selection } from "../../../../../lib/coop/tactics/store.ts";

type Context = { params: Promise<{ environment: string }> };

function valid(value: unknown): value is Selection {
  if (!value || typeof value !== "object" || Object.keys(value).length !== 3) return false;
  const { partyRef, rosterVersion, policy } = value as Partial<Selection>;
  return typeof partyRef === "string" && /^[\w-]{1,64}$/.test(partyRef) &&
    typeof rosterVersion === "number" && Number.isSafeInteger(rosterVersion) && rosterVersion > 0 &&
    (policy === "auto" || policy === "free" || policy === "fixed" || policy === "experience");
}

async function handle(request: NextRequest, context: Context) {
  const denied = requireAuth(request) ?? (request.method === "POST" ? requireSameOrigin(request) : null);
  if (denied) return denied;
  const { environment } = await context.params;
  if (environment !== "dev" && environment !== "live") return errorResponse(new Error("未知分区"));
  let selection: Selection | undefined;
  if (request.method === "POST") {
    try {
      const body = await readJsonBody(request, 1024);
      if (!valid(body)) return errorResponse(new Error("队伍、名册版本或战术无效"));
      selection = body;
    } catch (error) {
      return errorResponse(new Error("战术请求格式无效"), error instanceof PayloadTooLargeError ? 413 : 400);
    }
  }
  let store: TacticsStore | undefined;
  try {
    store = new TacticsStore(repositoryRoot(), environment);
    const now = Date.now();
    if (selection) {
      if (!store.accept(selection, now)) return errorResponse(new Error("队伍已变化或状态已过期，请刷新后再选择"), 409);
      return Response.json({ ok: true, policy: selection.policy, status: "accepted" }, { status: 202, headers: noStoreHeaders });
    }
    const teams = store.current(now);
    const validForMs = teams.length ? Math.min(...teams.map(team => team.expires - now)) : 0;
    return Response.json({ ok: true, environment, validForMs, teams: teams.map(project) }, { headers: noStoreHeaders });
  } catch (error) {
    console.error(`[botfleet:${environment}] 战术存储不可用`, error);
    return errorResponse(new Error("战术存储不可用，请检查协调器"), 503);
  } finally {
    store?.close();
  }
}

export { handle as GET, handle as POST };
