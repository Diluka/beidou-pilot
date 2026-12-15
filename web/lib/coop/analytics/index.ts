import { parseRole, type WorkbenchEnvironment } from "../../contracts.ts";
import type { HuntAnalysis, HuntSample } from "../../hunt-analysis.ts";
import { huntRound, readHuntAnalysis } from "../../hunt-log.ts";
import type { BotSource, CoopMessage } from "../protocol.ts";
import { StoreError, type CoopStore } from "../store.ts";
import { advance, hour, metrics, profile, subject, sumMetric, windows, type Progress } from "./intervals.ts";

type Storage = Pick<CoopStore, "eval">;
type Snapshot = (environment: string, name: string) => Promise<HuntAnalysis>;
const runtime = globalThis as typeof globalThis & { beidouHuntSnapshot?: Snapshot };
const retention = 2 * hour;
const capacity = 10_000;

// Redis stream IDs measure receipt, while ts_ms belongs to the original event.
// Only fetch the two possible neighbors of each point, never scan an entire
// stream in the write path. The index contains IDs, not duplicate samples.
const inspect = `
local out = {redis.call('GET', KEYS[3]) or ''}
for _, field in ipairs(ARGV) do
  local id = redis.call('HGET', KEYS[2], field)
  if id then
    local row = redis.call('XRANGE', KEYS[1], id, id)
    if #row > 0 then table.insert(out, row[1][2][4]) end
  end
end
return out`;

// Single writer, with an optimistic check for interleaved async batches. Losing
// the reply is safe: a retry will see the committed ranges before adding deltas.
const commit = `
if (redis.call('GET', KEYS[3]) or '') ~= ARGV[1] then return 0 end
local ttl, capacity = tonumber(ARGV[4]), tonumber(ARGV[5])
local now = redis.call('TIME')
local min = now[1] * 1000 + math.floor(now[2] / 1000) - ttl
redis.call('XTRIM', KEYS[1], 'MINID', tostring(min) .. '-0')
local recent = cjson.decode(redis.call('GET', KEYS[4]) or '[]')
local latest = cjson.decode(ARGV[8])
local excess = redis.call('XLEN', KEYS[1]) + (#ARGV - 8) / 2 - capacity
if excess > 0 then
  for _, row in ipairs(redis.call('XRANGE', KEYS[1], '-', '+', 'COUNT', excess)) do
    redis.call('HDEL', KEYS[2], row[2][2])
  end
end
for i = 9, #ARGV, 2 do
  local id = redis.call('XADD', KEYS[1], '*', 'k', ARGV[i], 'p', ARGV[i+1], 'live', ARGV[6])
  redis.call('HSET', KEYS[2], ARGV[i], id)
  redis.call('HPEXPIRE', KEYS[2], ttl, 'FIELDS', 1, ARGV[i])
end
redis.call('XTRIM', KEYS[1], 'MAXLEN', capacity)
redis.call('PEXPIRE', KEYS[1], ttl)
for i, bucket in ipairs(cjson.decode(ARGV[7])) do
  for field, amount in pairs(bucket.totals) do
    redis.call('HINCRBYFLOAT', KEYS[4+i], field, amount)
  end
  redis.call('PEXPIREAT', KEYS[4+i], bucket.untilMs)
end
for i, row in ipairs(recent) do
  if row.key == latest.key then
    latest.at = math.max(latest.at, row.at)
    table.remove(recent, i)
    break
  end
end
table.insert(recent, latest)
table.sort(recent, function(a,b) return a.at > b.at end)
recent[13] = nil
redis.call('SET', KEYS[4], cjson.encode(recent), 'PXAT', recent[1].at + ttl)
redis.call('SET', KEYS[3], ARGV[2], 'PXAT', ARGV[3])
return 1`;

// Pin the high watermark and length on page one. Read forward so new writes
// cannot move the page boundary. A missing cursor is a restart/trim, never
// permission to mix a cached prefix with a different stream.
const page = `
local after, last = ARGV[1], ARGV[2]
if after ~= '' and #redis.call('XRANGE', KEYS[1], after, after) == 0 then after = '' end
if last == '' then
  local tail = redis.call('XREVRANGE', KEYS[1], '+', '-', 'COUNT', 1)
  if #tail == 0 then return {'', '', 0} end
  last = tail[1][1]
end
local result = {after, last, redis.call('XLEN', KEYS[1])}
for _, row in ipairs(redis.call('XRANGE', KEYS[1], after == '' and '-' or '(' .. after, last, 'COUNT', 128)) do
  table.insert(result, {row[1], row[2][4], row[2][6]})
end
return result`;

type Entry = { id: string; point: HuntSample; current: boolean };
type Window = { entries: Entry[]; reading?: Promise<Entry[]> };
const caches = new WeakMap<Storage, Map<string, Window>>();

async function loadWindow(store: Storage, environment: WorkbenchEnvironment, name: string, cached: Entry[]) {
  let after = cached.at(-1)?.id ?? "", last = "", size = 0;
  const added: Entry[] = [];
  do {
    const [anchor, tail, length, ...rows] = await store.eval(environment, page, [`telemetry:${name}:samples`],
      [after, last]) as [string, string, number, ...[string, string, string][]];
    if (!last) {
      if (!anchor) cached = [];
      last = tail;
      size = length;
    } else if (!anchor || !rows.length) throw new StoreError("rejected");
    for (const [id, json, current] of rows) {
      added.push({ id, point: JSON.parse(json), current: current === "1" });
      after = id;
    }
  } while (last && after !== last);
  if (!added.length) return cached;
  return cached.concat(added).slice(-size);
}

export async function readTelemetryWindow(store: Storage, environment: WorkbenchEnvironment, name: string,
  now = Date.now()): Promise<{ samples: HuntSample[]; live: Set<string>; heatLive: Set<string> }> {
  const role = parseRole(environment, name).id;
  const cache = caches.get(store) ?? new Map<string, Window>();
  caches.set(store, cache);
  const window: Window = cache.get(role) ?? { entries: [] };
  cache.delete(role);
  cache.set(role, window);
  if (cache.size > 20) cache.delete(cache.keys().next().value!);
  window.reading ??= loadWindow(store, environment, name, window.entries)
    .then(rows => window.entries = rows).finally(() => { window.reading = undefined; });
  const rounds = new Map<string, HuntSample[]>();
  const live = new Set<string>();
  const heatLive = new Set<string>();
  for (const { id, point: p, current } of await window.reading) {
    if (Number.parseInt(id) <= now - retention || p.ts_ms <= now - retention || p.ts_ms > now) continue;
    const key = huntRound(p);
    const points = rounds.get(key) ?? [];
    points.push(p);
    rounds.set(key, points);
    if (current && now - p.ts_ms <= 5000) live.add(`${key}:${p.seq}`);
    // Heat is published every ~5s. Allow two publication intervals, but never
    // use this slower clock for presence, the current sample or the lease.
    if (current && p.heat && now - p.ts_ms <= 10_000) heatLive.add(`${key}:${p.seq}`);
  }
  const ordered = [...rounds.values()].map(points => points.sort((a, b) => a.seq - b.seq));
  ordered.sort((a, b) => b.at(-1)!.ts_ms - a.at(-1)!.ts_ms);
  return { samples: ordered.flat(), live, heatLive };
}

/** Private analytics input, not a console projection. */
export async function readTelemetry(store: Storage, environment: WorkbenchEnvironment, name: string,
  nowMs = Date.now()): Promise<HuntSample[]> {
  return (await readTelemetryWindow(store, environment, name, nowMs)).samples;
}

/** A bounded slice of one role/map profile. Callers select one resolution,
 * never add a minute bucket to its own constituent ten-second buckets. */
export async function readRollingStats(store: Storage, environment: WorkbenchEnvironment, name: string, sample: HuntSample,
  width: typeof windows[number][0], count: number, throughMs = Date.now()) {
  parseRole(environment, name);
  if (!Number.isInteger(count) || count < 1 || count > 128) throw new Error("每次只能读取 1 至 128 个时间桶。");
  const run = subject(name, sample);
  const prefix = profile(run, sample);
  const last = Math.floor(throughMs / width) * width;
  const keys = Array.from({ length: count }, (_, i) => `${prefix}:${width}:${last - i * width}`);
  const [cursor, ...rows] = await store.eval(environment, `
    local rows = {redis.call('GET', KEYS[1]) or ''}
    for i = 2, #KEYS do table.insert(rows, redis.call('HGETALL', KEYS[i])) end
    return rows`, [`telemetry:${name}:cursor:${run}`, ...keys], []) as [string, ...string[][]];
  const progress: Progress | undefined = cursor ? JSON.parse(cursor) : undefined;
  const totals: Record<string, number> = {};
  for (const row of rows) {
    for (let i = 0; i < row.length; i += 2) totals[row[i]] = (totals[row[i]] ?? 0) + Number(row[i + 1]);
  }
  const gap = !progress || progress.missing || progress.ranges.length !== 1 || progress.ranges[0][0] !== 1;
  return { totals, gap, metrics: Object.fromEntries(metrics.map(field => [field, sumMetric([{ totals }], field)])) };
}

async function fallback(root: string, environment: string, name: string): Promise<HuntAnalysis> {
  const analysis = await readHuntAnalysis(root, environment, name);
  return { ...analysis, source: "file", gap: true };
}

// The custom Node server and Next's bundled route have separate module caches.
// Standalone Next (no background runtime) continues to serve the original files.
export function readHuntSnapshot(root: string, environment: string, name: string): Promise<HuntAnalysis> {
  return runtime.beidouHuntSnapshot?.(environment, name) ?? fallback(root, environment, name);
}

export function createAnalytics(store: Storage, root: string) {
  const listeners = new Set<(role: string) => void>();
  async function cursors(source: BotSource): Promise<Record<string, number>> {
    if (source.characterId === undefined) return {};
    const saved = await store.eval(source.environment, "return redis.call('GET', KEYS[1])",
      [`telemetry:${source.workbench}:recent:${source.characterId}`], []) as string | null;
    if (!saved) return {};
    const recent: { key: string; at: number; cursor: string }[] = JSON.parse(saved);
    const since = Date.now() - retention;
    return Object.fromEntries(recent.filter(row => row.at > since).map(row => [row.key, Number(row.cursor)]));
  }
  async function ingest({ source, payload }: CoopMessage<"telemetry.samples">) {
    const { environment, workbench: name } = source;
    const points = payload.samples;
    const run = subject(name, points[0]);
    const keys = [`telemetry:${name}:samples`, `telemetry:${name}:index`, `telemetry:${name}:cursor:${run}`];
    const field = (seq: number) => `${run}:${seq}`;
    const adjacent = [...new Set(points.flatMap(p => [field(p.seq - 1), field(p.seq + 1)]))];
    const [saved, ...rows] = await store.eval(environment, inspect, keys, adjacent) as string[];
    const previous: Progress = saved ? JSON.parse(saved) : { ranges: [], until: 0, missing: false };
    const now = Date.now();
    const { samples, progress, buckets, cursor } = advance(name, points, previous, rows.map(row => JSON.parse(row)), now);
    if (samples.length) {
      const changes = buckets.map(({ until, totals }) => ({ untilMs: until, totals }));
      const recent = `telemetry:${name}:recent:${points[0].character_id}`;
      const ok = await store.eval(environment, commit, [...keys, recent, ...buckets.map(b => b.key)], [
        saved, JSON.stringify(progress), String(Math.max(progress.until, now + retention)), String(retention), String(capacity),
        source.characterId === points[0].character_id && source.sessionId === points[0].run.split(":")[0] ? "1" : "0",
        JSON.stringify(changes),
        JSON.stringify({ key: huntRound(points[0]), at: Math.max(...samples.map(p => p.ts_ms)), cursor: String(cursor) }),
        ...samples.flatMap(p => [field(p.seq), JSON.stringify(p)]),
      ]);
      if (ok !== 1) throw new StoreError("rejected"); // Retry this batch, not a later watermark.
      for (const listener of listeners) listener(`${environment}/${name}`);
    }
    return { ok: true as const, cursor, committed: points.map(p => p.seq) };
  }
  const snapshot: Snapshot = async (environment, name) => {
    const role = parseRole(environment, name);
    const raw = await readTelemetryWindow(store, role.environment, name).catch(error => {
      if (!(error instanceof StoreError)) throw error;
    });
    if (!raw) return fallback(root, environment, name);
    return readHuntAnalysis(root, environment, name, Date.now(), raw);
  };
  runtime.beidouHuntSnapshot = snapshot;
  return {
    ingest, cursors, snapshot,
    subscribe(listener: (role: string) => void) {
      listeners.add(listener);
      return () => { listeners.delete(listener); };
    },
    close() {
      listeners.clear();
      caches.delete(store);
      if (runtime.beidouHuntSnapshot === snapshot) delete runtime.beidouHuntSnapshot;
    },
  };
}
