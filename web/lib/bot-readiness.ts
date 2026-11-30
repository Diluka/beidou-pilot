export interface BotReadiness {
  ready: boolean | null;
  reason: string | null;
}

export function parseBotctlReadiness(value: unknown): BotReadiness {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new Error("机器人就绪状态格式无效。");
  }
  const payload = value as Record<string, unknown>;
  if (
    Object.keys(payload).some((key) => key !== "ready" && key !== "reason") ||
    typeof payload.ready !== "boolean" ||
    (payload.reason !== null && typeof payload.reason !== "string")
  ) {
    throw new Error("机器人就绪状态格式无效。");
  }
  return { ready: payload.ready, reason: payload.reason };
}

export function botCommandAvailability(readiness: BotReadiness | null): {
  enabled: boolean;
  message: string;
  warning: boolean;
} {
  if (!readiness) {
    return { enabled: false, message: "机器人就绪状态未知：正在查询当前角色。", warning: true };
  }
  if (readiness.ready === true) {
    return {
      enabled: true,
      message: readiness.reason ? `机器人已就绪：${readiness.reason}` : "机器人已就绪，可以发送快捷指令。",
      warning: false,
    };
  }
  if (readiness.ready === false) {
    return {
      enabled: false,
      message: `机器人未就绪：${readiness.reason || "尚无可确认的命令消费者。"}`,
      warning: true,
    };
  }
  return {
    enabled: false,
    message: `机器人就绪状态未知：${readiness.reason || "查询没有返回可确认结果。"}`,
    warning: true,
  };
}
