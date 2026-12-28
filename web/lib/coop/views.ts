import { parseRole, type WorkbenchEnvironment } from "../contracts.ts";
import { fleetView } from "../fleet/status.ts";
import type { FleetView } from "../fleet-view.ts";
import type { HuntAnalysis } from "../hunt-analysis.ts";
import { repositoryRoot } from "../processes.ts";
import { readHuntSnapshot } from "./analytics/index.ts";
import { readTactics } from "./tactics/store.ts";

type HuntView = { view: "hunt"; environment: WorkbenchEnvironment; workbench: string };
type FleetIdentity = { view: "fleet"; environment: WorkbenchEnvironment };
export type ViewIdentity = HuntView | FleetIdentity;
export type ViewUpdate = { version: number; generatedAt: number } & (
  | (HuntView & { data: HuntAnalysis; order?: string[] })
  | (FleetIdentity & { data: FleetView })
);

export function parseView(value: unknown): ViewIdentity | null {
  if (!value || typeof value !== "object" || !("view" in value) || !("environment" in value)) return null;
  const { view, environment } = value;
  if (environment !== "live" && environment !== "dev") return null;
  const count = Object.keys(value).length;
  if (view === "fleet" && count === 2) return { view, environment };
  if (view !== "hunt" || count !== 3 || !("workbench" in value) || typeof value.workbench !== "string") return null;
  try {
    const { name } = parseRole(environment, value.workbench);
    return { view, environment, workbench: name };
  } catch {
    return null;
  }
}

type Listener = (update: ViewUpdate) => void;
type Stream = {
  listeners: Set<Listener>;
  latest?: ViewUpdate;
  refresh: () => void;
  timer?: ReturnType<typeof setTimeout>;
};
// The custom server and bundled Next routes load separate copies of this module.
const shared = globalThis as typeof globalThis & { beidouViewStreams?: Map<string, Stream> };
const streams = shared.beidouViewStreams ??= new Map<string, Stream>();

async function hunt(identity: HuntView, version: number, root = repositoryRoot()) {
  const generatedAt = Date.now();
  const data = await readHuntSnapshot(root, identity.environment, identity.workbench);
  return { ...identity, version, generatedAt, data };
}

function fleet(environment: WorkbenchEnvironment, version: number, root = repositoryRoot()) {
  const generatedAt = Date.now();
  let data: FleetView;
  try {
    data = fleetView(root, environment, generatedAt);
  } catch (error) {
    console.error(`[botfleet:${environment}] 快照读取失败`, error);
    data = {
      environment, service: "error", ageMs: null, validForMs: 0,
      owner: null, error: "无法核实协调状态，请检查状态文件或目录权限。", groups: [], bots: [], partyNames: {},
    };
  }
  if (data.service === "online" && data.owner === "web") {
    try {
      data.tactics = readTactics(root, environment, generatedAt);
      for (const team of data.tactics) data.validForMs = Math.min(data.validForMs, team.expires - generatedAt);
    } catch (error) {
      console.error(`[botfleet:${environment}] 战术读取失败`, error);
      data.error = "战术资料暂不可用，仍可查看协调状态。";
    }
  }
  return { view: "fleet" as const, environment, version, generatedAt, data };
}

export async function readHuntView(environment: string, workbench: string) {
  const role = parseRole(environment, workbench);
  const latest = streams.get(role.id)?.latest;
  if (latest?.view === "hunt" && Date.now() - latest.generatedAt < 3000) return latest;
  return hunt({ view: "hunt", environment: role.environment, workbench }, latest?.version ?? 0);
}

export function readFleetView(environment: WorkbenchEnvironment) {
  const latest = streams.get(environment)?.latest;
  if (latest?.view === "fleet" && Date.now() - latest.generatedAt < 1000) return latest;
  return fleet(environment, latest?.version ?? 0);
}

export function refreshHuntView(role: string): void {
  streams.get(role)?.refresh();
}

// Only changed reports travel over the socket. A late backfill may affect a locked
// historical round, so compare all bounded reports, not just the current one.
export function viewDelta(previous: ViewUpdate | undefined, next: ViewUpdate): ViewUpdate {
  if (next.view !== "hunt" || previous?.view !== "hunt") return next;
  const before = new Map(previous.data.runs.map(run => [run.id, run]));
  const runs = next.data.runs.filter(run => JSON.stringify(before.get(run.id)) !== JSON.stringify(run));
  return { ...next, order: next.data.runs.map(run => run.id), data: { ...next.data, runs } };
}

// The gateway owns session and workbench authorization, including revocation.
export function subscribeView(identity: ViewIdentity, send: Listener, root = repositoryRoot()): () => void {
  const key = identity.view === "hunt" ? `${identity.environment}/${identity.workbench}` : identity.environment;
  let stream = streams.get(key);
  if (!stream) {
    let reading = false;
    const current: Stream = { listeners: new Set(), refresh: () => void refresh() };
    async function refresh() {
      if (reading) return;
      reading = true;
      clearTimeout(current.timer);
      const version = (current.latest?.version ?? 0) + 1;
      try {
        const next = identity.view === "hunt" ? await hunt(identity, version, root) : fleet(identity.environment, version, root);
        const update = viewDelta(current.latest, next);
        current.latest = next;
        current.listeners.forEach(listener => listener(update));
      } catch (error) {
        // Do not extend freshness or advance a failed read. The browser also has an HTTP watchdog.
        console.error(`[coop:${key}] 视图刷新失败`, error);
      } finally {
        reading = false;
        if (current.listeners.size) current.timer = setTimeout(current.refresh, identity.view === "hunt" ? 3000 : 1000);
      }
    }
    stream = current;
    streams.set(key, stream);
  }
  stream.listeners.add(send);
  if (stream.latest) send(stream.latest);
  else stream.refresh();
  return () => {
    if (!stream.listeners.delete(send) || stream.listeners.size) return;
    clearTimeout(stream.timer);
    streams.delete(key);
  };
}
