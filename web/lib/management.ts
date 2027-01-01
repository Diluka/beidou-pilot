export const groups = [
  ["战斗辅助", { hunt: "狩猎与攻击", potions: "使用恢复药品", buffs: "施放增益技能", buff_items: "使用增益药品", refuge: "待命避险" }],
  ["补给与装备", { restock: "外出补货", sell_items: "出售杂物", sell_equipment: "出售装备", buy_equipment: "购买装备", equip: "自动换装" }],
  ["角色成长", { ap: "分配 AP", sp: "分配 SP", advance: "自动转职" }],
  ["生存与交通", { revive: "死亡复活", return_trip: "自动返程", travel: "跨图移动", paid_travel: "付费传送", scroll: "使用回城卷" }],
  ["宠物与奖励", { pet: "管理宠物", pet_buy: "购买宠物", cash: "消费游戏点券", rewards: "签到与领奖",
    manuals: "兑换北斗卫星指导书", expand: "用点券扩充消耗栏" }],
  ["协作与聊天", { party: "组队与跟随", coordination: "协同狩猎", chat: "聊天指令与可选 AI 应答", quest: "废都组队任务",
    lpq: "时空裂缝第八关（站箱与验题）" }],
  ["统计", { metrics: "狩猎统计", map_heat: "地图热度" }],
] as const;

export const jobs = {
  112: "英雄", 122: "圣骑士", 132: "黑骑士", 212: "火毒魔导师", 222: "冰雷魔导师", 232: "主教",
  312: "神射手", 322: "箭神", 412: "隐士", 422: "侠盗", 512: "冲锋队长", 522: "船长",
};

// 当前职业（档案与导演共用），不扩大托管页可选的四转目标。
export const jobNames: Partial<Record<number, string>> = {
  0: "新手", 100: "战士", 200: "魔法师", 300: "弓箭手", 400: "飞侠", 500: "海盗",
  110: "剑客", 111: "勇士", 120: "准骑士", 121: "骑士", 130: "枪战士", 131: "龙骑士",
  210: "火毒法师", 211: "火毒巫师", 220: "冰雷法师", 221: "冰雷巫师", 230: "牧师", 231: "祭司",
  310: "猎人", 311: "射手", 320: "弩弓手", 321: "游侠", 410: "刺客", 411: "无影人", 420: "侠客", 421: "独行客",
  510: "拳手", 511: "斗士", 520: "火枪手", 521: "大副", ...jobs,
};

export type Management = { enabled: string[]; targetJob: number | null; revision: string };
const hunt = ["hunt", "potions", "buffs"];
export const moduleKeys = groups.flatMap(([, options]) => Object.keys(options));
export const presets = {
  仅狩猎: hunt,
  自动练级: [...hunt, "restock", "ap", "sp", "advance", "revive", "return_trip", "refuge", "metrics", "map_heat"],
  全权托管: moduleKeys,
};

export function presetName(enabled: string[]) {
  return Object.entries(presets).find(([, keys]) =>
    keys.length === enabled.length && keys.every((key) => enabled.includes(key)))?.[0] ?? "自定义";
}

export function needsRoute(enabled: string[]) {
  return enabled.includes("advance") || enabled.includes("sp");
}
