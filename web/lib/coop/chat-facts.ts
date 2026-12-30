import { runText, workbenchProgram } from "../processes.ts";
import type { ChatActor } from "./chat-mailbox.ts";
import type { ChatDetail, ChatQuery } from "./chat-log-view.ts";

export const lookups = {
  getLocation: { section: "location", description: "观察目标角色所在地图及游戏频道。队友可按情境引用。" },
  getAppearance: { section: "appearance", description: "辨认目标角色穿戴的装备和武器叫什么，返回外观名称与部位。可按部位、名称或编号查，不含属性或被时装遮住的装备。" },
  getCharacterStats: { section: "stats", description: "查角色当前 HP、MP、四维、经验、剩余 AP/SP、金币。" },
  getSkills: { section: "skills", description: "查本人已学技能及等级。query 可填技能名片段或编号；不确定名称时省略。" },
  getEquipment: { section: "equipment", description: "仅供本人核实实装的数值、加成、强化情况。辨认穿戴用 getAppearance，实装可能被时装遮挡。query 可填部位、名称或编号。" },
  getInventory: { section: "inventory", description: "查本人背包的物品、数量和容量，不含已穿戴装备。totals 已合计同编号各格的数量。query 可填物品名片段或编号；查多种、泛称或别名时省略。" },
} as const;

type Section = (typeof lookups)[keyof typeof lookups]["section"];
export type ReadFacts = (bot: string, sections: Exclude<Section, "location">[]) => Promise<unknown>;
export type ModelCall = { toolName: string; toolCallId: string; input: unknown; invalid?: boolean; providerExecuted?: boolean };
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
function select(section: Exclude<Section, "location">, data: unknown, query?: string) {
  if (!record(data)) return;
  if (section === "stats") {
    // Public level and job already come from the profile, not a private observation.
    const stats = { ...data };
    delete stats.level;
    delete stats.job;
    return Object.keys(stats).length ? stats : undefined;
  }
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
  const complete = data.complete && !omitted && !(byName && rows.some(item => !item.name));
  const items = source.slice(0, count);
  const selection = { complete, omitted,
    items: section === "appearance" ? items.map(({ id, name, slot, part }) => ({ id, name, slot, part })) : items,
    fallback: fallback ? "名称未直接匹配，以下是本人该类记录，按实际名称核对" : undefined };
  if (section !== "inventory") return selection;
  // Aggregate only within this actor and item id. Unknown quantities are not zero stacks.
  const totals = new Map<number, { id: number; name: string | null; quantity: number | null }>();
  if (complete) for (const item of source) {
    const id = Number(item.id);
    const total = totals.get(id) ?? { id, name: typeof item.name === "string" ? item.name : null, quantity: 0 };
    total.quantity = total.quantity !== null && typeof item.quantity === "number" ? total.quantity + item.quantity : null;
    totals.set(id, total);
  }
  return { ...selection, capacities: data.capacities, totals: complete ? [...totals.values()] : undefined };
}

export function isLookup(name: string): name is keyof typeof lookups {
  return Object.hasOwn(lookups, name);
}

export async function queryFacts(calls: ModelCall[], cast: Map<string, ChatActor>, round: ChatDetail,
  read: ReadFacts, signal: AbortSignal) {
  const groups = new Map<ChatActor, Lookup[]>();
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
        (input.query !== undefined && (section === "stats" || section === "location" || typeof input.query !== "string" || input.query.length > 64))) {
      return "查询参数不符合约定";
    }
    const actor = cast.get(input.actor);
    if (!actor) return "查询角色不在本轮收件人中";
    const entry = round.queries[index];
    entry.scope = section === "location" || section === "appearance" ? "observable" : "private";
    const group = groups.get(actor) ?? [];
    group.push({ entry, section, query: input.query });
    groups.set(actor, group);
  }
  for (const entry of round.queries) entry.state = "pending";
  await Promise.all(Array.from(groups, async ([actor, group]) => {
    const start = performance.now();
    // Each client is observed once, even if several tools need the same inventory.
    const sections = [...new Set(group.map(task => task.section).filter(s => s !== "location"))];
    // Read failures are per actor. Only send the unavailable status, never stderr or raw exceptions.
    const data = sections.length ? await read(actor.bot, sections).catch(() => undefined) : undefined;
    signal.throwIfAborted();
    const valid = record(data) && data.character_id === actor.characterId && data.name === actor.name;
    for (const { entry, section, query } of group) {
      let facts;
      if (section === "location") {
        // The mailbox re-read this actor's heartbeat when checking the original recipient.
        const { mapId, mapName, channel } = actor;
        if (mapId !== undefined || mapName || channel !== undefined) facts = { mapId, mapName, channel };
      } else if (valid) facts = select(section, data[section], query);
      entry.state = facts ? "ok" : "unavailable";
      entry.elapsedMs = Math.round(performance.now() - start);
      entry.result = JSON.stringify({ actor: actor.name, scope: entry.scope, status: entry.state, query, [section]: facts });
    }
  }));
}
