import { DatabaseSync } from "node:sqlite";
import type { Environment } from "../../fleet/protocol.ts";
import type { Mission, MissionSpec } from "./model.ts";
import { checkMembers, withdraw } from "./model.ts";
import type { CoopStore } from "../store.ts";

export function closed(m: Mission): boolean {
  return m.status === "completed" || m.status === "cancelled" || m.status === "failed";
}

// The checkpoint contains the outbox itself. A failed write never produces a dispatchable return value.
export class Checkpoint {
  private readonly db: DatabaseSync;
  private readonly environment: Environment;
  protected readonly clock: () => number;

  constructor(path: string, environment: Environment, clock = Date.now) {
    this.environment = environment;
    this.clock = clock;
    this.db = new DatabaseSync(path);
    this.db.exec(`CREATE TABLE IF NOT EXISTS missions (
      environment TEXT, id TEXT, version INTEGER NOT NULL, state TEXT NOT NULL,
      PRIMARY KEY(environment, id)
    )`);
    // One coordinator per environment. Never replay an outbox or readiness from a previous process.
    for (const m of this.active()) {
      this.change(m, current => {
        withdraw(current);
        current.facts = [];
        current.status = "reconciling";
      });
    }
  }

  close(): void { this.db.close(); }

  active(): Mission[] {
    return this.db.prepare(`SELECT state FROM missions WHERE environment=? AND
      json_extract(state,'$.status') IN ('forming','running','paused','reconciling')`)
      .all(this.environment).map(row => JSON.parse(String(row.state)) as Mission);
  }

  read(missionId: string): Mission {
    const row = this.db.prepare("SELECT state FROM missions WHERE environment=? AND id=?")
      .get(this.environment, missionId);
    if (!row) throw new Error("unknown_mission");
    const m: Mission = JSON.parse(String(row.state));
    const now = this.clock();
    if (m.permit && m.permit.expiresAt <= now) delete m.permit;
    m.outbox = m.outbox.filter(p => p.expiresAt > now);
    return m;
  }

  create(spec: MissionSpec): Mission {
    const now = this.clock();
    const m: Mission = {
      ...spec, environment: this.environment, version: 1, attempt: 1, status: "forming", changedAt: now,
      verifiedAt: now, assignments: [], outbox: [], receipts: [], facts: [], readiness: [], token: 0,
      operations: [], stages: [spec.stageId],
    };
    if (!m.partyRef || !m.missionId || !m.stageId || m.rosterVersion < 1 || m.partyId < 1) throw new Error("invalid_mission");
    checkMembers(m, m.members, now);
    this.db.prepare("INSERT INTO missions VALUES (?,?,?,?)").run(this.environment, m.missionId, 1, JSON.stringify(m));
    return m;
  }

  protected change(expected: Mission, apply: (m: Mission, now: number) => void): Mission {
    if (expected.environment !== this.environment) throw new Error("identity_mismatch");
    this.db.exec("BEGIN IMMEDIATE");
    try {
      const m = this.read(expected.missionId);
      if (closed(m)) throw new Error("terminal_mission");
      if (m.version !== expected.version) throw new Error("version_conflict");
      const now = this.clock();
      apply(m, now);
      m.version++;
      m.changedAt = now;
      this.db.prepare("UPDATE missions SET version=?, state=? WHERE environment=? AND id=?")
        .run(m.version, JSON.stringify(m), this.environment, m.missionId);
      this.db.exec("COMMIT");
      return m;
    } finally {
      if (this.db.isTransaction) this.db.exec("ROLLBACK");
    }
  }

  async project(missionId: string, cache: Pick<CoopStore, "set">): Promise<void> {
    const m = this.read(missionId);
    const now = this.clock();
    const ttl = closed(m) ? m.changedAt + 86_400_000 - now : 3000;
    if (ttl <= 0) return;
    const { version, stageId, status, attempt, partyRef, rosterVersion, members } = m;
    const groups = members.map(({ characterId, groupId }) => ({ characterId, groupId }));
    const facts = m.facts.filter(f => f.shared && f.expiresAt > now).map(f => ({
      subject: f.payload.subject, value: f.payload.value, expiresAt: f.expiresAt, sceneId: f.context.sceneId,
      characterId: f.source.characterId, observedAt: f.observedAt,
    }));
    const readiness = m.readiness.filter(r => r.payload.ready && r.expiresAt > now)
      .map(r => ({ participant: r.participant, expiresAt: r.expiresAt }));
    const results = m.operations.map(({ operationId, stageId, attempt, result }) => ({ operationId, stageId, attempt, result }));
    await cache.set(this.environment, `missions:${missionId}:state`,
      JSON.stringify({ version, stageId, status, attempt, partyRef, rosterVersion, groups, facts, readiness, results }), ttl);
  }
}
