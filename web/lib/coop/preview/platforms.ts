import type { Platform } from "../../fleet/protocol.ts";
import type { Track } from "./windows.ts";

// Navigation candidates alone are optimistic. Beyond the actual landing, require
// both directions in geometry AND successful passages in this actor's own profile.
export function partition(tracks: Track[], version: string): { platforms: Record<string, Platform>; reason: string } {
  const fail = (reason: string) => ({ platforms: {}, reason });
  const geometry = tracks.map(t => t.points.findLast(p => p.terrain_version === version && p.platforms && p.edges))
    .find(p => p?.platforms?.length);
  if (!geometry?.platforms?.length || !geometry.edges) return fail("缺少完整平台和方向邻接表");
  const rows = geometry.platforms;
  if (rows.some(([id, left, right], i) => id !== i + 1 || !Number.isInteger(left) || !Number.isInteger(right))) {
    return fail("平台编号或整数边界不完整");
  }
  const productive = new Set(rows.filter(r => r[4] > 0).map(r => r[0]));
  const directions = new Set(geometry.edges.map(([from, to]) => `${from}:${to}`));
  const actors = tracks.map(t => {
    const observed = new Map<string, number>();
    for (const [end, { from, to, start }] of t.transfers) {
      const key = `${from}:${to}`;
      if (directions.has(key)) observed.set(key, t.points[end].elapsed_ms - t.points[start].elapsed_ms);
    }
    for (const i of t.at.values()) {
      for (const [id] of t.points[i].mobs ?? []) if (id) productive.add(id);
    }
    const travelMs = (from: number, to: number) => from === to ? 0 :
      (observed.get(`${from}:${to}`) ?? Infinity) + (observed.get(`${to}:${from}`) ?? Infinity);
    return { name: t.name, anchor: t.last.platform, x: t.last.x, travelMs, group: new Set<number>() };
  });
  if (actors.some(a => !a.anchor || !rows.some(r => r[0] === a.anchor))) return fail("等待全员实际接地站位");
  const targets = rows.filter(r => productive.has(r[0]) && r[2] > r[1]);
  if (!targets.length) return fail("缺少可定位的刷点或怪物观察");
  const platforms: Record<string, Platform> = {};
  if (targets.length === 1 && actors.every(a => a.anchor === targets[0][0] && a.x !== undefined)) {
    const [id, left, right] = targets[0];
    const width = right - left + 1;
    if (width < actors.length * 2) return fail("单台不足以容纳全员");
    actors.sort((a, b) => a.x! - b.x! || a.name.localeCompare(b.name));
    actors.forEach(({ name }, i) => {
      const lo = left + Math.floor(width * i / actors.length);
      const hi = left + Math.floor(width * (i + 1) / actors.length) - 1;
      platforms[name] = { terrain_version: version, platforms: `${id}:${lo}:${hi}` };
    });
    return { platforms, reason: "同一长台按实际站位排序切段，入区仍需本端核验" };
  }

  // Start with the least flexible actor. Keep full platforms together and only
  // grow a group across directly verified neighbours, never across empty X bands.
  const available = new Set(targets.map(r => r[0]));
  const seeds = actors.map(a => ({ actor: a, choices: [...available].filter(id => Number.isFinite(a.travelMs(a.anchor!, id)))
    .sort((x, y) => a.travelMs(a.anchor!, x) - a.travelMs(a.anchor!, y)) }));
  for (const { actor, choices } of seeds.sort((a, b) => a.choices.length - b.choices.length)) {
    const id = choices.find(id => available.has(id));
    if (id === undefined) return fail("平台不足或单向不可返：缺少匹配的双向通路与本人往返实测");
    actor.group.add(id);
    available.delete(id);
  }
  let progress = true;
  while (progress && available.size) {
    progress = false;
    for (const actor of actors) {
      const id = [...available].find(id => [...actor.group].some(from => Number.isFinite(actor.travelMs(from, id))));
      if (id === undefined) continue;
      actor.group.add(id);
      available.delete(id);
      progress = true;
    }
  }
  for (const { name, group } of actors) {
    const zone = targets.filter(([id]) => group.has(id)).map(([id, l, r]) => `${id}:${l}:${r}`).join(",");
    if (zone.length > 480) return fail("责任平台集合超出本端容量");
    platforms[name] = { terrain_version: version, platforms: zone };
  }
  return { platforms, reason: `按落点与双向实测分配完整平台，${available.size} 个平台缺少往返依据未分配` };
}
