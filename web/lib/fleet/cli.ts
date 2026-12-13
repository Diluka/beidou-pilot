import { execFileSync } from "node:child_process";
import { dirname } from "node:path";
import { Fleet } from "./engine.ts";
import { coordinate, FleetBusy } from "./runtime.ts";
import { FleetStore } from "./store.ts";

function main(args: string[]) {
  const usage = "用法：tools/botfleet plan|status dev|live，或 tools/botfleet run dev|live [--allow-live] [--retry-attach]";
  if (args.includes("--help") || args.includes("-h")) {
    console.log(usage);
    return;
  }
  const [action, ...rest] = args;
  const [environment, ...extra] = rest.filter(arg => !arg.startsWith("--"));
  const flags = rest.filter(arg => arg.startsWith("--"));
  if (!["run", "plan", "status"].includes(action) || (environment !== "dev" && environment !== "live") || extra.length ||
      flags.some(flag => action !== "run" || (flag !== "--allow-live" && flag !== "--retry-attach"))) {
    console.error(usage);
    process.exitCode = 2;
    return;
  }
  if (action === "run" && environment === "live" && !flags.includes("--allow-live")) {
    console.error("常驻服需要独立授权并指定 --allow-live");
    process.exitCode = 2;
    return;
  }
  const common = execFileSync("git", ["-C", import.meta.dirname, "rev-parse", "--path-format=absolute", "--git-common-dir"],
    { encoding: "utf8" }).trim();
  const store = new FleetStore(dirname(common), environment);
  if (action === "run") {
    const stop = coordinate(store, flags.includes("--retry-attach"), failure);
    process.once("SIGINT", stop);
    process.once("SIGTERM", stop);
    return;
  }
  const fleet = new Fleet(store);
  console.log(JSON.stringify(action === "plan" ? fleet.tick(Date.now(), true) : fleet.status(Date.now()), null, 2));
}

function failure(error: unknown) {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = error instanceof FleetBusy ? 3 : 4;
}

try {
  main(process.argv.slice(2));
} catch (error) {
  failure(error);
}
