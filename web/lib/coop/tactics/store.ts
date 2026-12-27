import { mkdirSync } from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import { FleetStore } from "../../fleet/store.ts";
import { FRESH, type Environment, type Identity, type Platform } from "../../fleet/protocol.ts";
import type { EvidenceWindow, HuntPreview } from "../preview/index.ts";
import type { Policy as Execution, Report } from "../preview/windows.ts";

// SQLite's primary result code is the low byte, including for BUSY_SNAPSHOT, etc.
export function isTacticsBusy(error: unknown): boolean {
  return error instanceof Error && "code" in error && error.code === "ERR_SQLITE_ERROR" &&
    "errcode" in error && typeof error.errcode === "number" && (error.errcode & 0xff) === 5;
}

export type Policy = "auto" | Execution;
export const PREVIEW_TTL = 2 * FRESH;
export type Selection = { partyRef: string; rosterVersion: number; policy: Policy };
export type Plan = {
  policy: Execution; since: number; reason: string; trial?: boolean; rollback?: boolean; missingSince?: number;
  advisory?: true;
  window?: EvidenceWindow;
  platforms?: Record<string, Platform>;
  auto?: {
    profile?: string; key?: string; rejected?: string[];
    pending?: { key: string; since: number; observed: number };
    baseline?: Report; previous?: { platforms: Record<string, Platform>; key: string };
    adopted?: Report; restored?: boolean; decline?: { since: number; observed: number };
  };
};
export type Team = Selection & {
  members: { name: string; identity: Identity; roster: number[] }[];
  version: number; plan: Plan; expires: number; preview: HuntPreview | null; observed: number;
};

// The web worker owns membership and the chosen plan. HTTP only updates preference;
// the background reader can only attach evidence to the exact plan it evaluated.
export class TacticsStore {
  protected readonly db: DatabaseSync;
  private readonly fleet: FleetStore;

  constructor(root: string, environment: Environment, usage: "worker" | "preview" | "http" = "http") {
    this.fleet = new FleetStore(root, environment);
    const { directory } = this.fleet;
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    this.db = new DatabaseSync(path.join(directory, "tactics.sqlite"), { timeout: 250 });
    try {
      // One local worker owns the journal mode. Avoid a disk sync under the writer lock
      // for every half-second heartbeat and disposable preview. HTTP selections stay durable.
      if (usage === "worker") this.db.exec("PRAGMA journal_mode=WAL");
      if (usage !== "http") this.db.exec("PRAGMA synchronous=NORMAL");
      this.db.exec(`CREATE TABLE IF NOT EXISTS tactics (
        scene TEXT PRIMARY KEY, partyRef TEXT UNIQUE NOT NULL, rosterVersion INTEGER NOT NULL,
        members TEXT NOT NULL, expires INTEGER NOT NULL, policy TEXT NOT NULL, version INTEGER NOT NULL,
        plan TEXT NOT NULL, preview TEXT, observed INTEGER NOT NULL, eligible INTEGER NOT NULL DEFAULT 1
      )`);
    } catch (error) {
      this.db.close();
      throw error;
    }
  }

  close(): void { this.db.close(); }

  current(now: number, scene?: string): Team[] {
    // The fleet heartbeat can withdraw controls even while the SQLite writer is blocked.
    if (!scene && this.fleet.loadState()?.tactics_busy) return [];
    const rows = scene ? this.db.prepare("SELECT * FROM tactics WHERE scene=?").all(scene)
      : this.db.prepare("SELECT * FROM tactics WHERE eligible AND expires > ? AND expires <= ?").all(now, now + FRESH);
    return rows.map(row => ({
      partyRef: String(row.partyRef), rosterVersion: Number(row.rosterVersion), version: Number(row.version),
      policy: row.policy as Policy, expires: Number(row.expires), members: JSON.parse(String(row.members)),
      plan: JSON.parse(String(row.plan)), observed: Number(row.observed),
      preview: now >= Number(row.observed) && now - Number(row.observed) < PREVIEW_TTL
        ? JSON.parse(String(row.preview)) : null,
    }));
  }

  accept({ partyRef, rosterVersion, policy }: Selection, now: number): boolean {
    this.db.exec("BEGIN IMMEDIATE");
    try {
      // Recheck after any wait for the lock, before accepting an old page's choice.
      const state = this.fleet.loadState();
      if (state?.stopped || state?.tactics_busy) return false;
      const result = this.db.prepare(`UPDATE tactics SET policy=?, version=version+1,
        preview=CASE WHEN policy=? THEN preview ELSE NULL END,
        plan=CASE WHEN policy='auto' AND ?='auto' THEN plan ELSE json_remove(plan,'$.rollback','$.auto') END
        WHERE eligible AND partyRef=? AND rosterVersion=? AND expires > ? AND expires <= ?`)
        .run(policy, policy, policy, partyRef, rosterVersion, now, now + FRESH);
      this.db.exec("COMMIT");
      return result.changes === 1;
    } finally {
      if (this.db.isTransaction) this.db.exec("ROLLBACK");
    }
  }

  record(team: Team, preview: HuntPreview, observed: number): void {
    this.db.prepare(`UPDATE tactics SET preview=?, observed=? WHERE eligible AND partyRef=? AND rosterVersion=?
      AND version=? AND json_extract(plan,'$.since')=? AND json_extract(plan,'$.policy')=?
      AND json_extract(plan,'$.advisory') IS ? AND observed < ?`)
      .run(JSON.stringify(preview), observed, team.partyRef, team.rosterVersion, team.version,
        team.plan.since, team.plan.policy, team.plan.advisory ? 1 : null, observed);
  }
}

export function project(team: Team) {
  const { partyRef, rosterVersion, version, policy, preview } = team;
  const plan = { ...team.plan };
  delete plan.auto; // Internal baseline, rejected candidates and timers are not part of the public plan.
  delete plan.window;
  const { party_id: partyId, map_id: mapId } = team.members[0].identity;
  return { partyRef, rosterVersion, version, partyId, mapId, policy, preview, plan, expires: team.expires,
    members: team.members.map(({ name, identity }) => ({ name, characterId: identity.character_id })) };
}

export type TacticsView = ReturnType<typeof project>;

export function readTactics(root: string, environment: Environment, now: number): TacticsView[] {
  const store = new TacticsStore(root, environment);
  try {
    return store.current(now).map(project);
  } finally {
    store.close();
  }
}
