import { callClient } from "../client-service.ts";
import { z } from "zod";

export type FactSection = "location" | "appearance" | "stats" | "skills" | "equipment" | "inventory";
export type ReadFacts = (bot: string, sections: FactSection[]) => Promise<unknown>;

// Both the director and the catalog request fresh client facts. Only the catalog can
// persist a projection; never answer a live conversation from a previous observation.
export const readFacts: ReadFacts = async (bot, sections) => {
  const result = await callClient(bot, { action: "facts", sections }, 4000);
  if (result.ok) return result.data;
};

const item = { id: z.int32().positive(), name: z.string().nullable() };
const facts = z.object({
  character_id: z.int32().positive(), name: z.string(),
  skills: z.object({ complete: z.boolean(), items: z.array(z.object({ ...item, level: z.int().positive() })) }).nullish(),
  equipment: z.object({ complete: z.boolean(), items: z.array(z.object({ ...item, slot: z.int().negative() })) }).nullish(),
});
const stage = z.object({
  stage: z.literal("IN_GAME"), instance_id: z.string(), client: z.object({ run_id: z.string() }),
  character: z.object({ id: z.int32().positive() }), channel: z.int().min(1).max(20),
});

export async function readDetails(bot: string) {
  // The native read lane is shared. Query distinct domains sequentially, even without a Bot.
  const checkedAt = Date.now();
  const details = facts.safeParse(await readFacts(bot, ["skills", "equipment"]).catch(() => undefined));
  const location = await callClient(bot, { action: "stage" }, 4000);
  return { checkedAt, facts: details.data, stage: location.ok ? stage.safeParse(location.data).data : undefined };
}
