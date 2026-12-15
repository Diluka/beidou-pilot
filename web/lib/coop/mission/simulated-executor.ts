import { DatabaseSync } from "node:sqlite";
import type { Operation } from "./model.ts";

// Independent recipient-side ledger. In this offline adapter one inserted row IS one simulated call.
export class SimulatedExecutor {
  private readonly db: DatabaseSync;
  private readonly clock: () => number;

  constructor(path: string, clock = Date.now) {
    this.clock = clock;
    this.db = new DatabaseSync(path);
    this.db.exec(`CREATE TABLE IF NOT EXISTS calls (
      environment TEXT, mission TEXT, stage TEXT, attempt INTEGER, operation TEXT, owner INTEGER,
      PRIMARY KEY(environment, mission, stage, attempt, operation)
    )`);
  }

  submit(op: Operation): boolean {
    const now = this.clock();
    if (op.result !== "unknown" || op.owner !== op.target.characterId || op.environment !== op.target.environment ||
        now < op.submittedAt || now >= op.expiresAt) return false;
    return this.db.prepare("INSERT INTO calls VALUES (?,?,?,?,?,?) ON CONFLICT DO NOTHING")
      .run(op.environment, op.missionId, op.stageId, op.attempt, op.operationId, op.owner).changes === 1;
  }

  count(op: Operation): number {
    const row = this.db.prepare(`SELECT count(*) AS n FROM calls WHERE
      environment=? AND mission=? AND stage=? AND attempt=? AND operation=?`)
      .get(op.environment, op.missionId, op.stageId, op.attempt, op.operationId);
    return Number(row!.n);
  }

  close(): void { this.db.close(); }
}
