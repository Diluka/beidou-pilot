import type { Environment } from "../fleet/protocol.ts";

const efforts = ["none", "minimal", "low", "medium", "high", "xhigh", "max"] as const;

export function chatConfig(environment: Environment, env: NodeJS.ProcessEnv) {
  const selected = env.BEIDOU_CHAT_ENVIRONMENTS?.split(",").map(value => value.trim());
  if (!selected?.includes(environment)) return;
  const baseURL = env.BEIDOU_CHAT_BASE_URL?.trim();
  const apiKey = env.BEIDOU_CHAT_API_KEY?.trim();
  const model = env.BEIDOU_CHAT_MODEL?.trim();
  const effort = env.BEIDOU_CHAT_REASONING?.trim();
  const reasoning = efforts.find(value => value === effort);
  if (!baseURL || !URL.canParse(baseURL) || !/^https?:\/\//i.test(baseURL) || !apiKey || !model || (effort && !reasoning)) {
    console.error(`[chat:${environment}] 对话未启用，请核对 BEIDOU_CHAT_* 配置。`);
    return;
  }
  return { baseURL, apiKey, model, reasoning };
}

export type ChatConfig = NonNullable<ReturnType<typeof chatConfig>>;
