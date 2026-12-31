import path from "node:path";
import { z } from "zod";
import type { WorkbenchEnvironment, WorkbenchSummary } from "../contracts.ts";
import { publication } from "../coop/bindings.ts";
import { readDetails } from "./observe.ts";
import { DETAIL_MS } from "./query.ts";
import { readBindings } from "../workbench-config.ts";
import { loadSnapshot, sameBinding, saveSnapshot, type StoredEntry } from "./store.ts";

const identity = z.object({ character_id: z.int32().positive(), world: z.int().nonnegative().default(0) });
const registration = identity.extend({ container_id: z.string(), run_id: z.string().regex(/^[A-Za-z0-9][\w.-]*$/) });
const state = z.object({
  ready: z.literal(true), instance_id: z.string().min(1), run_id: z.string(), observed_at_ms: z.int().positive(),
  map_id: z.int32().nonnegative().nullable(),
  character: z.object({
    id: z.int32().positive(), name: z.string().min(1), job: z.int32().nonnegative().nullable(), level: z.int32().positive().nullable(),
  }),
});

function observeRole(role: WorkbenchSummary, account: StoredEntry["binding"], previous?: StoredEntry) {
  const entry: StoredEntry = previous && sameBinding(previous.binding, account) ? previous : {
    binding: account, run: null,
    row: {
      id: role.id, name: role.name, status: role.status, source: null, freshness: "unknown",
      characterId: null, characterName: null, job: null, level: null, mapId: null, channel: null,
      observedAt: null, channelAt: null, skillsAt: null, equipmentAt: null,
      skillsComplete: false, equipmentComplete: false, skills: [], equipment: [],
    },
  };
  entry.binding = account;
  const { row } = entry;
  const wasStopped = previous?.row.status === "stopped";
  row.status = role.status;
  row.freshness = row.observedAt === null ? "unknown" : "historical";
  if (!account?.characterId || role.status === "error") return { entry };

  // A retained final publication can seed history, including runs while Web was down.
  const runtime = path.join(account.directory, "runtime/default");
  const file = publication(path.join(runtime, "host.json"));
  const host = registration.safeParse(file?.data).data;
  if (!host || host.character_id !== account.characterId || host.world !== 0 ||
      (role.running && role.containerId !== host.container_id)) return { entry };
  if (!role.running && wasStopped && entry.run?.startsWith(`${host.run_id}:`)) return { entry };
  const native = state.safeParse(publication(path.join(runtime, host.run_id, "runtime/bridge/state.json"))?.data).data;
  if (!native || native.run_id !== host.run_id || native.character.id !== host.character_id) return { entry };
  const age = Date.now() - native.observed_at_ms;
  if (age < 0 || native.observed_at_ms < (row.observedAt ?? 0)) return { entry };
  const current = role.running && age <= 1000;
  const run = `${native.run_id}:${native.instance_id}`;
  if (entry.run !== run || row.characterName !== native.character.name) {
    entry.run = run;
    entry.checkedAt = undefined;
    row.channel = row.channelAt = null;
    row.skillsAt = row.equipmentAt = null;
    row.skillsComplete = row.equipmentComplete = false;
    row.skills = [];
    row.equipment = [];
  }
  row.freshness = current ? "current" : "historical";
  row.observedAt = native.observed_at_ms;
  row.source = "client";
  row.characterId = native.character.id;
  row.characterName = native.character.name;
  row.job = native.character.job;
  row.level = native.character.level;
  row.mapId = native.map_id;
  return { entry, native: current ? native : undefined };
}

export async function collectCatalog(root: string, environment: WorkbenchEnvironment, roles: WorkbenchSummary[], read = readDetails) {
  const previous = new Map(loadSnapshot(environment)?.entries.map(entry => [entry.row.id, entry]));
  const collectedAt = Date.now();
  const selected = roles.filter(role => role.environment === environment).map(role => ({
    role, directory: path.join(root, "private/workbenches", role.id), previous: previous.get(role.id)?.binding,
  }));
  const bindings = await readBindings(selected);
  const samples = selected.map(({ role, directory }) => ({
    role, directory, ...observeRole(role, bindings.get(directory) ?? null, previous.get(role.id)),
  }));
  // The list is a batch read. Only live clients need the heavier native detail queries;
  // take the oldest first so a large fleet never spawns one CLI process per role at once.
  const due = samples.filter(s => s.native && collectedAt - (s.entry.checkedAt ?? 0) >= DETAIL_MS)
    .sort((a, b) => (a.entry.checkedAt ?? 0) - (b.entry.checkedAt ?? 0)).slice(0, 2);
  const details = await Promise.all(due.map(sample => read(sample.role.id)));
  const refreshed = await readBindings(due.map(({ directory, entry }) => ({ directory, previous: entry.binding })));
  due.forEach((sample, index) => {
    const { entry, role, directory } = sample;
    const { checkedAt, facts, stage } = details[index];
    entry.checkedAt = checkedAt;
    const after = observeRole(role, refreshed.get(directory) ?? null, entry);
    sample.entry = after.entry;
    if (!after.native || after.entry !== entry || after.native.run_id !== sample.native?.run_id ||
        after.native.instance_id !== sample.native.instance_id || after.native.character.name !== sample.native.character.name) return;
    const { row } = entry;
    if (stage && stage.client.run_id === after.native.run_id && stage.instance_id === after.native.instance_id &&
        stage.character.id === row.characterId) {
      row.channel = stage.channel;
      row.channelAt = checkedAt;
    }
    if (!facts || facts.character_id !== row.characterId || facts.name !== row.characterName) return;
    if (facts.skills) {
      row.skills = facts.skills.items;
      row.skillsComplete = facts.skills.complete;
      row.skillsAt = checkedAt;
    }
    if (facts.equipment) {
      row.equipment = facts.equipment.items;
      row.equipmentComplete = facts.equipment.complete;
      row.equipmentAt = checkedAt;
    }
  });
  saveSnapshot(environment, collectedAt, samples.map(sample => sample.entry));
}
