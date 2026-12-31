import { execFile } from "node:child_process";
import { existsSync, lstatSync, realpathSync } from "node:fs";
import path from "node:path";
import { z } from "zod";
import { repositoryRoot } from "./processes.ts";

const settings = z.object({ enabled: z.array(z.string()), targetJob: z.int32().nullable(), revision: z.string() });
const bindings = z.array(z.int32().positive().nullable());
const identity = z.object({ characterId: z.int32().positive().nullable() });
class InvalidConfig extends Error {}

// The container mounts the checkout. Local tests may use a separate storage root
// and run from either web/ or the repository root.
function configProgram() {
  const script = "cli/beidou_pilot/workbench_config.py";
  const mounted = path.join(/* turbopackIgnore: true */ repositoryRoot(), script);
  if (existsSync(/* turbopackIgnore: true */ mounted)) return mounted;
  return path.resolve(/* turbopackIgnore: true */ process.cwd(), path.basename(process.cwd()) === "web" ? ".." : ".", script);
}

async function run(command: "show" | "save" | "create" | "bindings", directories: string[], input?: unknown) {
  const output = await new Promise<string>((resolve, reject) => {
    const child = execFile("python3", ["-B", configProgram(), command, ...directories], { timeout: 15_000 },
      (error, stdout, stderr) => {
        if (!error) resolve(stdout);
        else reject(error.code === 2 && stderr.trim() ? new InvalidConfig(stderr.trim()) : new Error("无法执行工作台配置工具。"));
      });
    child.stdin?.once("error", () => reject(new Error("无法提交工作台配置。")));
    child.stdin?.end(JSON.stringify(input));
  });
  return JSON.parse(output) as unknown;
}

export async function workbenchConfig(command: "show" | "save" | "create", directory: string, input?: unknown) {
  return settings.parse(await run(command, [directory], input));
}

interface ConfigVersion {
  directory: string;
  identity: string;
  version: string;
}

export interface Binding extends ConfigVersion {
  characterId: number | null;
}

function metadata(directory: string) {
  const dir = lstatSync(/* turbopackIgnore: true */ directory, { throwIfNoEntry: false });
  if (!dir?.isDirectory() || realpathSync(/* turbopackIgnore: true */ directory) !== directory) return;
  const file = lstatSync(path.join(/* turbopackIgnore: true */ directory, "config.yml"), { throwIfNoEntry: false, bigint: true });
  if (!file?.isFile() || file.nlink !== BigInt(1)) return;
  return { directory, identity: `${dir.dev}:${dir.ino}:${dir.birthtimeMs}`, version: `${file.ino}:${file.ctimeNs}:${file.mtimeNs}` };
}

function unchanged(a: ConfigVersion, b?: ConfigVersion | null) {
  return a.directory === b?.directory && a.identity === b.identity && a.version === b.version;
}

// Only public IDs are cached. The catalog also persists versions across restarts.
const verified = new Map<string, ConfigVersion & { characterId: number | null | undefined }>();

export async function readBindings(requests: { directory: string; previous?: Binding | null }[]) {
  const result = new Map<string, Binding>();
  const changed = requests.flatMap(({ directory, previous }) => {
    const current = metadata(directory);
    if (!current) return [];
    const cached = verified.get(directory);
    if (cached && unchanged(current, cached)) {
      result.set(directory, { ...current, characterId: cached.characterId ?? null });
      return [];
    }
    if (!previous || !unchanged(current, previous)) return [current];
    result.set(directory, previous);
    if (previous.characterId !== null) verified.set(directory, previous);
    return [];
  });
  if (!changed.length) return result;
  const ids = bindings.length(changed.length).parse(await run("bindings", changed.map(item => item.directory)));
  changed.forEach((item, index) => {
    if (!unchanged(item, metadata(item.directory))) return;
    const binding = { ...item, characterId: ids[index] };
    result.set(item.directory, binding);
    // Batch null may mean invalid or unbound. Only show can verify the latter.
    if (binding.characterId !== null) verified.set(item.directory, binding);
  });
  return result;
}

export async function clientCharacterId(directory: string) {
  const current = metadata(directory);
  if (!current) return;
  const cached = verified.get(directory);
  if (cached && unchanged(current, cached)) return cached.characterId;
  let characterId: number | null | undefined;
  try {
    characterId = identity.parse(await run("show", [directory])).characterId;
  } catch (error) {
    if (!(error instanceof InvalidConfig)) throw error;
    characterId = undefined;
  }
  if (!unchanged(current, metadata(directory))) return;
  verified.set(directory, { ...current, characterId });
  return characterId;
}
