export type CharacterIdentity = { instanceId: string; characterId: number };
export type QuickContext = CharacterIdentity & { hp: number | null; runId: string };
export type QuestOption = { id: number; name: string };
export type QuestChoices = { accepted: QuestOption[]; available: QuestOption[]; incomplete: boolean };

export function quickActionAvailability({ quick, botReady, submitting, jobActive }: {
  quick: QuickContext | null;
  botReady: boolean;
  submitting: boolean;
  jobActive: boolean;
}) {
  const busy = submitting || jobActive;
  const botCommands = botReady && !busy;
  const inGame = quick !== null;
  return {
    busy,
    botCommands,
    move: inGame && botCommands,
    combat: inGame && botCommands,
    idle: inGame && !submitting,
    supply: inGame && !busy,
    revive: inGame && !busy && quick.hp === 0,
    quest: inGame && !busy,
  };
}

function record(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : null;
}

function positiveInt32(value: unknown): value is number {
  return typeof value === "number" && Number.isInteger(value) && value > 0 && value <= 2_147_483_647;
}

export function parseCharacterIdentity(instanceId: unknown, characterId: unknown): CharacterIdentity {
  if (typeof instanceId !== "string" || !/^[\w-]{1,128}$/.test(instanceId) || !positiveInt32(characterId)) {
    throw new Error("无法核对运行实例和当前角色，请刷新后再试。");
  }
  return { instanceId, characterId };
}

export function quickContext(payload: unknown): QuickContext | null {
  const outer = record(payload);
  const data = record(outer?.data);
  const character = record(data?.character);
  if (outer?.ok !== true || data?.running !== true || data.stage !== "IN_GAME" ||
    typeof data.instance_id !== "string" || !data.instance_id || typeof data.run_id !== "string" || !data.run_id ||
    !positiveInt32(character?.id)) return null;
  const hp = data.native_values_valid === true && typeof character?.hp === "number" && character.hp >= 0 ? character.hp : null;
  return { instanceId: data.instance_id, runId: data.run_id, characterId: character.id, hp };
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

export function quickJobReceipt(payload: unknown): { message: string; confirmed: boolean } | null {
  const response = record(payload);
  const data = record(response?.data);
  const error = record(response?.error);
  if (response?.ok === true && typeof data?.status === "string" && typeof data.message === "string" && data.message) {
    return { message: data.message, confirmed: true };
  }
  if (response?.ok === false && typeof error?.message === "string") {
    return { message: error.message, confirmed: false };
  }
  return null;
}

export type MoveTargetOption = { kind: "platform" | "npc" | "player" | "portal"; target: string; label: string };
export type SkillOption = { id: number; name: string; level: number; masterLevel: number | null };
export type CombatTargetOption = { objectId: number; label: string; hpPercent: number | null };
export type MoveTargets = { mapId: number; options: MoveTargetOption[]; mobs: CombatTargetOption[]; skills: SkillOption[] };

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
      mobs.push({ objectId, label, hpPercent });
    }
  }
  const skills: SkillOption[] = [];
  if (Array.isArray(outer.skills)) {
    for (const item of outer.skills) {
      const entry = record(item);
      if (!entry) continue;
      const id = entry.id;
      const level = entry.level;
      if (typeof id !== "number" || !Number.isSafeInteger(id) || id <= 0 ||
          typeof level !== "number" || !Number.isFinite(level) || level <= 0) continue;
      const masterLevel = typeof entry.master_level === "number" && Number.isFinite(entry.master_level)
        ? entry.master_level : null;
      const name = typeof entry.name === "string" && entry.name ? entry.name : `技能 ${id}`;
      skills.push({ id, name, level, masterLevel });
    }
    skills.sort((left, right) => left.id - right.id);
  }
  return { mapId: outer.map_id, options, mobs, skills };
}
