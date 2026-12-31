import type { ReadFacts } from "../catalog/observe.ts";
export type { ReadFacts } from "../catalog/observe.ts";
import { chatInput } from "../tools/director.ts";
import { factTools, isLookup, observeTools, type FactArgs, type FactTool } from "../tools/facts.ts";
import type { ChatActor } from "./chat-mailbox.ts";
import type { ChatDetail, ChatQuery } from "./chat-log-view.ts";

export type ModelCall = { toolName: string; toolCallId: string; input: unknown; invalid?: boolean; providerExecuted?: boolean };
type Lookup = { entry: ChatQuery; tool: FactTool; args: FactArgs };

export async function queryFacts(calls: ModelCall[], cast: Map<string, ChatActor>, round: ChatDetail,
  read: ReadFacts, signal: AbortSignal) {
  const groups = new Map<ChatActor, Lookup[]>();
  const ids = new Set<string>();
  const limit = 12;
  round.queries = calls.slice(0, limit).map(({ toolName, toolCallId, input }) => ({
    id: toolCallId.slice(0, 128), name: toolName.slice(0, 80),
    actor: input && typeof input === "object" && "actor" in input && typeof input.actor === "string" ? input.actor.slice(0, 64) : "",
    arguments: (JSON.stringify(input) ?? "").slice(0, 512), state: "rejected",
  }));
  round.queryCount = round.queries.length;
  if (calls.length > limit) return "一轮状态查询过多";
  // Validate every call before reading anything. No early speech in a lookup batch.
  for (const [index, call] of calls.entries()) {
    const { toolName, toolCallId, input } = call;
    if (!isLookup(toolName) || call.invalid || call.providerExecuted || !toolCallId || toolCallId.length > 128 || ids.has(toolCallId)) {
      return "状态查询无效或混入发言";
    }
    ids.add(toolCallId);
    const tool = factTools[toolName];
    const parsed = chatInput(tool).safeParse(input);
    if (!parsed.success) return "查询参数不符合约定";
    const { actor: name, ...args } = parsed.data;
    const actor = cast.get(name);
    if (!actor) return "查询角色不在本轮收件人中";
    const entry = round.queries[index];
    entry.scope = tool.scope;
    const group = groups.get(actor) ?? [];
    group.push({ entry, tool, args });
    groups.set(actor, group);
  }
  for (const entry of round.queries) entry.state = "pending";
  await Promise.all(Array.from(groups, async ([actor, group]) => {
    const start = performance.now();
    const observation = await observeTools(actor.bot, group.map(task => task.tool), actor, read);
    signal.throwIfAborted();
    for (const { entry, tool, args } of group) {
      const fact = tool.execute(observation, args);
      entry.state = fact.status;
      entry.elapsedMs = Math.round(performance.now() - start);
      entry.result = JSON.stringify(fact);
    }
  }));
}
