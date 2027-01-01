import { z } from "zod";
import { readFacts, type FactSection, type ReadFacts } from "../catalog/observe.ts";
import { reference } from "./reference.ts";

type Subject = {
  name: string; characterId: number; mapId?: number; mapName?: string; channel?: number;
  sceneGeneration?: number; party?: { id: number; generation: number };
};
const sample = z.object({ character_id: z.int32().positive(), name: z.string().min(1) }).catchall(z.unknown());
type Observation = { subject: Subject; data?: z.infer<typeof sample> };
const filter = z.strictObject({ query: z.string().max(64).optional() });
const noFilter = z.strictObject({});
export type FactArgs = z.infer<typeof filter>;

// The registry owns business arguments only. Each adapter supplies its own target selector.
function fact(section: FactSection, scope: "observable" | "private", inputSchema: typeof noFilter | typeof filter, description: string) {
  return {
    section, description, scope, inputSchema,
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
  getMonsterInfo: reference("monster", "查原版怪物图鉴：等级、最大生命、攻防、基础经验，以及有记载时的介绍、地图和奖励线索。不代表当前怪物、实得经验或服务端掉落表。"),
  getItemInfo: reference("item", "查原版道具图鉴：说明、药品效果、装备模板属性与要求、基础价等。不是背包持有量、实装属性或店内报价。"),
  getMapInfo: reference("map", "查原版地图图鉴：地区、地图名称、配置的怪物种类和 NPC。不是当前所见、实时数量或可达保证。"),
  getLocation: fact("location", "observable", noFilter, "观察目标角色所在地图及游戏频道。队友可按情境引用。"),
  getAppearance: fact("appearance", "observable", filter, "辨认目标角色穿戴的装备和武器叫什么，返回外观名称与部位。可按部位、名称或编号查，不含属性或被时装遮住的装备。"),
  getCharacterStats: fact("stats", "private", noFilter, "查角色当前 HP、MP、四维、经验、剩余 AP/SP、金币。"),
  getSkills: fact("skills", "private", filter, "查本人已学技能及等级。query 可填技能名片段或编号；不确定名称时省略。"),
  getEquipment: fact("equipment", "private", filter, "仅供本人核实实装的数值、加成、强化情况。辨认穿戴用 getAppearance，实装可能被时装遮挡。query 可填部位、名称或编号。"),
  getInventory: fact("inventory", "private", filter, "查本人背包的物品、数量和容量，不含已穿戴装备。完整时 totals 合计同编号各格的数量。query 可填物品名片段或编号；查多种、泛称或别名时省略。"),
  getParty: fact("party", "private", noFilter, "查本人队伍、队长和成员。self 是本人；缺名的成员仍在名册，不能据此推测是否在线。"),
  getQuests: fact("quests", "private", filter, "查本人普通任务。accepted 为已接，available 仅是静态候选，不保证现在能接。query 可填名称片段或任务编号。"),
  getNearbyPlayers: fact("players", "observable", filter, "查该角色在当前地图看到的其他玩家，包括同图队友。query 可填名字片段。不是队伍名册，不代表全服在线。"),
  getNearbyMonsters: fact("monsters", "observable", filter, "查该角色当前地图上观察到的活怪，按种类计数。query 可填名称片段或模板编号。要问正在打谁用 getCurrentActivity。"),
  getCurrentActivity: fact("activity", "private", noFilter, "查本人当前活动 kind 与阶段 phase。仅 fight 且有 target 才能说具体在打哪种怪，不证明命中或击杀。"),
};
type LookupTool = (typeof factTools)[keyof typeof factTools];
export type FactTool = Exclude<LookupTool, { scope: "reference" }>;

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
    if (!data || data.character_id !== recipient.characterId || data.name !== recipient.name) return { subject: recipient };
    // A new bridge sample can already be in another scene while the previous heartbeat is still fresh.
    if (data.map_id !== recipient.mapId || data.scene_generation !== recipient.sceneGeneration) {
      delete data.players;
      delete data.monsters;
      delete data.activity;
      delete data.party;
    }
    if (recipient.party && (recipient.party.id !== data.party_id || recipient.party.generation !== data.party_generation)) {
      delete data.party;
    }
    return { subject: recipient, data };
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
export const location = z.object({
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
const person = z.object({ name: z.string().nullable(), level: z.int().positive().nullable() });
const party = z.object({
  role: z.enum(["none", "leader", "member"]),
  members: z.array(person.extend({ self: z.boolean(), leader: z.boolean() })).max(6),
});
const quest = z.object({ id: z.int().positive(), name: z.string() });
const quests = z.object({ accepted: z.array(quest), available: z.array(quest), incomplete: z.boolean() });
const players = z.object({ complete: z.boolean(), items: z.array(person) });
const monster = z.object({ id: z.int32().positive().nullable(), name: z.string().nullable() });
const monsters = z.object({ complete: z.boolean(), items: z.array(monster.extend({ count: z.int().positive() })) });
export const activity = z.object({
  kind: z.enum(["idle", "move", "follow", "hunt", "combat", "maintenance", "kpq", "lpq", "dead", "busy"]),
  phase: z.enum(["idle", "starting", "active", "travel", "fight", "wait", "paused", "blocked"]),
  target: monster.optional(),
});

function bounded<T>(rows: T[]) {
  let size = 0, count = 0;
  for (const item of rows) {
    size += JSON.stringify(item).length;
    if (size > 6000) break;
    count++;
  }
  return { items: rows.slice(0, count), omitted: rows.length - count };
}

// The client service already projects native values. Search the current character's sample locally.
function select(section: Exclude<FactSection, "location">, raw: unknown, query?: string) {
  if (section === "stats") {
    const values = stats.safeParse(raw).data;
    return values && Object.keys(values).length ? values : undefined;
  }
  if (section === "party") return party.safeParse(raw).data;
  if (section === "activity") return activity.safeParse(raw).data;
  const search = query?.trim().toLowerCase();
  if (section === "quests") {
    const data = quests.safeParse(raw).data;
    if (!data) return;
    const matches = (row: z.infer<typeof quest>) => !search || String(row.id) === search || row.name.toLowerCase().includes(search);
    const accepted = data.accepted.filter(matches);
    // Give accepted quests priority and keep one shared budget, even with hundreds of candidates.
    const { items, omitted } = bounded([...accepted, ...data.available.filter(matches)]);
    return { accepted: items.slice(0, accepted.length), available: items.slice(accepted.length),
      omitted, incomplete: data.incomplete || omitted > 0 };
  }
  if (section === "players" || section === "monsters") {
    const data = (section === "players" ? players : monsters).safeParse(raw).data;
    if (!data) return;
    const byId = section === "monsters" && search && /^\d+$/.test(search);
    const rows = search ? data.items.filter(item => byId ? "id" in item && String(item.id) === search :
      item.name?.toLowerCase().includes(search)) : data.items;
    const { items, omitted } = bounded(rows);
    const unknown = search && data.items.some(item => byId ? !("id" in item) || item.id === null : !item.name);
    return { complete: data.complete && !omitted && !unknown, items, omitted };
  }
  const data = list.safeParse(raw).data;
  if (!data) return;
  const rows = data.items;
  const byName = search && !/^\d+$/.test(search);
  const matches = search ? rows.filter(item => String(item.id) === search || [item.name, item.part].some(
    value => typeof value === "string" && value.toLowerCase().includes(search))) : rows;
  // A colloquial name need not be a substring of the game's actual name. Show alternatives
  // from this actor instead of treating a failed text search as proof they have none.
  const fallback = !!byName && matches.length === 0 && rows.length > 0;
  const source = fallback ? rows : matches;
  const { items, omitted } = bounded(source);
  const complete = data.complete && !omitted && !(byName && rows.some(item => !item.name));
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
