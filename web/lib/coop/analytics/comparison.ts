import type { HuntSample } from "../../hunt-analysis.ts";
import { emptyReport, HOLD_MS, measure, reliable, track, type Policy, type Report, type Track } from "../preview/windows.ts";

type ComparisonReport = Omit<Report, "members"> & {
  reason: string | null;
  members: (Report["members"][number] & { coveredMs: number; perMinute: number | null })[];
};

type Comparison = {
  aggregation: "所选成员合计";
  mapId: number | null; partyId: number | null; terrainVersion: string | null;
  profileSinceMs: number | null; excludedSamples: { name: string; samples: number }[];
  reason: string | null; reports: ComparisonReport[];
};

// One validated local round per workbench. Unlike a live preview, a closed
// round is useful; its terminal marker is not an observation or an endpoint.
export function compareHunts(members: readonly { name: string; samples: readonly HuntSample[] }[]): Comparison {
  const result: Comparison = {
    aggregation: "所选成员合计", mapId: null, partyId: null, terrainVersion: null,
    profileSinceMs: null, excludedSamples: [], reason: null, reports: [],
  };
  const reject = (reason: string): Comparison => ({ ...result, reason });
  if (members.length < 2 || members.length > 6) return reject("请选择 2 至 6 名成员");
  if (new Set(members.map(m => m.name)).size !== members.length) return reject("工作台重复");

  const tracks: Track[] = [];
  for (const { name, samples } of members) {
    const points: HuntSample[] = [];
    for (const p of [...samples].sort((a, b) => a.seq - b.seq)) {
      if (p.seq === points.at(-1)?.seq) continue;
      if (p.end_reason) break;
      points.push(p);
    }
    const last = points.at(-1);
    if (!last) return reject(`${name} 缺少本轮观察`);
    if (last.mode !== "party" && last.mode !== "coordinated") return reject(`${name} 未确认入队`);
    const t = track({ name, characterId: last.character_id, samples: points }, members.length);
    if (!t) return reject(`${name} 缺少队伍、名册或角色画像，或墙钟倒退`);
    tracks.push(t);
  }
  if (new Set(tracks.map(t => t.last.character_id)).size !== tracks.length) return reject("角色重复");

  // The collector emits the sorted full-roster digest only after confirming
  // its own CID in the party. The selection can be a subset of that roster.
  const first = tracks[0].last;
  if (tracks.some(t => t.last.map_id !== first.map_id)) return reject("地图不一致");
  if (tracks.some(t => t.last.party_id !== first.party_id)) return reject("队号不一致");
  if (tracks.some(t => t.last.roster !== first.roster)) return reject("队伍名册摘要不一致");
  const version = first.terrain_version;
  if (!version || !/^t1-[a-f0-9]{8}$/.test(version) || tracks.some(t => t.last.terrain_version !== version)) {
    return reject("地形版本缺失或不一致");
  }
  result.mapId = first.map_id;
  result.partyId = first.party_id!;
  result.terrainVersion = version;
  const since = Math.max(...tracks.map(t => t.profileSince));
  result.profileSinceMs = since || null;
  result.excludedSamples = tracks.map(({ name, points }) => ({ name, samples: points.filter(p => p.ts_ms < since).length }));

  const policies: Policy[] = ["free", "fixed", "experience"];
  const participants = tracks.map(({ name, last }) => ({ name, characterId: last.character_id }));
  for (const policy of policies) {
    const report = emptyReport(policy, participants);
    measure(tracks, report);
    let reason = null;
    if (!report.coveredMs) {
      if (tracks.some(t => !t.points.some(p => p.policy === policy))) reason = "部分或全部成员没有该战术样本";
      else if (tracks.some(t => t.points.some(p => p.policy === policy && p.mode === "coordinated" &&
        p.participant_count !== members.length))) reason = "分配参与人数与所选成员数不符";
      else reason = "没有同一战术、分配代次和画像下的共同连续区间";
    } else if (report.perMinute === null) reason = "共同有效时间不足 60 秒，不折算每分钟";
    else if (report.settledMs < HOLD_MS) reason = "共同到位时间不足 60 秒，速率仅供参考";
    else if (!reliable(report)) reason = "共同有效覆盖不足 80%，速率仅供参考";
    result.reports.push({ ...report, reason, members: report.members.map(m => ({
      ...m, coveredMs: report.coveredMs,
      perMinute: report.perMinute === null ? null : m.exp! * 60_000 / report.coveredMs,
    })) });
  }
  if (!result.reports.some(r => r.coveredMs)) result.reason = "所选成员没有共同有效区间";
  return result;
}
