export interface BotReadiness {
  ready: boolean | null;
  reason: string | null;
}

export function controllerStatus(readiness: BotReadiness | null) {
  if (readiness?.ready === true) return "机器人已就绪";
  if (readiness?.ready !== false) return "机器人状态未知";
  return readiness.reason === "state_stale" ? "机器人状态过期" : "机器人未就绪";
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
    if (readiness.reason === "state_stale") {
      return {
        enabled: false,
        message: "机器人状态已过期（state_stale），无法判断主控是否仍在运行。请刷新状态，入图后仍可请求停止当前动作。",
        warning: true,
      };
    }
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
