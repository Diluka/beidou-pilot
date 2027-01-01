import { z } from "zod";
import type { GameQuery } from "../game-info.ts";

const inputSchema = z.strictObject({
  query: z.string().max(64).refine(value => !/[\p{Cc}\p{Cs}\u2028\u2029]/u.test(value)).trim().min(1)
    .describe("原版名称、名称片段或十进制编号（字符串）。优先精确匹配，同名时按编号区分。"),
});
const identity = z.object({ id: z.int32().nonnegative(), name: z.string().max(128).nullable() });
const number = z.int().optional();
const attacks = { weaponAttack: number, magicAttack: number, weaponDefense: number, magicDefense: number };
const attributes = { strength: number, dexterity: number, intelligence: number, luck: number };
const description = z.string().max(256).optional();
const monster = identity.extend({
  level: number, maxHp: number, maxMp: number, exp: number, ...attacks, boss: z.boolean().optional(), undead: z.boolean().optional(),
  book: z.object({ description, maps: z.array(identity).max(20).optional(), rewards: z.array(identity).max(20).optional() }).optional(),
});
const item = identity.extend({
  category: z.enum(["equipment", "consume", "install", "etc", "cash", "pet"]), description,
  basePrice: number, slotMax: number, attackSpeed: number, upgradeSlots: number,
  requirements: z.object({ level: number, jobMask: number, ...attributes, pop: number }).optional(),
  stats: z.object({ ...attributes, ...attacks, maxHp: number, maxMp: number, accuracy: number, avoidability: number,
    hands: number, speed: number, jump: number }).optional(),
  effects: z.object({ hp: number, mp: number, hpPercent: number, mpPercent: number }).optional(),
});
const map = identity.extend({
  streetName: z.string().max(128).optional(), description, monsters: z.array(identity).max(12).optional(), npcs: z.array(identity).max(12).optional(),
});
const result = z.object({
  query: z.string(), match: z.enum(["id", "exact", "partial", "none"]), complete: z.boolean(), omitted: z.int().nonnegative(),
});
const response = z.discriminatedUnion("kind", [
  result.extend({ kind: z.literal("monster"), items: z.array(monster).max(5) }),
  result.extend({ kind: z.literal("item"), items: z.array(item).max(5) }),
  result.extend({ kind: z.literal("map"), items: z.array(map).max(5) }),
]);

export function reference(kind: GameQuery["kind"], description: string) {
  const scope = "reference";
  return {
    scope, kind, description, inputSchema,
    execute(query: string, raw: unknown) {
      const data = response.safeParse(raw).data;
      if (!data || data.kind !== kind || data.query !== query) return { kind, query, scope, status: "unavailable" } as const;
      return { ...data, scope, source: "local-original-img", status: "ok" } as const;
    },
  } as const;
}
