import { execFile } from "node:child_process";
import path from "node:path";
import { mainCheckout, repositoryRoot } from "./processes.ts";

export type GameQuery = { kind: "monster" | "item" | "map"; query: string };
export type ReadGameInfo = (requests: GameQuery[], signal?: AbortSignal) => Promise<unknown[]>;

// One isolated IMG reader per batch. Only structured queries go over stdin; no model text in argv,
// no role directory, control token, provider credentials or game process in this lookup.
export const readGameInfo: ReadGameInfo = async (requests, signal) => {
  const output = await new Promise<string>((resolve, reject) => {
    const child = execFile("python3", ["-B", "-s", "-m", "beidou_pilot.game_info"], {
      cwd: path.join(/* turbopackIgnore: true */ repositoryRoot(), "cli"),
      env: {
        NODE_ENV: process.env.NODE_ENV, PATH: process.env.PATH, PYTHONUTF8: "1", BEIDOU_IMG_LIBRARY: process.env.BEIDOU_IMG_LIBRARY,
        MAPLE_RESOURCES_CONFIG: path.join(mainCheckout(), "private/workbenches/config/resources.json"),
      },
      timeout: 5000, signal, maxBuffer: 1024 * 1024,
    }, (error, stdout) => error ? reject(new Error("本地图鉴读取失败。")) : resolve(stdout));
    child.stdin?.once("error", reject);
    child.stdin?.end(JSON.stringify(requests));
  });
  const data: unknown = JSON.parse(output);
  return Array.isArray(data) && data.length === requests.length ? data : [];
};
