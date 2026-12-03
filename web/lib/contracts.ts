import { parseCharacterIdentity, type CharacterIdentity } from "./quick-actions.ts";

export type WorkbenchEnvironment = "live" | "dev";

export interface WorkbenchRole {
  environment: WorkbenchEnvironment;
  name: string;
  id: string;
}

export type WorkbenchRunStatus = "running" | "stopped" | "error";

export interface WorkbenchSummary extends WorkbenchRole {
  status: WorkbenchRunStatus;
  running: boolean;
  containerId: string | null;
  dockerState: string | null;
  error: string | null;
}

export type BotCommandKind = "follow" | "hunt" | "stay" | "status" | "stop";
export type MoveKind = "map" | "npc" | "point" | "platform" | "player";

export type ActionRequest =
  | { action: "open"; ref?: string; skipCi?: boolean; reuseImage?: boolean }
  | { action: "close" }
  | { action: "build"; ref: string; skipCi?: boolean }
  | { action: "rebuild"; ref: string; skipCi?: boolean; reuseImage?: boolean }
  | { action: "cli"; arguments: string[]; commandLine: string }
  | { action: "bot"; kind: BotCommandKind; target?: string; ttl: number }
  | ({ action: "supply" } & CharacterIdentity)
  | ({ action: "revive" } & CharacterIdentity)
  | ({ action: "quest"; questId: number } & CharacterIdentity)
  | ({ action: "quest"; questSelector: string } & CharacterIdentity)
  | ({ action: "move"; kind: MoveKind; target: string } & CharacterIdentity)
  | ({ action: "idle" } & CharacterIdentity)
  | { action: "click"; x: number; y: number; double: boolean };

const roleNamePattern = /^[A-Za-z0-9][A-Za-z0-9_.-]*$/;
const refPattern = /^[A-Za-z0-9][A-Za-z0-9._/-]*$/;
const botCommandKinds: readonly string[] = ["follow", "hunt", "stay", "status", "stop"];

function workbenchSummaryObject(value: unknown): Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new Error("工作台状态摘要格式无效。");
  }
  return value as Record<string, unknown>;
}

export function parseRole(environment: string, name: string): WorkbenchRole {
  if ((environment !== "live" && environment !== "dev") || !roleNamePattern.test(name)) {
    throw new Error("工作台必须是 live/NAME 或 dev/NAME。");
  }
  return { environment, name, id: `${environment}/${name}` };
}

export function parseWorkbenchListResponse(value: unknown): WorkbenchSummary[] {
  const root = workbenchSummaryObject(value);
  const data = workbenchSummaryObject(root.data);
  if (root.ok !== true || !Array.isArray(data.workbenches)) {
    throw new Error("工作台状态摘要格式无效。");
  }
  return data.workbenches.map((item) => {
    const summary = workbenchSummaryObject(item);
    if (typeof summary.environment !== "string" || typeof summary.name !== "string") {
      throw new Error("工作台状态摘要缺少角色标识。");
    }
    const role = parseRole(summary.environment, summary.name);
    if (summary.id !== role.id) throw new Error("工作台状态摘要的角色标识不一致。");
    if (summary.status !== "running" && summary.status !== "stopped" && summary.status !== "error") {
      throw new Error("工作台状态摘要包含未知状态。");
    }
    if (typeof summary.running !== "boolean" || summary.running !== (summary.status === "running")) {
      throw new Error("工作台状态摘要的运行标记不一致。");
    }
    if (summary.container_id !== null && typeof summary.container_id !== "string") {
      throw new Error("工作台状态摘要的容器标识无效。");
    }
    if (summary.docker_state !== null && typeof summary.docker_state !== "string") {
      throw new Error("工作台状态摘要的 Docker 状态无效。");
    }
    if (summary.error !== null && typeof summary.error !== "string") {
      throw new Error("工作台状态摘要的错误信息无效。");
    }
    if ((summary.status === "error") !== (typeof summary.error === "string" && summary.error.length > 0)) {
      throw new Error("工作台状态摘要的错误状态不一致。");
    }
    return {
      ...role,
      status: summary.status,
      running: summary.running,
      containerId: summary.container_id,
      dockerState: summary.docker_state,
      error: summary.error,
    };
  });
}

export function parseSourceRef(value: unknown, fallback = "main"): string {
  const ref = value === undefined ? fallback : value;
  if (typeof ref !== "string" || ref.length > 200 || !refPattern.test(ref)) {
    throw new Error("ref 只接受本地分支、标签或十六进制提交。");
  }
  return ref;
}

export function parseCommandLine(commandLine: string): string[] {
  if (!commandLine.trim() || commandLine.length > 2048 || /[\r\n\0]/.test(commandLine)) {
    throw new Error("CLI 指令必须是 1 至 2048 个字符的单行文本。");
  }

  const words: string[] = [];
  let word = "";
  let quote: "'" | '"' | null = null;
  let escaping = false;
  let started = false;

  for (const character of commandLine) {
    if (escaping) {
      word += character;
      escaping = false;
      started = true;
      continue;
    }
    if (character === "\\" && quote !== "'") {
      escaping = true;
      started = true;
      continue;
    }
    if (quote) {
      if (character === quote) {
        quote = null;
      } else {
        word += character;
      }
      started = true;
      continue;
    }
    if (character === "'" || character === '"') {
      quote = character;
      started = true;
      continue;
    }
    if (/\s/.test(character)) {
      if (started) {
        words.push(word);
        word = "";
        started = false;
      }
      continue;
    }
    word += character;
    started = true;
  }

  if (escaping || quote) {
    throw new Error("CLI 指令包含未闭合的引号或转义符。");
  }
  if (started) words.push(word);
  if (!words.length || words.length > 64 || words.some((item) => item.length > 512)) {
    throw new Error("CLI 指令须包含 1 至 64 个参数，每个参数不超过 512 字符。");
  }
  if (words[0] === "preview") {
    throw new Error("preview 返回二进制画面，请使用画面监控面板。");
  }
  return words;
}

function object(value: unknown): Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new Error("请求正文必须是 JSON 对象。");
  }
  return value as Record<string, unknown>;
}

function exactKeys(value: Record<string, unknown>, allowed: readonly string[]): void {
  if (Object.keys(value).some((key) => !allowed.includes(key))) {
    throw new Error("请求包含未知字段。");
  }
}

function parseQuickTarget(value: unknown, label: string): string {
  if (typeof value !== "string" || !value.trim() || value.trim().length > 64 ||
      value.trim().startsWith("-") || /[\u0000-\u001f\u007f]/.test(value)) {
    throw new Error(`请输入有效的${label}（1 至 64 个字符）。`);
  }
  return value.trim();
}

export function parseActionRequest(value: unknown): ActionRequest {
  const input = object(value);
  if (typeof input.action !== "string") throw new Error("请求缺少 action。");

  if (input.action === "open" || input.action === "build" || input.action === "rebuild") {
    exactKeys(input, input.action === "build" ? ["action", "ref", "skipCi"] : ["action", "ref", "skipCi", "reuseImage"]);
    if (input.skipCi !== undefined && typeof input.skipCi !== "boolean") {
      throw new Error("skipCi 必须是布尔值。");
    }
    if (input.reuseImage !== undefined && typeof input.reuseImage !== "boolean") {
      throw new Error("reuseImage 必须是布尔值。");
    }
    const options = {
      ...(input.skipCi === true ? { skipCi: true } : {}),
      ...(input.reuseImage === true ? { reuseImage: true } : {}),
    };
    if (input.action === "open" && input.ref === undefined) return { action: "open", ...options };
    return { action: input.action, ref: parseSourceRef(input.ref), ...options };
  }
  if (input.action === "close") {
    exactKeys(input, ["action"]);
    return { action: "close" };
  }
  if (input.action === "cli") {
    exactKeys(input, ["action", "commandLine"]);
    if (typeof input.commandLine !== "string") throw new Error("CLI 指令必须是字符串。");
    return { action: "cli", commandLine: input.commandLine, arguments: parseCommandLine(input.commandLine) };
  }
  if (input.action === "bot") {
    exactKeys(input, ["action", "kind", "target", "ttl"]);
    if (typeof input.kind !== "string" || !botCommandKinds.includes(input.kind)) {
      throw new Error("机器人指令不受支持。");
    }
    if (
      input.target !== undefined &&
      (typeof input.target !== "string" ||
        !input.target.trim() ||
        input.target.trim().length > 64 ||
        /[\u0000-\u001f\u007f]/.test(input.target))
    ) {
      throw new Error("target 必须是 1 至 64 个非控制字符。");
    }
    if (input.kind === "follow" && typeof input.target !== "string") {
      throw new Error("follow 指令必须指定目标。");
    }
    const ttl = input.ttl ?? 10;
    if (typeof ttl !== "number" || !Number.isInteger(ttl) || ttl < 0 || ttl > 3600) {
      throw new Error("ttl 必须是 0 至 3600 的整数。");
    }
    return {
      action: "bot",
      kind: input.kind as BotCommandKind,
      ...(typeof input.target === "string" ? { target: input.target.trim() } : {}),
      ttl,
    };
  }
  if (input.action === "supply" || input.action === "revive" || input.action === "idle" ||
      input.action === "quest" || input.action === "move") {
    const identity = parseCharacterIdentity(input.instanceId, input.characterId);
    const keys = ["action", "instanceId", "characterId"];
    if (input.action === "quest") {
      if ("questSelector" in input) {
        exactKeys(input, [...keys, "questSelector"]);
        const questSelector = parseQuickTarget(input.questSelector, "任务名称或 ID");
        if (/^[0-9]+$/.test(questSelector) && (Number(questSelector) < 1 || Number(questSelector) > 2_147_483_647)) {
          throw new Error("任务 ID 必须是正整数。");
        }
        return { action: "quest", questSelector, ...identity };
      }
      exactKeys(input, [...keys, "questId"]);
      const questId = input.questId;
      if (typeof questId !== "number" || !Number.isInteger(questId) || questId <= 0 || questId > 2_147_483_647) {
        throw new Error("请选择有效任务。");
      }
      return { action: "quest", questId, ...identity };
    }
    if (input.action === "move") {
      exactKeys(input, [...keys, "kind", "target"]);
      const kind = input.kind;
      if (kind !== "map" && kind !== "npc" && kind !== "point" && kind !== "platform" && kind !== "player") {
        throw new Error("请选择有效的目的地类型。");
      }
      const target = parseQuickTarget(input.target, "目的地");
      if ((kind === "map" || kind === "platform") && (!/^[0-9]{1,9}$/.test(target) || Number(target) === 0)) {
        throw new Error(kind === "map" ? "请输入有效的地图 ID。" : "请选择有效平台。");
      }
      return { action: "move", kind, target, ...identity };
    }
    exactKeys(input, keys);
    return { action: input.action, ...identity };
  }
  if (input.action === "click") {
    exactKeys(input, ["action", "x", "y", "double"]);
    if (
      typeof input.x !== "number" ||
      !Number.isInteger(input.x) ||
      input.x < 0 ||
      input.x >= 1920 ||
      typeof input.y !== "number" ||
      !Number.isInteger(input.y) ||
      input.y < 0 ||
      input.y >= 1080 ||
      (input.double !== undefined && typeof input.double !== "boolean")
    ) {
      throw new Error("点击坐标须位于 1920×1080 桌面内。");
    }
    return { action: "click", x: input.x, y: input.y, double: input.double === true };
  }
  throw new Error("未知工作台操作。");
}
