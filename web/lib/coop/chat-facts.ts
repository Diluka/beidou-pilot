import type { ReadFacts } from "../catalog/observe.ts";
import type { ReadGameInfo } from "../game-info.ts";
import type { reference } from "../tools/reference.ts";
export type { ReadFacts } from "../catalog/observe.ts";
import { chatInput } from "../tools/director.ts";
import { factTools, isLookup, observeTools, type FactArgs, type FactTool } from "../tools/facts.ts";
import type { ChatActor } from "./chat-mailbox.ts";
import type { ChatDetail, ChatQuery } from "./chat-log-view.ts";

export type ModelCall = { toolName: string; toolCallId: string; input: unknown; invalid?: boolean; providerExecuted?: boolean };
type Lookup = { entry: ChatQuery; tool: FactTool; args: FactArgs };
type Reference = { entry: ChatQuery; tool: ReturnType<typeof reference>; query: string };

export async function queryFacts(calls: ModelCall[], cast: Map<string, ChatActor>, round: ChatDetail,
  read: ReadFacts | undefined, signal: AbortSignal, readInfo?: ReadGameInfo) {
  const groups = new Map<ChatActor, Lookup[]>();
  const references: Reference[] = [];
  const ids = new Set<string>();
  const limit = 12;
  round.queries = calls.slice(0, limit).map(({ toolName, toolCallId, input }) => ({
    id: toolCallId.slice(0, 128), name: toolName.slice(0, 80),
    actor: input && typeof input === "object" && "actor" in input && typeof input.actor === "string" ? input.actor.slice(0, 64) : "",
    arguments: (JSON.stringify(input) ?? "").slice(0, 512), state: "rejected",
  }));
  round.queryCount = round.queries.length;
  if (calls.length > limit) return "一轮工具查询过多";
  // Validate every call before reading anything. No early speech in a lookup batch.
  for (const [index, call] of calls.entries()) {
    const { toolName, toolCallId, input } = call;
    if (!isLookup(toolName) || call.invalid || call.providerExecuted || !toolCallId || toolCallId.length > 128 || ids.has(toolCallId)) {
      return "工具查询无效或混入发言";
    }
    ids.add(toolCallId);
    const tool = factTools[toolName];
    const entry = round.queries[index];
    entry.scope = tool.scope;
    if (tool.scope === "reference") {
      const parsed = tool.inputSchema.safeParse(input);
      if (!parsed.success) return "图鉴查询参数不符合约定";
      references.push({ entry, tool, query: parsed.data.query });
      continue;
    }
    const parsed = chatInput(tool).safeParse(input);
    if (!parsed.success) return "查询参数不符合约定";
    const { actor: name, ...args } = parsed.data;
    const actor = cast.get(name);
    if (!actor) return "查询角色不在本轮收件人中";
    const group = groups.get(actor) ?? [];
    group.push({ entry, tool, args });
    groups.set(actor, group);
  }
  if (groups.size && !read) return "本轮现场查询不可用";
  for (const entry of round.queries) entry.state = "pending";
  const batches = read ? Array.from(groups, ([actor, group]) => queryActor(actor, group, signal, read)) : [];
  if (references.length) batches.push(queryReferences(references, signal, readInfo));
  await Promise.all(batches);
}

async function queryActor(actor: ChatActor, group: Lookup[], signal: AbortSignal, read: ReadFacts) {
  const start = performance.now();
  const observation = await observeTools(actor.bot, group.map(task => task.tool), actor, read);
  signal.throwIfAborted();
  for (const { entry, tool, args } of group) {
    const fact = tool.execute(observation, args);
    entry.state = fact.status;
    entry.elapsedMs = Math.round(performance.now() - start);
    entry.result = JSON.stringify(fact);
  }
}

async function queryReferences(group: Reference[], signal: AbortSignal, readInfo?: ReadGameInfo) {
  const start = performance.now();
  // Only the live director wires in the local reader. Synthetic evaluations never consult real resources.
  const requests = group.map(({ tool, query }) => ({ kind: tool.kind, query }));
  const results = readInfo ? await readInfo(requests, signal).catch(() => []) : [];
  signal.throwIfAborted();
  for (const [index, { entry, tool, query }] of group.entries()) {
    const fact = tool.execute(query, results[index]);
    entry.state = fact.status;
    entry.elapsedMs = Math.round(performance.now() - start);
    entry.result = JSON.stringify(fact);
  }
}
