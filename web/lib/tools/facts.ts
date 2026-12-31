import { z } from "zod";
import { readFacts, type FactSection, type ReadFacts } from "../catalog/observe.ts";

type Subject = { name: string; characterId: number; mapId?: number; mapName?: string; channel?: number };
const sample = z.object({ character_id: z.int32().positive(), name: z.string().min(1) }).catchall(z.unknown());
type Observation = { subject: Subject; data?: z.infer<typeof sample> };
const filter = z.strictObject({ query: z.string().max(64).optional() });
const noFilter = z.strictObject({});
export type FactArgs = z.infer<typeof filter>;

// The registry owns business arguments only. Each adapter supplies its own target selector.
function fact(section: FactSection, description: string) {
  const scope: "observable" | "private" = section === "location" || section === "appearance" ? "observable" : "private";
  return {
    section, description, scope,
    inputSchema: section === "location" || section === "stats" ? noFilter : filter,
    execute({ subject, data }: Observation, { query }: FactArgs) {
      const { name, mapId, mapName, channel } = subject;
      const value = section !== "location" ? select(section, data?.[section], query) :
        mapId !== undefined || mapName || channel !== undefined ? { mapId, mapName, channel } : undefined;
      const status: "ok" | "unavailable" = value ? "ok" : "unavailable";
      return { actor: name, scope, status, query, [section]: value };
    },
  };
}

export const factTools = {
  getLocation: fact("location", "观察目标角色所在地图及游戏频道。队友可按情境引用。"),
  getAppearance: fact("appearance", "辨认目标角色穿戴的装备和武器叫什么，返回外观名称与部位。可按部位、名称或编号查，不含属性或被时装遮住的装备。"),
  getCharacterStats: fact("stats", "查角色当前 HP、MP、四维、经验、剩余 AP/SP、金币。"),
  getSkills: fact("skills", "查本人已学技能及等级。query 可填技能名片段或编号；不确定名称时省略。"),
  getEquipment: fact("equipment", "仅供本人核实实装的数值、加成、强化情况。辨认穿戴用 getAppearance，实装可能被时装遮挡。query 可填部位、名称或编号。"),
  getInventory: fact("inventory", "查本人背包的物品、数量和容量，不含已穿戴装备。完整时 totals 合计同编号各格的数量。query 可填物品名片段或编号；查多种、泛称或别名时省略。"),
};
export type FactTool = (typeof factTools)[keyof typeof factTools];

export function isLookup(name: string): name is keyof typeof factTools {
  return Object.hasOwn(factTools, name);
}

// One observation per recipient, even for repeated searches. Never replace the recipient with a new occupant.
export function observeTools(bot: string, tools: [FactTool]): Promise<Observation | undefined>;
export function observeTools(bot: string, tools: FactTool[], recipient: Subject, read: ReadFacts): Promise<Observation>;
export async function observeTools(bot: string, tools: FactTool[], recipient?: Subject, read: ReadFacts = readFacts): Promise<Observation | undefined> {
  const sections = new Set(tools.map(tool => tool.section));
  // The director already has a verified heartbeat, even if it contains no location.
  if (recipient) sections.delete("location");
  if (recipient && !sections.size) return { subject: recipient };
  // One failed client must not suppress another recipient's answer or expose host diagnostics.
  const data = sample.safeParse(await read(bot, [...sections]).catch(() => undefined)).data;
  if (recipient) {
    const matches = data?.character_id === recipient.characterId && data.name === recipient.name;
    return { subject: recipient, data: matches ? data : undefined };
  }
  if (!data) return;
  const subject: Subject = { characterId: data.character_id, name: data.name };
  if (sections.has("location")) {
    const place = location.safeParse(data.location).data;
    if (!place) return;
    subject.mapId = place.map_id;
    subject.mapName = place.map_name ?? undefined;
    subject.channel = place.channel ?? undefined;
  }
  return { subject, data };
}

// Only game fields cross either tool boundary. Level and class are already in the public profile.
const location = z.object({
  map_id: z.int32().nonnegative(), map_name: z.string().nullish(), channel: z.int().min(1).max(20).nullish(),
});
const stat = z.number().nullish();
const stats = z.object({
  hp: stat, max_hp: stat, mp: stat, max_mp: stat, strength: stat, dexterity: stat, intelligence: stat,
  luck: stat, ability_points: stat, skill_points: stat, experience: stat, mesos: stat,
});
const numbers = z.record(z.string(), z.number().nullable()).nullish();
const list = z.object({
  complete: z.boolean(), capacities: numbers,
  items: z.array(z.object({
    id: z.int(), name: z.string().nullish(), part: z.string().nullish(), slot: stat,
    level: stat, master_level: stat, resource: numbers, attributes: numbers, inventory_type: stat, quantity: stat,
  })),
});

// The client service already projects native values. Search the current character's sample locally.
function select(section: Exclude<FactSection, "location">, raw: unknown, query?: string) {
  if (section === "stats") {
    const values = stats.safeParse(raw).data;
    return values && Object.keys(values).length ? values : undefined;
  }
  const data = list.safeParse(raw).data;
  if (!data) return;
  const search = query?.trim().toLowerCase();
  const rows = data.items;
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
    const id = item.id;
    const total = totals.get(id) ?? { id, name: item.name ?? null, quantity: 0 };
    total.quantity = total.quantity !== null && item.quantity != null ? total.quantity + item.quantity : null;
    totals.set(id, total);
  }
  return { ...selection, capacities: data.capacities, totals: complete ? [...totals.values()] : undefined };
}
