import { existsSync, lstatSync, mkdirSync, realpathSync } from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import type { WorkbenchEnvironment } from "../contracts.ts";
import { repositoryRoot } from "../processes.ts";
import { workbenchBindings } from "../workbench-config.ts";
import type { CatalogRow } from "./types.ts";

interface Binding {
  directory: string;
  identity: string;
  version: string;
  characterId: number | null;
}

export interface StoredEntry {
  binding: Binding | null;
  run: string | null;
  checkedAt?: number;
  row: CatalogRow;
}

// Replacing config.yml can be just a management edit. Only a new directory
// (archive and recreate) or another character changes the profile identity.
export function sameBinding(a: Binding | null | undefined, b: Binding | null | undefined) {
  return !!a && !!b && a.directory === b.directory && a.identity === b.identity && a.characterId === b.characterId;
}

function metadata(directory: string) {
  const dir = lstatSync(/* turbopackIgnore: true */ directory, { throwIfNoEntry: false });
  if (!dir?.isDirectory() || realpathSync(/* turbopackIgnore: true */ directory) !== directory) return;
  const file = lstatSync(path.join(directory, "config.yml"), { throwIfNoEntry: false, bigint: true });
  if (!file?.isFile() || file.nlink !== BigInt(1)) return;
  return { directory, identity: `${dir.dev}:${dir.ino}:${dir.birthtimeMs}`, version: `${file.ino}:${file.ctimeNs}:${file.mtimeNs}` };
}

// Keep the version alongside the public CID (including null for invalid/unbound
// files) so unchanged roles never start Python, even across collector restarts.
export async function readBindings(requests: { directory: string; previous?: Binding | null }[]) {
  const result = new Map<string, Binding>();
  const changed = requests.flatMap(({ directory, previous }) => {
    const current = metadata(directory);
    if (!current) return [];
    if (previous?.directory === directory && previous.identity === current.identity && previous.version === current.version) {
      result.set(directory, previous);
      return [];
    }
    return [current];
  });
  const ids = await workbenchBindings(changed.map(item => item.directory));
  changed.forEach((item, index) => {
    const after = metadata(item.directory);
    if (after?.identity === item.identity && after.version === item.version) {
      result.set(item.directory, { ...item, characterId: ids[index] });
    }
  });
  return result;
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
