import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { WebStandardStreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/webStandardStreamableHttp.js";
import type { CallToolResult } from "@modelcontextprotocol/sdk/types.js";
import { z } from "zod";
import { CatalogUnavailable, queryCatalog } from "./catalog/query.ts";
import { catalogQuerySchema } from "./catalog/types.ts";
import {
  cancelOperation, executableActions, getOperation, listOperations, OperationError,
  parseOperationRole, readOperation, submitOperation,
} from "./operations.ts";

const role = z.string().describe("带分区的工作台标识，如 dev/NAME 或 live/NAME");
const jobInput = z.strictObject({ id: z.string().describe("作业 ID，不是游戏请求编号") });

// 只声明 MCP 暴露的字段和类型；各动作的字段组合、取值范围和默认值由共享的 parseActionRequest 决定。
const actionInput = z.strictObject({
  role,
  request: z.strictObject({
    action: z.enum(executableActions),
    ref: z.string().optional().describe("open/build/rebuild 的本地代码版本"),
    skipCi: z.boolean().optional().describe("open/build/rebuild 跳过 CI"),
    reuseImage: z.boolean().optional().describe("open/rebuild 复用镜像"),
    seconds: z.number().optional().describe("仅 bot-start 恢复或复用主控时可用；入图自动常驻，通常无需指定"),
    kind: z.string().optional().describe("bot 必填 follow/status/kpq；狩猎和停止用 action=hunt/idle；move 必填 map/npc/platform/player/portal"),
    target: z.string().optional().describe("move 的目的地或 bot follow 的目标，必填"),
    ttl: z.number().optional().describe("bot 指令有效秒数，交接或过场时须为正数"),
    mode: z.string().optional().describe("combat 必填 area_continuous/area_single/objects"),
    halfWidth: z.number().optional().describe("combat 必填区域半宽"),
    halfHeight: z.number().optional().describe("combat 必填区域半高"),
    objectIds: z.string().optional().describe("combat objects 必填，英文逗号分隔的怪物实例 ID"),
    mobIds: z.string().optional().describe("combat/hunt 主攻怪物模板 ID，英文逗号分隔，须配合 mapId"),
    mapId: z.number().optional().describe("主攻怪物所在地图；hunt 可单独指定当前地图 ID，换图后不再执行"),
    hpFloor: z.number().optional().describe("combat/hunt 的 HP 下限比例"),
    skillId: z.number().optional().describe("move 沿途防御、combat 攻击或 hunt 单体技能 ID"),
    areaSkillId: z.number().optional().describe("hunt 群攻技能 ID"),
    proximityRange: z.number().optional().describe("move/combat 搭配 skillId 的代理射程"),
    avoidDamage: z.boolean().optional().describe("move/hunt 沿途防御"),
    sceneGeneration: z.number().optional().describe("组队操作必填，取自 party 视图的场景代次"),
    partyGeneration: z.number().optional().describe("组队操作必填，取自 party 视图的队伍代次"),
    targetId: z.number().optional().describe("party-invite 必填，同图玩家角色 ID"),
  }),
});

function failure(code: string, message: string): CallToolResult {
  const result = { ok: false, error: { code, message } };
  return { isError: true, structuredContent: result, content: [{ type: "text", text: JSON.stringify(result) }] };
}

async function respond<T extends object>(run: () => T | Promise<T>): Promise<CallToolResult> {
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
  const server = new McpServer({ name: "beidou-workbenches", version: "1.0.0" });
  const readOnly = { readOnlyHint: true, openWorldHint: false };
  const write = { readOnlyHint: false, destructiveHint: true, idempotentHint: false };
  server.registerTool(
    "search_workbenches",
    {
      description: "查询指定分区的工作台档案。列表仅展示武器和命中的技能、装备；用不带分区的工作台名 name 精确查询完整详情。unknownCount 表示无法判断是否匹配的数量。",
      inputSchema: catalogQuerySchema, annotations: readOnly,
    },
    query => respond(() => queryCatalog(query)),
  );
  server.registerTool(
    "submit_workbench_action",
    {
      description: '提交一次工作台动作，如 request: {"action":"open"}。提交不代表完成，请按返回的 job.id 查询，不要自动重试。',
      inputSchema: actionInput, annotations: write,
    },
    ({ role, request }) => respond(() => submitOperation(parseOperationRole(role), request, "agent")),
  );
  server.registerTool(
    "get_workbench_status",
    {
      description: "读取工作台当前状态（默认 status）、游戏快照、队伍或任务。",
      inputSchema: z.strictObject({ role, view: z.enum(["status", "snapshot", "party", "quests"]).optional() }),
      annotations: readOnly,
    },
    ({ role, view }) => respond(() => readOperation(parseOperationRole(role), view)),
  );
  server.registerTool(
    "list_workbench_jobs",
    { description: "列出该工作台各入口提交的近期作业及来源。", inputSchema: z.strictObject({ role }), annotations: readOnly },
    ({ role }) => respond(() => listOperations(parseOperationRole(role))),
  );
  server.registerTool(
    "get_workbench_job",
    { description: "按作业 ID 查看进度和结果。", inputSchema: jobInput, annotations: readOnly },
    ({ id }) => respond(() => getOperation(id)),
  );
  server.registerTool(
    "cancel_workbench_job",
    {
      description: "按作业 ID 请求停止可取消的移动、战斗或狩猎，随后查询作业确认结果。不要自动重试。",
      inputSchema: jobInput, annotations: write,
    },
    ({ id }) => respond(() => cancelOperation(id, "agent")),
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
