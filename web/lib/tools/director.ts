import { z } from "zod";
import { factTools, type FactTool } from "./facts.ts";

export const speech = z.strictObject({ actor: z.string(), text: z.string().min(1).max(60) });

// The model sees only the recipients in this turn. At dispatch the live cast is authoritative.
export function chatInput(tool: FactTool, actor: z.ZodType<string> = z.string()) {
  return tool.inputSchema.extend({ actor });
}

// Deliberately omit execute: validate the whole batch before issuing any reads or sending a line.
export function directorTools(recipients: string[], answerOnly: boolean) {
  const actor = z.enum(recipients);
  const subject = actor.describe("要查谁就填谁的名字。观察队友时填被观察的队友，不填观察者。");
  const reads = answerOnly ? {} : Object.fromEntries(Object.entries(factTools).map(([name, tool]) => [name, {
    description: tool.description, inputSchema: tool.scope === "reference" ? tool.inputSchema : chatInput(tool, subject),
  }]));
  return {
    sendMessage: {
      description: "由一名实际收件角色在原对话中发一句纯文本，不执行游戏指令。",
      inputSchema: speech.extend({ actor }),
    },
    ...reads,
  };
}
