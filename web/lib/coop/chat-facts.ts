import type { ModelMessage } from "ai";
import { runText, workbenchProgram } from "../processes.ts";
import type { ChatMessage } from "./chat-mailbox.ts";
import type { ChatDetail, ChatQuery } from "./chat-log-view.ts";

export const lookups = {
  getCharacterStats: { section: "stats", description: "查本人当前 HP、MP、四维、经验、剩余 AP/SP、金币、所在地图及频道。" },
  getSkills: { section: "skills", description: "查本人已学技能及等级。query 可填技能名片段或编号；不确定名称时省略。" },
  getEquipment: { section: "equipment", description: "查本人穿戴的普通装备与实例属性、强化情况。query 可填部位、名称或编号。" },
  getInventory: { section: "inventory", description: "查本人背包的物品、数量和容量，不含已穿戴装备。query 可填物品名片段或编号；泛称或别名请省略。" },
} as const;

type Section = (typeof lookups)[keyof typeof lookups]["section"];
export type ReadFacts = (bot: string, sections: Section[]) => Promise<unknown>;
export type ModelCall = { toolName: string; toolCallId: string; input: unknown; invalid?: boolean; providerExecuted?: boolean; owner?: string };
type Lookup = { entry: ChatQuery; section: Section; query?: string };

function record(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

// Only a bound workbench id and fixed domain names ever reach the process boundary.
export const readFacts: ReadFacts = async (bot, sections) => {
  const result = await runText(workbenchProgram(), [bot, "inspect", "chat", "--sections", ...sections], 4000);
  if (result.code !== 0) return;
  const envelope: unknown = JSON.parse(result.stdout);
  if (record(envelope) && envelope.ok === true) return envelope.data;
};

// The CLI already projects game values. Search locally, never send a user's query to a shell.
function select(section: Section, data: unknown, query?: string) {
  if (!record(data)) return;
  if (section === "stats") return data;
  if (!Array.isArray(data.items) || typeof data.complete !== "boolean") return;
  const search = query?.trim().toLowerCase();
  const rows: unknown[] = data.items;
  if (!rows.every(record) || rows.some(item => !Number.isSafeInteger(item.id))) return;
  const byName = search && !/^\d+$/.test(search);
  const matches = search ? rows.filter(item => String(item.id) === search || [item.name, item.part].some(
    value => typeof value === "string" && value.toLowerCase().includes(search))) : rows;
  // A colloquial name need not be a substring of the game's actual name. Show alternatives
  // from this actor instead of treating a failed text search as proof they have none.
  const fallback = !!byName && matches.length === 0 && rows.length > 0;
  const source = fallback ? rows : matches;
  let size = 0, count = 0;
  for (const item of source) {
    size += JSON.stringify(item).length;
    if (size > 6000) break;
    count++;
  }
  const omitted = source.length - count;
  return { complete: data.complete && !omitted && !(byName && rows.some(item => !item.name)),
    items: source.slice(0, count), omitted, fallback: fallback ? "名称未直接匹配，以下是本人该类记录，按实际名称核对" : undefined,
    capacities: section === "inventory" ? data.capacities : undefined };
}

export function isLookup(name: string): name is keyof typeof lookups {
  return Object.hasOwn(lookups, name);
}

export async function queryFacts(calls: ModelCall[], cast: Map<string, ChatMessage>, round: ChatDetail,
  read: ReadFacts, signal: AbortSignal) {
  const groups = new Map<ChatMessage, Lookup[]>();
  const ids = new Set<string>();
  const limit = 12;
  round.queries = calls.slice(0, limit).map(({ toolName, toolCallId, input }) => ({
    id: toolCallId.slice(0, 128), name: toolName.slice(0, 80),
    actor: record(input) && typeof input.actor === "string" ? input.actor.slice(0, 64) : "",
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
    const section = lookups[toolName].section;
    if (!record(input) || typeof input.actor !== "string" || Object.keys(input).some(k => k !== "actor" && k !== "query") ||
        (input.query !== undefined && (section === "stats" || typeof input.query !== "string" || input.query.length > 64))) {
      return "查询参数不符合约定";
    }
    const message = cast.get(input.actor);
    if (!message) return "查询角色不在本轮收件人中";
    const group = groups.get(message) ?? [];
    group.push({ entry: round.queries[index], section, query: input.query });
    groups.set(message, group);
  }
  if (groups.size > 3) return "一轮最多三名角色查询后发言";
  for (const entry of round.queries) entry.state = "pending";
  return Promise.all(Array.from(groups, async ([{ actor }, group]) => {
    const start = performance.now();
    // Each client is observed once, even if several tools need the same inventory.
    const sections = [...new Set(group.map(task => task.section))];
    // Read failures are per actor. Only send the unavailable status, never stderr or raw exceptions.
    const data = await read(actor.bot, sections).catch(() => undefined);
    signal.throwIfAborted();
    const valid = record(data) && data.character_id === actor.characterId && data.name === actor.name;
    for (const { entry, section, query } of group) {
      const facts = valid ? select(section, data[section], query) : undefined;
      entry.state = facts ? "ok" : "unavailable";
      entry.elapsedMs = Math.round(performance.now() - start);
      entry.result = JSON.stringify({ actor: actor.name, status: entry.state, query, [section]: facts });
    }
    // A model continuation sees exactly one owner's calls and results. Never replay
    // another actor's tool arguments, private observations or draft text into it.
    const messages: ModelMessage[] = [{
      role: "assistant", content: group.map(({ entry, query }) => ({ type: "tool-call", toolName: entry.name,
        toolCallId: entry.id, input: { actor: actor.name, query } })),
    }, {
      role: "tool", content: group.map(({ entry }) => ({ type: "tool-result", toolName: entry.name,
        toolCallId: entry.id, output: { type: "text", value: entry.result! } })),
    }];
    return { actor, messages };
  }));
}
