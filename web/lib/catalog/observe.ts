import { runText, workbenchProgram } from "../processes.ts";
import { z } from "zod";

type Section = "appearance" | "stats" | "skills" | "equipment" | "inventory";
export type ReadFacts = (bot: string, sections: Section[]) => Promise<unknown>;

// Both the director and the catalog request fresh client facts. Only the catalog can
// persist a projection; never answer a live conversation from a previous observation.
async function inspect(bot: string, ...args: string[]) {
  const result = await runText(workbenchProgram(), [bot, "inspect", ...args], 4000);
  if (result.code !== 0) return;
  const envelope: unknown = JSON.parse(result.stdout);
  if (envelope && typeof envelope === "object" && "ok" in envelope && envelope.ok === true && "data" in envelope) {
    return envelope.data;
  }
}

export const readFacts: ReadFacts = (bot, sections) => inspect(bot, "chat", "--sections", ...sections);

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
  const location = stage.safeParse(await inspect(bot, "stage").catch(() => undefined));
  return { checkedAt, facts: details.data, stage: location.data };
}
