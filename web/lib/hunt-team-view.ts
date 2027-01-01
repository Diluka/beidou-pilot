import { createHash } from "node:crypto";
import { lstat, readdir, realpath } from "node:fs/promises";
import { join } from "node:path";
import type { WorkbenchEnvironment } from "./contracts.ts";
import { hasWorkbench, readFleetParty } from "./coop/bindings.ts";
import { lowerBound } from "./hunt-bins.ts";
import { readHuntHistory } from "./hunt-log.ts";
import { summarizeParty } from "./hunt-party-statistics.ts";
import { huntSessions, sessionMember, summarizeSession, type SessionSelection } from "./hunt-session.ts";
import { combatContinuous, continuous } from "./hunt-statistics.ts";
import type { HuntRoundOption, HuntTeamView, PartyInput } from "./hunt-team.ts";

type History = Awaited<ReturnType<typeof readHuntHistory>>;
type Segment = {
  role: string; report: string; first: number; last: number; startMs: number; lastMs: number;
  character: number; mapId: number; channel?: number; mapName?: string; partyId: number | null; roster?: number[]; solo: boolean;
  latest: boolean; ended: boolean; observed: boolean;
};
type RoleIndex = { role: string; segments: Segment[]; issue: string | null };
type Round = { option: HuntRoundOption; segments: Segment[] };
type Selection = SessionSelection & { role?: string | null; team?: string | null; round?: string | null };

function key(...parts: (number | string)[]) {
  return createHash("sha256").update(JSON.stringify(parts)).digest("hex").slice(0, 24);
}

function indexHistory({ analysis, rounds }: History): RoleIndex {
  const segments: Segment[] = [];
  for (const report of analysis.runs) {
    const points = rounds.get(report.id)!;
    const count = report.samples;
    let start = 0, lastAttack = 0;
    let observed = false;
    for (let i = 1; i <= count; i++) {
      const a = points[i - 1], b = points[i];
      // Keep the high-water mark across slices: a reset baseline cannot replay a
      // previously counted attack just because the comparison starts later.
      if (a.combat) lastAttack = Math.max(lastAttack, a.combat.last_seq);
      // Lost attack observations affect coverage, not the identity of a hunt.
      // combatTrack removes those intervals when intersecting the members' timelines.
      if (i < count && (!b.combat || b.combat.after_seq >= lastAttack) &&
          continuous(a, b, b.elapsed_ms - a.elapsed_ms)) {
        observed ||= combatContinuous(a, b);
        continue;
      }
      const first = points[start];
      segments.push({
        role: analysis.role, report: report.id, first: first.seq, last: a.seq,
        startMs: first.combat?.at_ms ?? first.ts_ms, lastMs: a.combat?.at_ms ?? a.ts_ms,
        character: report.characterId, mapId: report.mapId, partyId: first.party_id ?? null,
        channel: first.channel, mapName: report.mapName,
        roster: first.party_members, solo: first.mode === "solo",
        observed,
        latest: report === analysis.runs[0] && i === count, ended: i < count || report.status === "ended",
      });
      start = i;
      observed = false;
    }
  }
  const issue = analysis.skipped ? `已跳过 ${analysis.skipped} 条损坏或未写完的记录。` :
    analysis.truncated ? "仅保留部分历史记录。" : null;
  return { role: analysis.role, segments, issue };
}

// Retain only the small segment index for unchanged workbenches. Never cache a raw
// fleet of logs (up to two 2 MiB files per role) or reuse authorizations across requests.
const indexes = new Map<WorkbenchEnvironment, Map<string, { stamp: string; index: RoleIndex }>>();

async function inventory(root: string, environment: WorkbenchEnvironment, now: number) {
  const directory = join(root, "private/workbenches", environment);
  const actual = await realpath(directory).catch(error => {
    if (error.code !== "ENOENT") throw error;
  });
  const entries = actual === directory ? await readdir(directory, { withFileTypes: true }) : [];
  const previous = indexes.get(environment);
  const cache = new Map<string, { stamp: string; index: RoleIndex }>();
  const roles: RoleIndex[] = [];
  for (const entry of entries) {
    const name = entry.name;
    if (!entry.isDirectory() || !/^[A-Za-z0-9][A-Za-z0-9_.-]*$/.test(name) || !hasWorkbench(root, environment, name)) continue;
    const folder = join(directory, name, "bot");
    try {
      const stamps = [];
      for (const file of [folder, join(folder, "hunt.jsonl"), join(folder, "hunt.1.jsonl")]) {
        const stat = await lstat(file).catch(error => {
          if (error.code !== "ENOENT") throw error;
        });
        if (stat?.isSymbolicLink()) throw new Error("狩猎记录不能使用链接。");
        if (file === folder) {
          if (!stat) break;
          continue;
        }
        stamps.push(stat && [stat.ino, stat.size, stat.ctimeMs]);
      }
      const stamp = JSON.stringify(stamps);
      const prior = previous?.get(folder);
      const index = prior?.stamp === stamp ? prior.index : indexHistory(await readHuntHistory(root, environment, name, now));
      cache.set(folder, { stamp, index });
      roles.push(index);
    } catch (error) {
      console.error(`[hunts:${environment}/${name}] 狩猎记录不可读`, error);
      roles.push({ role: `${environment}/${name}`, segments: [], issue: "无法读取该工作台的狩猎记录。" });
    }
  }
  indexes.set(environment, cache);
  return roles;
}

// A long observation may intersect several separate runs of a teammate. Keep it
// for each overlap, but never connect non-overlapping runs transitively via it.
function overlapRounds(segments: Segment[], now: number): Round[] {
  const rounds: Round[] = [];
  let active: Segment[] = [];
  function finish() {
    const startMs = Math.max(...active.map(s => s.startMs));
    const lastMs = Math.min(...active.map(s => s.lastMs));
    const status = active.some(s => s.ended) ? "ended" :
      active.every(s => s.latest && now >= s.lastMs && now - s.lastMs <= 5000) ? "recent" : "stale";
    const id = key(...active.map(s => `${s.report}:${s.first}`).sort());
    const { mapId, channel, mapName } = active[0];
    rounds.push({ option: { id, startMs, lastMs, mapId, channel, mapName, status }, segments: active });
  }
  for (const next of segments.toSorted((a, b) => a.mapId - b.mapId || (a.channel ?? 0) - (b.channel ?? 0) || a.startMs - b.startMs)) {
    const overlaps = (s: Segment) => s.mapId === next.mapId && s.channel === next.channel && s.lastMs > next.startMs;
    const distinct = (s: Segment) => s.role !== next.role && s.character !== next.character;
    if (!active.every(s => overlaps(s) && distinct(s))) {
      finish();
      active = active.filter(s => overlaps(s) && distinct(s));
    }
    active.push(next);
  }
  if (active.length) finish();
  return rounds.sort((a, b) => b.option.lastMs - a.option.lastMs || b.option.startMs - a.option.startMs);
}

// A lone point or legacy log is useful for the personal report, but cannot
// shorten another member's observation. Unmatched legacy rounds stay selectable.
function sessionRounds(segments: Segment[], now: number) {
  const missing = segments.filter(s => !s.observed);
  if (!missing.length || missing.length === segments.length) return overlapRounds(segments, now);
  const rounds = overlapRounds(segments.filter(s => s.observed), now);
  const location = (s: Pick<Segment, "mapId" | "channel">) => `${s.mapId}:${s.channel}`;
  const byMap = Map.groupBy(rounds.toSorted((a, b) => b.option.startMs - a.option.startMs), r => location(r.option));
  const unmatched = missing.filter(s => {
    const candidates = byMap.get(location(s)) ?? [];
    const target = candidates[lowerBound(candidates, r => r.option.startMs <= s.lastMs)];
    if (!target || target.option.lastMs < s.startMs ||
        target.segments.some(other => other.role === s.role || other.character === s.character)) return true;
    target.segments.push(s);
    return false;
  });
  return rounds.concat(overlapRounds(unmatched, now)).sort((a, b) =>
    b.option.lastMs - a.option.lastMs || b.option.startMs - a.option.startMs);
}

export async function readHuntTeamView(root: string, environment: WorkbenchEnvironment, selection: Selection,
  now = Date.now()): Promise<HuntTeamView | null> {
  root = await realpath(root);
  const roles = await inventory(root, environment, now);
  // Party rosters include human players. Only characters observed by a
  // workbench belong to the managed group that coverage and shares describe.
  const managed = new Set(roles.flatMap(role => role.segments.map(segment => segment.character)));
  const groups = new Map<string, Segment[]>();
  const defaults = new Map<string, string>();
  const empty = new Map<string, RoleIndex>();
  for (const role of roles) {
    for (const s of role.segments) {
      const id = s.roster ? key(environment, s.partyId!, ...s.roster) :
        key(s.role, s.character, s.solo ? "solo" : "unknown", s.partyId ?? 0);
      if (s.latest) defaults.set(s.role, id);
      if (!groups.has(id)) groups.set(id, []);
      groups.get(id)!.push(s);
    }
  }
  const teams = [...groups].map(([id, segments]) => {
    const rounds = selection.scope ? sessionRounds(segments, now) : overlapRounds(segments, now);
    const [sample] = rounds[0].segments;
    const names = new Map<number, string>();
    for (const round of rounds) {
      for (const s of round.segments) {
        if (!names.has(s.character) && ![...names.values()].includes(s.role)) names.set(s.character, s.role);
      }
    }
    const members = sample.roster ?? [sample.character];
    const label = sample.roster ? `队伍 #${sample.partyId}` : sample.solo ? "单人" : "队伍未知";
    const expected = sample.roster?.length ?? (sample.solo ? 1 : null);
    return { id, label, partyId: sample.roster ? sample.partyId : null, members, names, expected, rounds, others: [] as number[] };
  }).sort((a, b) => b.rounds[0].option.lastMs - a.rounds[0].option.lastMs);

  // A non-hunting workbench may still be on a recently observed roster. Its
  // current identity can locate the team but cannot contribute historical damage.
  const incomplete = teams.filter(t => t.partyId !== null && t.rounds[0].option.status === "recent" &&
    t.names.size < t.members.length);
  const unresolved = teams.some(t => t.partyId !== null && t.members.some(id => !t.names.has(id)));
  for (const role of roles) {
    // Current identity identifies a managed character even for an old or stale
    // round; mapping it onto a round remains limited to recent incomplete teams.
    const current = unresolved ? readFleetParty(root, role.role, now) : undefined;
    if (current) managed.add(current.characterId);
    const matches = current && incomplete.filter(t => t.partyId === current.partyId && t.members.includes(current.characterId) &&
      !t.names.has(current.characterId) && ![...t.names.values()].includes(role.role));
    if (current && matches?.length === 1) {
      matches[0].names.set(current.characterId, role.role);
      defaults.set(role.role, matches[0].id);
    } else if (!role.segments.length) {
      const id = key(role.role, "empty");
      defaults.set(role.role, id);
      empty.set(id, role);
    }
  }
  for (const team of teams) {
    if (team.partyId === null) continue;
    team.others = team.members.filter(id => !team.names.has(id) && !managed.has(id));
    team.members = team.members.filter(id => team.names.has(id) || managed.has(id));
    team.expected = team.members.length;
  }
  const options = teams.map(({ id, label, partyId, names, members, others }) => {
    const roles = members.map(id => names.get(id) ?? `character:${id}`);
    const roster = [...roles, ...others.map(id => `character:${id}`)];
    return { id, label: `${label} · ${roster.map(roleName).join("、")}`, partyId, roles };
  });
  for (const [id, { role }] of empty) {
    options.push({ id, label: `无记录 · ${roleName(role)}`, partyId: null, roles: [role] });
  }
  const team = selection.team ?? (selection.role ? defaults.get(selection.role) : options[0]?.id) ?? null;
  const view: HuntTeamView = { teams: options, team, rounds: [], round: null, expected: null, summary: null,
    members: [], nonBots: [], generatedAt: now };
  if (!team) return selection.role || selection.round || selection.from !== undefined ? null : view;
  const missing = empty.get(team);
  if (missing && !selection.round && selection.from === undefined) {
    view.members.push({ role: missing.role, name: roleName(missing.role), full: null, issue: missing.issue ?? "暂无狩猎记录。" });
    return view;
  }
  const group = teams.find(t => t.id === team);
  if (!group) return null;
  const preferred = !selection.team && selection.role && group.rounds.find(r =>
    r.segments.some(s => s.role === selection.role && s.latest));
  const round = selection.round == null ? preferred || group.rounds[0] : group.rounds.find(r => r.option.id === selection.round);
  if (!round) return null;
  view.expected = group.expected;
  view.nonBots = group.others.map(id => roleName(`character:${id}`));
  view.rounds = group.rounds.map(r => r.option);
  view.round = round.option.id;
  const input: PartyInput[] = [];
  const histories = new Map<string, History["rounds"]>();
  for (const character of group.members) {
    const segment = round.segments.find(s => s.character === character);
    const alias = group.names.get(character);
    const role = segment?.role ?? (alias && !round.segments.some(s => s.role === alias) ? alias : `character:${character}`);
    const name = roleName(role);
    const issue = roles.find(r => r.role === role)?.issue;
    if (!segment) {
      view.members.push({ role, name, full: null, issue: issue ?? (selection.scope ?
        "定位段无该成员的个人整轮，选区按实际覆盖统计。" : "该时段没有同图同队样本。") });
      input.push({ role, id: "", samples: [] });
      continue;
    }
    const { analysis, rounds } = await readHuntHistory(root, environment, name, now);
    const full = analysis.runs.find(r => r.id === segment.report);
    if (!full) return null;
    if (selection.scope) histories.set(role, rounds);
    else {
      const samples = rounds.get(segment.report)?.filter(p => p.seq >= segment.first &&
        (p.seq <= segment.last || (segment.ended && p.end_reason && p.seq === segment.last + 1)));
      if (!samples?.length) return null;
      input.push({ role, id: full.id, samples });
    }
    view.members.push({ role, name, full, issue: issue ?? null });
  }
  if (!selection.scope) {
    view.summary = summarizeParty(input, group.expected, now);
    return view;
  }

  const aliases = view.members.map(m => m.role);
  const compatible = group.rounds.filter(r => r.option.mapId === round.option.mapId && r.option.channel === round.option.channel &&
    r.segments.every(s => aliases[group.members.indexOf(s.character)] === s.role));
  const included = new Set(compatible.flatMap(r => r.segments));
  const barriers = roles.flatMap(r => r.segments.filter(s => !included.has(s) &&
    (group.members.includes(s.character) || aliases.includes(s.role))).map(s => s.startMs));
  const { current, previous } = group.expected === null ? { current: [round], previous: undefined } :
    huntSessions(compatible, barriers, round);
  const prior = selection.compare === "previous" ? previous : undefined;
  const tracks = new Map<Segment, ReturnType<typeof sessionMember>>();
  for (const r of current.concat(prior ?? [])) {
    for (const segment of r.segments) {
      if (tracks.has(segment)) continue;
      const { role, report, first, last } = segment;
      if (!histories.has(role)) histories.set(role, (await readHuntHistory(root, environment, roleName(role), now)).rounds);
      const points = histories.get(role)!.get(report);
      if (!points) return null;
      const a = lowerBound(points, p => p.seq >= first), b = lowerBound(points, p => p.seq > last);
      if (points[a]?.seq !== first || points[b - 1]?.seq !== last) return null;
      tracks.set(segment, sessionMember(role, report, points.slice(a, b)));
    }
  }
  const prepare = (r: Round) => ({ option: r.option, members: aliases.map(role => {
    const segment = r.segments.find(s => s.role === role);
    return segment && tracks.get(segment);
  }) });
  const session = summarizeSession(current.map(prepare), prior?.map(prepare), aliases, group.expected, now, selection);
  if (!session) return null;
  view.timeline = session.timeline;
  view.summary = session.summary;
  return view;
}

function roleName(role: string) {
  return role.startsWith("character:") ? `角色 #${role.slice(10)}` : role.split("/")[1];
}
