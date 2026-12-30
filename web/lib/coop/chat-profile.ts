import { jobs } from "../management.ts";
import type { ChatActor } from "./chat-mailbox.ts";

// 冒险家一至三转按转职攻略，四转复用管理页职业名。仅为已知编号解析转数和职业系。
const names: Partial<Record<number, string>> = {
  0: "新手", 100: "战士", 200: "魔法师", 300: "弓箭手", 400: "飞侠", 500: "海盗",
  110: "剑客", 111: "勇士", 120: "准骑士", 121: "骑士", 130: "枪战士", 131: "龙骑士",
  210: "火毒法师", 211: "火毒巫师", 220: "冰雷法师", 221: "冰雷巫师", 230: "牧师", 231: "祭司",
  310: "猎人", 311: "射手", 320: "弩弓手", 321: "游侠", 410: "刺客", 411: "无影人", 420: "侠客", 421: "独行客",
  510: "拳手", 511: "斗士", 520: "火枪手", 521: "大副", ...jobs,
};

type ChatProfile = {
  jobName?: string; jobFamily?: string; jobStage?: number; mapName?: string; mapId?: number;
  channel?: number; partyRole?: string;
};

export function chatProfile(actor: ChatActor): ChatProfile {
  const { job, mapName, mapId, channel, partyRole } = actor;
  const profile: ChatProfile = {};
  if (names[job]) {
    profile.jobName = names[job];
    if (job !== 0) profile.jobFamily = names[job - job % 100];
    profile.jobStage = job === 0 ? 0 : job % 100 === 0 ? 1 : 2 + job % 10;
  }
  if (mapName) profile.mapName = mapName;
  if (mapId !== undefined) profile.mapId = mapId;
  if (channel) profile.channel = channel;
  if (partyRole) profile.partyRole = partyRole;
  return profile;
}
