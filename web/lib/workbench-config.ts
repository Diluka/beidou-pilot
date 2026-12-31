import { execFile } from "node:child_process";
import { existsSync } from "node:fs";
import path from "node:path";
import { z } from "zod";
import { repositoryRoot } from "./processes.ts";

const settings = z.object({ enabled: z.array(z.string()), targetJob: z.int32().nullable(), revision: z.string() });
const bindings = z.array(z.int32().positive().nullable());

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
        else reject(new Error(error.code === 2 && stderr.trim() ? stderr.trim() : "无法执行工作台配置工具。"));
      });
    child.stdin?.once("error", () => reject(new Error("无法提交工作台配置。")));
    child.stdin?.end(JSON.stringify(input));
  });
  return JSON.parse(output) as unknown;
}

export async function workbenchConfig(command: "show" | "save" | "create", directory: string, input?: unknown) {
  return settings.parse(await run(command, [directory], input));
}

export async function workbenchBindings(directories: string[]) {
  if (!directories.length) return [];
  return bindings.length(directories.length).parse(await run("bindings", directories));
}
