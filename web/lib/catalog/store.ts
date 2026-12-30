import { existsSync, lstatSync, mkdirSync } from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import type { WorkbenchEnvironment } from "../contracts.ts";
import { repositoryRoot } from "../processes.ts";
import type { CatalogRow } from "./types.ts";

export interface StoredEntry {
  binding: { file: string; version: string; characterId: number; world: number; stamp: number } | null;
  run: string | null;
  checkedAt?: number;
  row: CatalogRow;
}

// An archive, replacement or rebind can happen between inventory passes. Compare
// metadata only; the query path never reads credentials, notes or live client files.
export function bindingVersion(file: string) {
  const stat = lstatSync(/* turbopackIgnore: true */ file, { throwIfNoEntry: false });
  return stat?.isFile() ? `${stat.ino}:${stat.mtimeMs}` : undefined;
}

function catalogPath(environment: WorkbenchEnvironment) {
  const directory = process.env.BEIDOU_WEB_SESSION_FILE
    ? path.dirname(process.env.BEIDOU_WEB_SESSION_FILE) : path.join(repositoryRoot(), "private");
  return path.join(directory, `catalog-${environment}.sqlite`);
}

// One collector publishes the membership and observations together. Removed workbenches
// leave the snapshot on the next successful inventory, not on a failed Docker call.
export function saveSnapshot(environment: WorkbenchEnvironment, collectedAt: number, entries: StoredEntry[]) {
  const file = catalogPath(environment);
  mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  const db = new DatabaseSync(file, { timeout: 500 });
  try {
    db.exec(`BEGIN IMMEDIATE;
      CREATE TABLE IF NOT EXISTS inventory (id INTEGER PRIMARY KEY CHECK(id=1), collected_at INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS profiles (name TEXT PRIMARY KEY, body TEXT NOT NULL);`);
    db.prepare("INSERT OR REPLACE INTO inventory VALUES (1, ?)").run(collectedAt);
    db.prepare("DELETE FROM profiles WHERE name NOT IN (SELECT value FROM json_each(?))")
      .run(JSON.stringify(entries.map(e => e.row.name)));
    const update = db.prepare(`INSERT INTO profiles VALUES (?, ?) ON CONFLICT(name)
      DO UPDATE SET body=excluded.body WHERE body<>excluded.body`);
    for (const entry of entries) update.run(entry.row.name, JSON.stringify(entry));
    db.exec("COMMIT");
  } finally {
    if (db.isTransaction) db.exec("ROLLBACK");
    db.close();
  }
}

export function loadSnapshot(environment: WorkbenchEnvironment, name?: string) {
  const file = catalogPath(environment);
  if (!existsSync(file)) return;
  const db = new DatabaseSync(file, { readOnly: true, timeout: 250 });
  try {
    if (!db.prepare("SELECT 1 FROM sqlite_schema WHERE name='inventory'").get()) return;
    const records = db.prepare(`SELECT collected_at, body FROM inventory LEFT JOIN profiles
      ON (? IS NULL OR name=?) ORDER BY name`).all(name ?? null, name ?? null);
    if (!records.length) return;
    const entries: StoredEntry[] = records.flatMap(r => r.body === null ? [] : [JSON.parse(String(r.body))]);
    return { collectedAt: Number(records[0].collected_at), entries };
  } finally {
    db.close();
  }
}
