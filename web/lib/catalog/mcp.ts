import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { WebStandardStreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/webStandardStreamableHttp.js";
import { CatalogUnavailable, queryCatalog } from "./query.ts";
import { catalogQuerySchema } from "./types.ts";

export async function handleCatalogMcp(request: Request): Promise<Response> {
  const server = new McpServer({ name: "beidou-workbenches", version: "1.0.0" });
  server.registerTool(
    "search_workbenches",
    {
      description: "查询指定分区的工作台档案。列表仅展示武器和命中的技能、装备；用不带分区的工作台名 name 精确查询完整详情。unknownCount 表示无法判断是否匹配的数量。",
      inputSchema: catalogQuerySchema,
      annotations: { readOnlyHint: true, openWorldHint: false },
    },
    (query) => {
      try {
        const result = { ok: true, ...queryCatalog(query) };
        return { structuredContent: result, content: [{ type: "text", text: JSON.stringify(result) }] };
      } catch (error) {
        // SDK 会把工具抛出的异常消息交给客户端，不转发内部路径和原始错误。
        const text = error instanceof CatalogUnavailable ? error.message : "工作台档案查询失败。";
        return { isError: true, content: [{ type: "text", text }] };
      }
    },
  );

  const transport = new WebStandardStreamableHTTPServerTransport({
    sessionIdGenerator: undefined,
    enableJsonResponse: true,
    maxRequestBodySize: 64 * 1024,
  });
  await server.connect(transport);
  try {
    return await transport.handleRequest(request);
  } finally {
    await server.close();
  }
}
