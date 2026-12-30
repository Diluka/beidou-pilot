import type { NextRequest } from "next/server.js";
import { requireMcpAuth } from "../../../lib/auth.ts";
import { handleCatalogMcp } from "../../../lib/catalog/mcp.ts";
import { noStoreHeaders } from "../../../lib/http.ts";

async function handle(request: NextRequest) {
  // 无状态查询不提供独立的 SSE 订阅或可删除的会话。
  const response = requireMcpAuth(request) ?? (request.method === "POST"
    ? await handleCatalogMcp(request)
    : new Response(null, { status: 405, headers: { Allow: "POST" } }));
  response.headers.set("Cache-Control", noStoreHeaders["Cache-Control"]);
  return response;
}

export { handle as POST, handle as GET, handle as DELETE };
