import type { ActionRequest } from "./contracts.ts";
import type { CommandReceiver } from "./bot-readiness.ts";

export type QuickContext = { instanceId: string; characterId: number; runId: string; hp: number | null; mapId?: number; mapUnavailable?: true };
export type QuestOption = { id: number; name: string };
export type QuestChoices = { accepted: QuestOption[]; available: QuestOption[]; incomplete: boolean };
export type PartyContext = { sceneGeneration: number; partyGeneration: number };
type PartyMember = { id: number; name: string | null; level: number | null };
export type PartySnapshot = PartyContext & {
  instanceId: string;
  characterId: number;
  mapId: number;
  role: "none" | "leader" | "member" | "unknown";
  partyId: number | null;
  leaderId: number | null;
  members: PartyMember[];
  players: (PartyMember & { name: string })[];
  playersComplete: boolean;
};

export function isBotControl(action: unknown) {
  return action === "bot" || action === "idle" || action === "move" || action === "combat" || action === "hunt" ||
    action === "supply" || action === "gacha";
}

export function quickActionAvailability({ quick, botReady, submitting, activeAction }: {
  quick: QuickContext | null;
  botReady: boolean;
  submitting: boolean;
  activeAction?: ActionRequest["action"];
}) {
  const busy = submitting || !!activeAction;
  const available = !!quick && !submitting && (!activeAction || isBotControl(activeAction));
  const botCommands = botReady && available;
  const inGame = quick !== null && !quick.mapUnavailable;
  return {
    busy,
    botCommands,
    move: inGame && botCommands,
    combat: inGame && botCommands,
    idle: available || (inGame && !submitting && activeAction === "revive"),
    supply: botCommands,
    gacha: inGame && botCommands && activeAction !== "gacha" && quick.hp !== null && quick.hp > 0,
    revive: inGame && !busy && quick.hp === 0,
    quests: inGame && !busy,
  };
}

function record(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : null;
}

export function positiveInt32(value: unknown): value is number {
  return typeof value === "number" && Number.isInteger(value) && value > 0 && value <= 2_147_483_647;
}

export function sameQuickRun(previous: QuickContext, current: QuickContext | null) {
  return current !== null && previous.runId === current.runId && previous.instanceId === current.instanceId &&
    previous.characterId === current.characterId;
}

export function quickContext(payload: unknown, receiver?: CommandReceiver): QuickContext | null {
  const outer = record(payload);
  const data = record(outer?.data);
  const character = record(data?.character);
  if (outer?.ok !== true || data?.running !== true || typeof data.instance_id !== "string" || !data.instance_id ||
      typeof data.run_id !== "string" || !data.run_id) return null;
  if (receiver && !receiver.scene) return { instanceId: data.instance_id, runId: data.run_id,
    characterId: receiver.characterId, hp: null, mapUnavailable: true };
  if (data.stage !== "IN_GAME" || !positiveInt32(character?.id)) return null;
  const hp = data.native_values_valid === true && typeof character?.hp === "number" && character.hp >= 0 ? character.hp : null;
  return { instanceId: data.instance_id, runId: data.run_id, characterId: character.id, hp,
    ...(typeof data.map_id === "number" ? { mapId: data.map_id } : {}) };
}

export function validGeneration(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0;
}

export function parseParty(data: unknown): PartySnapshot {
  const party = record(data);
  if (!party) throw new Error("队伍信息格式无效，请确认客户端版本。");
  const { instance_id: instanceId, character_id: characterId, role, party_id: partyId, leader_id: leaderId,
    map_id: mapId, scene_generation: sceneGeneration,
    party_generation: partyGeneration, players_complete: playersComplete } = party;
  if (typeof instanceId !== "string" || !/^[\w-]{1,128}$/.test(instanceId) || !positiveInt32(characterId) ||
      (role !== "none" && role !== "member" && role !== "leader" && role !== "unknown") ||
      typeof mapId !== "number" || !Number.isInteger(mapId) || mapId < 0 || !validGeneration(sceneGeneration) ||
      !(validGeneration(partyGeneration) || (role === "unknown" && partyGeneration === 0)) ||
      !(partyId === null || positiveInt32(partyId)) || !(leaderId === null || positiveInt32(leaderId)) ||
      !Array.isArray(party.members) || !Array.isArray(party.players) || typeof playersComplete !== "boolean") {
    throw new Error("队伍信息格式无效，请确认客户端版本。");
  }
  function member(value: unknown): PartyMember {
    const item = record(value);
    if (!item || !positiveInt32(item.id) || !(item.level === null || positiveInt32(item.level)) ||
        !(item.name === null || (typeof item.name === "string" && item.name.trim()))) {
      throw new Error("队伍玩家信息无效。");
    }
    return { id: item.id, name: item.name, level: item.level };
  }
  const members = party.members.map(member);
  const players = party.players.map((value: unknown) => {
    const player = member(value);
    if (player.id === characterId) throw new Error("邀请列表包含当前角色，请刷新后再试。");
    if (!player.name) throw new Error("无法确认同图玩家姓名。");
    return { ...player, name: player.name };
  });
  return { instanceId, characterId, role, partyId, leaderId, mapId, sceneGeneration, partyGeneration, members, players, playersComplete };
}

export function parseQuestChoices(data: unknown): QuestChoices {
  const choices = record(data);
  if (!choices || typeof choices.incomplete !== "boolean") throw new Error("任务列表返回格式无效。");
  function options(value: unknown): QuestOption[] {
    if (!Array.isArray(value)) throw new Error("任务分组返回格式无效。");
    return value.map((item: unknown) => {
      const quest = record(item);
      if (!quest || !positiveInt32(quest.id) || typeof quest.name !== "string" || !quest.name) {
        throw new Error("任务选项返回格式无效。");
      }
      return { id: quest.id, name: quest.name };
    });
  }
  return { accepted: options(choices.accepted), available: options(choices.available), incomplete: choices.incomplete };
}

export function filterQuests(choices: QuestChoices, search: string): QuestChoices {
  const term = search.trim().toLowerCase();
  const matches = (quest: QuestOption) => quest.name.toLowerCase().includes(term) || String(quest.id).includes(term);
  return { ...choices, accepted: choices.accepted.filter(matches), available: choices.available.filter(matches) };
}

export type SupplyStatus = "completed" | "partial";

// 按原版高级券窗口的控件编号排序，不按画面行列排序。
export const gachaPools = ["射手村", "魔法密林", "勇士部落", "废弃都市", "林中之城", "古代神社", "男澡堂", "女澡堂", "新叶城", "诺特勒斯号"] as const;
const gachaSteps: Record<string, string> = {
  inventory_open: "打开背包", inventory_activate: "激活背包", inventory_tab: "切换现金栏",
  inventory_return: "放回拖动的百宝券", ticket_activate: "激活地点选择窗口",
  inventory_scroll: "滚动到百宝券", inventory_close: "关闭背包", ticket_menu: "打开地点选择窗口", ticket_draw: "选择地点抽奖",
};
export type GachaWorkflow = { step: string; attempts: number; reason?: string };
const cliSteps: Record<string, string> = {
  inventory_open: "打开背包", inventory_activate: "激活背包", inventory_tab: "切换背包栏",
  inventory_scroll: "定位物品", inventory_close: "关闭背包", equip_item: "穿戴装备", hotkey_bind: "绑定快捷键",
  skills_open: "打开技能窗口", skill_tab: "切换技能栏", skill_scroll: "定位技能",
  book_prompt: "打开指导书", book_quantity: "填写兑换份数", book_offer: "核对兑换清单", book_confirm: "确认兑换",
  center_open: "打开脚本中心", center_layout: "等待对话布局", center_close: "关闭对话",
  cashshop_open: "进入商城", cashshop_category: "切换商城分类", cashshop_page: "翻页",
  cashshop_buy: "打开购买确认窗", cashshop_payment: "确认付款", cashshop_exit: "退出商城",
  pet_summon: "召唤宠物", pet_wear: "穿戴宠物装备", pet_withdraw: "取出宠物商品",
  shop_recharge_confirm: "确认充值", npc_talk: "打开对话", notification_respond: "响应通知",
};

// 命令正常退出也可能只表示收到了游戏拒绝。只提取已知结构，不把终端文字写入共享历史。
export function cliBlockage(payload: unknown) {
  const response = record(payload);
  const data = record(response?.data);
  const error = record(response?.error);
  const quick = response?.ok === true && response.command === "quick" &&
    (data?.status === "rejected" || data?.status === "blocked" || data?.status === "unknown");
  if (!quick && response?.ok !== false) return null;
  const details = record(error?.details);
  const { step, attempts, reason } = record(quick ? data?.workflow : details?.workflow ?? record(details?.cause)?.workflow) ?? {};
  const code = (quick ? data?.reason : error?.code) ?? reason;
  return {
    errorCode: typeof code === "string" ? code : undefined,
    status: quick ? (data?.status === "unknown" ? "unknown" as const : "failed" as const) : undefined,
    step: typeof step === "string" && Object.hasOwn(cliSteps, step) && typeof attempts === "number" &&
      Number.isSafeInteger(attempts) && attempts >= 0 ? { name: cliSteps[step], attempts } : undefined,
  };
}

export type GachaResult = {
  status: "completed" | "insufficient_tickets" | "inventory_full";
  pool: number; requested: number; drawn: number; remaining: number;
  unidentified?: number;
};

export function gachaSummary(result: GachaResult) {
  const reason = result.status === "completed" ? "抽奖完成" : result.status === "insufficient_tickets" ? "百宝券不足，已停止" :
    "背包空间不足，已停止。请确保装备、消耗、设置和其他栏各有一个空位";
  return `${gachaPools[result.pool - 1]} · 已抽 ${result.drawn}/${result.requested} 次，剩余 ${result.remaining} 张券。${reason}。` +
    (result.unidentified ? `其中 ${result.unidentified} 次已扣券，奖品待核对。` : "");
}

export function quickJobReceipt(payload: unknown, action?: ActionRequest["action"], expectedRequestId?: string): {
  message: string; confirmed: boolean; errorCode?: string; huntRequestId?: string; supplyStatus?: SupplyStatus;
  resumedHunt?: { runId: string; requestId: string };
  gacha?: GachaResult;
  workflow?: GachaWorkflow;
  drawn?: number; lastConfirmedTickets?: number; unidentified?: number;
  noActiveManager?: true; botRequestId?: string;
  queuedRequestId?: string;
} | null {
  const response = record(payload);
  const data = record(response?.data);
  const error = record(response?.error);
  const scoped = action === "move" || action === "combat" || action === "hunt";
  if (scoped && response?.ok === true &&
      (typeof data?.request_id !== "string" || !/^[a-f0-9]{32}$/.test(data.request_id))) return null;
  const details = record(error?.details);
  const failedId = details?.request_id;
  if (scoped && expectedRequestId && failedId !== undefined && failedId !== expectedRequestId) return null;
  if (data?.status === "queued" && response?.ok === true) {
    if (!isBotControl(action) || action === "gacha" || response.command !== undefined ||
        typeof data.request_id !== "string" || !/^[a-f0-9]{32}$/.test(data.request_id) ||
        (expectedRequestId && (action === "idle" ? data.target_request_id : data.request_id) !== expectedRequestId) ||
        typeof data.message !== "string" || !data.message.trim()) return null;
    return { confirmed: false, message: data.message, queuedRequestId: data.request_id };
  }
  if (response?.ok === true && data && action) {
    switch (action) {
      case "open": case "rebuild": {
        if (response.command !== action || data.ready !== true || data.stage !== "IN_GAME") return null;
        const { run_id: runId, resumed_hunt_request_id: requestId } = data;
        const result = { confirmed: true, message: "已确认角色入图。" };
        if (action === "rebuild" && typeof runId === "string" && /^[A-Za-z0-9][\w.-]{0,127}$/.test(runId) &&
            typeof requestId === "string" && /^[a-f0-9]{32}$/.test(requestId)) {
          return { ...result, resumedHunt: { runId, requestId } };
        }
        return result;
      }
      case "close":
        return response.command === action && data.status === "closed" && data.cleanup_pending === false
          ? { confirmed: true, message: "已确认客户端退出。" } : null;
      case "build":
        return response.command === action && typeof data.image === "string" && data.image &&
          typeof data.source_revision === "string" && data.source_revision
          ? { confirmed: true, message: "已完成镜像构建。" } : null;
    }
    if (response.command !== undefined) return null;
    if (expectedRequestId && (action === "idle" ? data.target_request_id : data.request_id) !== expectedRequestId) return null;
    if (action === "move" && data.status !== "arrived") return null;
    if (action === "combat" && data.status !== "cleared") return null;
    if (action === "revive" && data.status !== "revived") return null;
    if (action === "bot-start" && data.status !== "running" && data.status !== "handoff") return null;
  }
  if (response?.ok === true && typeof data?.status === "string" && typeof data.message === "string" && data.message) {
    if (action === "bot") {
      if (data.status !== "accepted" || typeof data.request_id !== "string" || !/^[a-f0-9]{32}$/.test(data.request_id)) return null;
      return { confirmed: true, message: data.message, botRequestId: data.request_id };
    }
    if (action === "idle") {
      if (data.status !== "idle") return null;
      if (data.manager_running === false || (data.manager_running === undefined && data.message === "机器人已在安全待命。")) {
        return { message: "当前任务已停止，机器人主控未运行。", confirmed: true, noActiveManager: true };
      }
    }
    if (action === "party-invite" && data.status !== "dispatched") return null;
    if ((action === "party-leave" || action === "party-disband") && data.status !== "completed") return null;
    if (action === "supply") {
      if (data.status !== "completed" && data.status !== "partial") return null;
      return { message: data.message, confirmed: true, supplyStatus: data.status };
    }
    if (action === "gacha") {
      const { status, requested, drawn, remaining, pool } = data;
      if ((status !== "completed" && status !== "insufficient_tickets" && status !== "inventory_full") ||
          !positiveInt32(requested) || requested > 100 || !positiveInt32(pool) || pool > gachaPools.length ||
          typeof drawn !== "number" || !Number.isInteger(drawn) || drawn < 0 || drawn > requested ||
          typeof remaining !== "number" || !Number.isSafeInteger(remaining) || remaining < 0 ||
          (status === "completed") !== (drawn === requested) || (status === "insufficient_tickets" && remaining !== 0)) return null;
      const gacha: GachaResult = { status, requested, drawn, remaining, pool };
      if (positiveInt32(data.unidentified) && data.unidentified <= drawn) gacha.unidentified = data.unidentified;
      const awards = drawn > 0 && typeof data.awards === "string" && data.awards ? ` 获得：${data.awards}` : "";
      return { message: gachaSummary(gacha) + awards, confirmed: true, gacha };
    }
    if (action === "hunt") {
      if (data.status !== "accepted" || typeof data.request_id !== "string") return null;
      return { message: data.message, confirmed: true, huntRequestId: data.request_id };
    }
    return { message: data.message, confirmed: true };
  }
  if (response?.ok === false && typeof error?.message === "string") {
    const failure = { message: error.message, confirmed: false, errorCode: typeof error.code === "string" ? error.code : undefined };
    const botRequestId = typeof failedId === "string" && /^[a-f0-9]{32}$/.test(failedId) ? failedId : undefined;
    if (scoped && botRequestId) return { ...failure, botRequestId };
    if (action === "gacha" && details) {
      const drawn = details.drawn, tickets = details.last_confirmed_tickets;
      const { step, attempts, reason } = record(details.workflow) ?? {};
      const workflow = typeof step === "string" && Object.hasOwn(gachaSteps, step) &&
        typeof attempts === "number" && Number.isInteger(attempts) && attempts >= 0 && attempts <= 100
        ? { step: gachaSteps[step], attempts, reason: typeof reason === "string" ? reason : undefined } : undefined;
      return { ...failure, workflow, botRequestId,
        drawn: typeof drawn === "number" && Number.isInteger(drawn) && drawn >= 0 ? drawn : undefined,
        unidentified: positiveInt32(details.unidentified) ? details.unidentified : undefined,
        lastConfirmedTickets: typeof tickets === "number" && Number.isSafeInteger(tickets) && tickets >= 0 ? tickets : undefined };
    }
    // 旧镜像无执行会话和等待回执超时共用错误码，不能仅凭错误码建议重启。
    if (action === "idle" && error.code === "idle_not_confirmed" &&
        (details?.reason === "no_active_session" || error.message === "当前没有执行会话，且协调者尚未确认安全待命。")) {
      return { message: "没有运行中的机器人主控，未确认安全待命。", confirmed: false, errorCode: error.code, noActiveManager: true };
    }
    return failure;
  }
  return null;
}

export type MoveTargetOption = { kind: "platform" | "npc" | "player" | "portal"; target: string; label: string };
type SkillKind = "single" | "area";
export type SkillOption = {
  id: number; name: string; level: number; masterLevel: number | null; kind?: SkillKind; unavailableReason?: string;
};
export type CombatTargetOption = {
  objectId: number; label: string; hpPercent: number | null;
  templateId?: number;
  offset?: { x: number; y: number };
};
export type MobType = { templateId: number; name?: string; count: number };
export const maxMobTypes = 32;

export function validMobIds(value: unknown): value is string {
  if (typeof value !== "string" || value.length > maxMobTypes * 11 - 1) return false;
  const ids = value.split(",");
  return ids.length <= maxMobTypes && new Set(ids).size === ids.length &&
    ids.every((id) => /^[1-9][0-9]{0,9}$/.test(id) && positiveInt32(Number(id)));
}

export function mobTypeNames(ids: string, types?: MobType[]) {
  return ids.split(",").map((id) => types?.find((item) => item.templateId === Number(id))?.name || `怪物 ${id}`).join("、");
}

const combatReasons: Record<string, string> = {
  no_attack_skill: "未学会可用的单体攻击技能",
  skill_kind_mismatch: "技能类型与所选的单体或群攻栏不符",
  skill_not_learned: "尚未学习该技能",
  skills_unavailable: "未读全技能列表，请刷新状态",
  skill_resource_unavailable: "未读到该等级的技能数据，请检查客户端技能资源和桥版本",
  skill_range_unverified: "当前技能和装备组合的射程尚未核验",
  skill_level_unverified: "尚未核验技能等级",
  hunt_disabled: "托管设置已关闭狩猎",
  weapon_mismatch: "请更换适合该技能的武器",
  weapon_unknown: "无法确认已装备的武器",
  job_mismatch: "当前职业不能使用该技能",
  projectile_ammo_unverified: "请检查飞镖或箭矢是否足够",
  hp_insufficient: "生命值不足，无法使用该技能",
  mp_insufficient: "魔力不足，请补充 MP 或改选其他技能",
  mp_unknown: "未读到当前魔力值",
  attack_stance_unavailable: "还没有找到可出手的站位",
  target_not_found: "范围内没有可选的怪物",
  no_matching_monsters: "暂未看到主攻怪物，等待刷新或探路",
  window_blocked: "对话或商店窗口尚未关闭，可用停止撤销原目标",
  reward_scene_changed: "领奖期间角色或地图已变化，未恢复原任务",
  invalid_mob_ids: "主攻怪物类型无效，请重新选择",
  attack_stalled: "战斗未取得进展",
  target_gone: "目标已离开",
  out_of_range_x: "正在调整与怪物的距离",
  out_of_range_y: "正在调整高度",
  terrain_blocked: "地形阻挡",
  monsters_incomplete: "怪物信息未读全",
  projectile_melee_fallback_possible: "怪物贴身，需要拉开距离",
  projectile_target_varies: "另有怪物挡在攻击范围内",
  projectile_stance_settling: "等待角色站稳",
  left: "向左转", right: "向右转", action_busy: "等待动作结束",
  attacking: "已提交攻击", waiting_hit: "等待攻击结果", dead_zone: "尝试避开无效站位",
};

export function combatReason(reason: string): string {
  return combatReasons[reason] ?? (reason.startsWith("approach_") ? `走位失败（${reason}）` : reason);
}

type CombatProgress = {
  phase: string; reason?: string; skillId: number; targetId: number;
  attacks: number; hits: number; requestId: string;
  mobIds?: string;
};

export type MoveTargets = {
  mapId: number;
  characterId?: number;
  huntSupported?: boolean;
  huntLoadoutSupported?: boolean;
  hunt?: CombatProgress & {
    version: number; count: number; platform?: number; x?: number; y?: number;
    avoidDamage?: boolean; tactic?: string;
  };
  options: MoveTargetOption[];
  mobs: CombatTargetOption[];
  mobTypes?: MobType[];
  skills: SkillOption[];
  autoSkillId?: number;
  autoAreaSkillId?: number;
  combatUnavailable?: string;
  huntUnavailable?: string;
  combat?: CombatProgress;
  escort?: CombatProgress;
  follow?: { target: string; phase: string; goal?: number };
};

// 已停止的狩猎快照会保留至下一轮。优先显示主控正在执行的动作，不用网页作业猜测当前目标。
export function currentGoal(quick: QuickContext | null, targets: MoveTargets | null, acceptedId?: string, previousId?: string) {
  if (!quick || !targets || targets.mapId !== quick.mapId ||
      (targets.characterId !== quick.characterId && (targets.characterId !== undefined || targets.huntSupported))) return null;
  if (targets.combat) return { kind: "combat", progress: targets.combat, targets } as const;
  if (targets.escort) return { kind: "escort", progress: targets.escort, targets } as const;
  if (targets.follow && targets.follow.phase !== "stopped") return { kind: "follow", progress: targets.follow } as const;
  if (!targets.huntSupported) return null;
  const hunt = targets.hunt;
  // 点击前已知的旧请求不能确认新一轮。补给归来、聊天接管等新请求则以主控回报为准。
  if (acceptedId && (!hunt || (hunt.requestId === previousId && hunt.requestId !== acceptedId))) return { kind: "pending" } as const;
  if (!hunt) return null;
  return { kind: hunt.phase === "stopped" ? "last" : "hunt", progress: hunt, targets } as const;
}

export function temporarySkillIssue(reason?: string) {
  return reason === "hp_insufficient" || reason === "mp_insufficient" || reason === "projectile_ammo_unverified";
}

export function attackSkillChoices(targets: MoveTargets | null, value: string, mode?: "escort" | { kind: SkillKind; otherSelected: boolean }) {
  const hunt = mode === "escort" ? undefined : mode;
  // 独立战斗、沿途防御和单栏狩猎都只接受单体；单栏技能行没有 kind。
  const skills = (targets?.skills ?? []).filter((skill) => hunt ? skill.kind === hunt.kind : skill.kind !== "area");
  const automatic = hunt?.kind === "area" ? targets?.autoAreaSkillId : targets?.autoSkillId;
  const preview = automatic === undefined ? (hunt ? " · 暂无可用技能" : "") : automatic === 0 ? " · 普攻" :
    ` · ${skills.find((skill) => skill.id === automatic)?.name ?? automatic}`;
  const options = skills.map((skill) => {
    const reason = skill.unavailableReason;
    const issue = reason && combatReason(reason);
    return {
      value: String(skill.id), disabled: !!reason && !(mode && temporarySkillIssue(reason)),
      label: `${skill.name} · Lv ${skill.level}${issue ? ` · ${issue}` : ""}`,
    };
  });
  const selected = skills.find((skill) => String(skill.id) === value);
  if (value && !selected) options.push({ value, disabled: true, label: `技能 ${value} 已不在列表中` });
  options.unshift({ value: "", disabled: false, label: hunt?.otherSelected ? "不使用" : `自动选择${preview}` });
  let unavailable = selected?.unavailableReason;
  if (value && !selected) unavailable = "skill_not_learned";
  if (!value && !hunt?.otherSelected && automatic === undefined) {
    unavailable = hunt?.kind === "area"
      ? skills.find((skill) => temporarySkillIssue(skill.unavailableReason))?.unavailableReason
      : targets?.combatUnavailable ?? (targets?.huntLoadoutSupported ? "no_attack_skill" : undefined);
  }
  return { options, skillId: selected?.id, unavailable };
}

/** 校验 status 接口返回的已解析 targets（camelCase），不要再次按 targets.json 原始格式解析。 */
export function parsedMoveTargets(value: unknown): MoveTargets | null {
  const target = record(value);
  if (!target || typeof target.mapId !== "number" ||
      !Array.isArray(target.options) || !Array.isArray(target.mobs) || !Array.isArray(target.skills)) {
    return null;
  }
  return value as MoveTargets;
}

export function parseMoveTargets(payload: unknown): MoveTargets | null {
  const outer = record(payload);
  if (!outer || typeof outer.map_id !== "number" || !Array.isArray(outer.platforms)) return null;
  const options: MoveTargetOption[] = [];
  const mobs: CombatTargetOption[] = [];
  function add(list: unknown, kind: MoveTargetOption["kind"], key: string) {
    if (!Array.isArray(list)) return;
    for (const item of list) {
      const entry = record(item);
      if (!entry) continue;
      const label = typeof entry.label === "string" ? entry.label : null;
      const target = key === "platform" ? entry.index : entry.name;
      if (label && (typeof target === "string" || typeof target === "number")) {
        options.push({ kind, target: String(target), label });
      }
    }
  }
  add(outer.npcs, "npc", "name");
  add(outer.players, "player", "name");
  add(outer.platforms, "platform", "platform");
  if (Array.isArray(outer.portals)) {
    for (const item of outer.portals) {
      const entry = record(item);
      const label = typeof entry?.label === "string" ? entry.label : null;
      const index = typeof entry?.index === "number" && Number.isSafeInteger(entry.index) ? entry.index : null;
      const name = typeof entry?.name === "string" && entry.name ? entry.name : null;
      if (!label || (index === null && name === null)) continue;
      options.push({ kind: "portal", target: index !== null ? String(index) : name!, label });
    }
  }
  if (Array.isArray(outer.mobs)) {
    for (const item of outer.mobs) {
      const entry = record(item);
      const objectId = entry?.object_id;
      if (!entry || typeof objectId !== "number" || !Number.isSafeInteger(objectId) || objectId <= 0) continue;
      const label = typeof entry.label === "string" && entry.label ? entry.label : `怪物 ${objectId}`;
      const hpPercent = typeof entry.hp_percent === "number" && Number.isFinite(entry.hp_percent)
        ? entry.hp_percent : null;
      const offset = typeof outer.character_x === "number" && typeof outer.character_y === "number" &&
        typeof entry.x === "number" && typeof entry.y === "number"
        ? { x: Math.abs(entry.x - outer.character_x), y: Math.abs(entry.y - outer.character_y) } : null;
      mobs.push({ objectId, label, hpPercent, ...(offset && { offset }),
        ...(positiveInt32(entry.template_id) && { templateId: entry.template_id }) });
    }
  }
  const skills: SkillOption[] = [];
  if (Array.isArray(outer.skills)) {
    for (const item of outer.skills) {
      const entry = record(item);
      if (!entry) continue;
      const id = entry.id;
      const level = entry.level;
      if (!positiveInt32(id) ||
          typeof level !== "number" || !Number.isFinite(level) || level <= 0) continue;
      const kind = entry.kind;
      if (kind !== "single" && kind !== "area" && (outer.hunt_loadout_supported === true || kind !== undefined)) continue;
      const masterLevel = typeof entry.master_level === "number" && Number.isFinite(entry.master_level)
        ? entry.master_level : null;
      const name = typeof entry.name === "string" && entry.name ? entry.name : `技能 ${id}`;
      skills.push({ id, name, level, masterLevel,
        ...(kind !== undefined ? { kind } : {}),
        ...(typeof entry.unavailable_reason === "string" ? { unavailableReason: entry.unavailable_reason } : {}),
      });
    }
    skills.sort((left, right) => left.id - right.id);
  }
  const targets: MoveTargets = { mapId: outer.map_id, options, mobs, skills };
  // 未发布目录与本图暂时没有候选是两种状态；数量来自同端快照，不重复累加。
  if (outer.mob_filter_supported === true && Array.isArray(outer.mob_types)) {
    const byId = new Map<number, MobType>();
    for (const item of outer.mob_types) {
      const entry = record(item);
      if (!entry || !positiveInt32(entry.template_id) || typeof entry.count !== "number" ||
          !Number.isSafeInteger(entry.count) || entry.count < 0) continue;
      const templateId = entry.template_id;
      const previous = byId.get(templateId);
      const name = typeof entry.name === "string" && entry.name.trim() ? entry.name.trim() : previous?.name;
      byId.set(templateId, { templateId, count: Math.max(entry.count, previous?.count ?? 0), ...(name && { name }) });
    }
    targets.mobTypes = [...byId.values()];
  }
  if (typeof outer.auto_skill_id === "number" && Number.isSafeInteger(outer.auto_skill_id) && outer.auto_skill_id >= 0) {
    targets.autoSkillId = outer.auto_skill_id;
  }
  if (typeof outer.combat_unavailable === "string") targets.combatUnavailable = outer.combat_unavailable;
  if (typeof outer.hunt_unavailable === "string") targets.huntUnavailable = outer.hunt_unavailable;
  if (positiveInt32(outer.character_id)) targets.characterId = outer.character_id;
  if (outer.hunt_supported === true) targets.huntSupported = true;
  if (outer.hunt_loadout_supported === true) {
    targets.huntLoadoutSupported = true;
    if (positiveInt32(outer.auto_area_skill_id)) targets.autoAreaSkillId = outer.auto_area_skill_id;
  }
  const follow = record(outer.follow);
  if (follow && typeof follow.target === "string" && follow.target && typeof follow.phase === "string" &&
      (follow.map_id === undefined || follow.map_id === targets.mapId)) {
    targets.follow = { target: follow.target, phase: follow.phase, ...(positiveInt32(follow.goal) && { goal: follow.goal }) };
  }
  for (const key of ["combat", "escort", "hunt"] as const) {
    const progress = record(outer[key]);
    if (!progress || typeof progress.phase !== "string" || typeof progress.request_id !== "string" ||
        typeof progress.skill_id !== "number" || typeof progress.target_id !== "number" ||
        typeof progress.attacks !== "number" || typeof progress.hits !== "number") continue;
    const common = {
      phase: progress.phase, requestId: progress.request_id,
      skillId: progress.skill_id, targetId: progress.target_id, attacks: progress.attacks, hits: progress.hits,
      ...(key !== "escort" && validMobIds(progress.mob_ids) && { mobIds: progress.mob_ids }),
      ...(typeof progress.reason === "string" ? { reason: progress.reason } : {}),
    };
    if (key !== "hunt") {
      targets[key] = common;
    } else if (common.requestId && typeof progress.version === "number" && typeof progress.count === "number") {
      targets.hunt = {
        ...common, version: progress.version, count: progress.count,
        ...(typeof progress.tactic === "string" ? { tactic: progress.tactic } : {}),
        ...(typeof progress.platform === "number" ? { platform: progress.platform } : {}),
        ...(typeof progress.x === "number" && typeof progress.y === "number" ? { x: progress.x, y: progress.y } : {}),
        ...(typeof progress.avoid_damage === "boolean" ? { avoidDamage: progress.avoid_damage } : {}),
      };
    }
  }
  return targets;
}
