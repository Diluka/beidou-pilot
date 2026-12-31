import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { WebStandardStreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/webStandardStreamableHttp.js";
import type { CallToolResult } from "@modelcontextprotocol/sdk/types.js";
import { CatalogUnavailable } from "./catalog/query.ts";
import { OperationError } from "./operations.ts";
import { workbenchTools } from "./tools/workbench.ts";

function failure(code: string, message: string): CallToolResult {
  const result = { ok: false, error: { code, message } };
  return { isError: true, structuredContent: result, content: [{ type: "text", text: JSON.stringify(result) }] };
}

async function respond(run: () => object | Promise<object>): Promise<CallToolResult> {
  try {
    const result = { ok: true, ...await run() };
    return { structuredContent: result, content: [{ type: "text", text: JSON.stringify(result) }] };
  } catch (error) {
    // SDK 会将未捕获的异常消息交给客户端，只转发可公开的业务错误。
    if (error instanceof OperationError) return failure(error.code, error.message);
    if (error instanceof CatalogUnavailable) return failure("catalog_unavailable", "角色档案尚未完成首次采集，请稍后刷新。");
    return failure("internal_error", "工作台操作失败，请核对状态。");
  }
}

export async function handleMcp(request: Request): Promise<Response> {
  const server = new McpServer({ name: "beidou-workbenches", version: "2.0.0" });
  workbenchTools((name, { description, inputSchema, readOnly, execute }) => {
    const annotations = readOnly ? { readOnlyHint: true, openWorldHint: false } :
      { readOnlyHint: false, destructiveHint: true, idempotentHint: false };
    server.registerTool<never, typeof inputSchema>(name, { description, inputSchema, annotations },
      input => respond(() => execute(input)));
  });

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
