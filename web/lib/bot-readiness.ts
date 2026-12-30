export interface BotReadiness {
  ready: boolean | null;
  canReceive?: boolean;
  reason: string | null;
  management?: string;
}

function unconfirmedSessions(reason: string | null) {
  return reason === "unknown_script_running" || reason === "native_script_ambiguous" || reason === "native_scripts_invalid";
}

export function controllerStatus(readiness: BotReadiness | null) {
  if (readiness?.ready === true) return "机器人已就绪";
  if (readiness?.ready !== false) return "机器人状态未知";
  if (unconfirmedSessions(readiness.reason)) return "脚本占用待核对";
  if (readiness.reason === "stale_bridge_state") return "机器人状态待确认";
  if (readiness.canReceive) return "主控交接中 · 可发令";
  return readiness.reason === "state_stale" ? "机器人状态过期" : "机器人未就绪";
}

// status 与 script status 并行采样。STARTING 也可能是此前已有快照，但原生更新暂时中断。
export function nativeSampleStale(payload: unknown, bot: BotReadiness) {
  if (!payload || typeof payload !== "object" || !("ok" in payload) || payload.ok !== true || !("data" in payload)) return false;
  const data = payload.data;
  if (!data || typeof data !== "object" || !("running" in data) || data.running !== true) return false;
  return bot.reason === "stale_bridge_state" || ("stage" in data && data.stage === "STARTING" &&
    "unavailable" in data && Array.isArray(data.unavailable) && data.unavailable.includes("原生观察状态尚未恢复有效采样。"));
}

export function parseBotctlReadiness(value: unknown): BotReadiness {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new Error("机器人就绪状态格式无效。");
  }
  const payload = value as Record<string, unknown>;
  if (
    Object.keys(payload).some((key) => !["ready", "reason", "management", "can_receive"].includes(key)) ||
    (payload.can_receive !== undefined && typeof payload.can_receive !== "boolean") ||
    (payload.management !== undefined && typeof payload.management !== "string") ||
    typeof payload.ready !== "boolean" ||
    (payload.reason !== null && typeof payload.reason !== "string")
  ) {
    throw new Error("机器人就绪状态格式无效。");
  }
  return { ready: payload.ready, reason: payload.reason,
    ...(payload.can_receive !== undefined && { canReceive: payload.can_receive }),
    ...(payload.ready && typeof payload.management === "string" && { management: payload.management }) };
}

export function botCommandAvailability(readiness: BotReadiness | null): {
  enabled: boolean;
  message: string;
  warning: boolean;
  stopOnly?: true;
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
    if (unconfirmedSessions(readiness.reason)) {
      return {
        enabled: false, warning: true, stopOnly: true,
        message: "无法确认脚本占用情况。请先用 script status 核对当前会话和输入占用，不要重复启动机器人。",
      };
    }
    if (readiness.reason === "stale_bridge_state") {
      return {
        enabled: false,
        message: "原生采样已过期（stale_bridge_state），暂时无法确认机器人状态。页面会自动刷新，请勿重复提交指令。",
        warning: true,
      };
    }
    if (readiness.canReceive === true) {
      return { enabled: true, warning: true, message: "主控交接中，可以发送指令。只保留最新指令，排队不代表已执行。" };
    }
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
