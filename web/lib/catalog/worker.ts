import { parentPort } from "node:worker_threads";
import { mainCheckout } from "../processes.ts";
import { listWorkbenches } from "../workbenches.ts";
import { workflowRestartRequest } from "../workflow-restart.ts";
import { collectCatalog } from "./collector.ts";
import { POLL_MS } from "./query.ts";

const root = await mainCheckout();
let stopping = false;
let timer: NodeJS.Timeout;
parentPort!.once("message", () => {
  stopping = true;
  clearTimeout(timer);
});

async function refresh() {
  try {
    const roles = await listWorkbenches();
    for (const role of roles) {
      const request = workflowRestartRequest(root, role);
      if (request && !stopping) parentPort!.postMessage(request);
    }
    await Promise.all((["dev", "live"] as const).map(async environment => {
      try {
        await collectCatalog(root, environment, roles);
      } catch {
        console.error(`[catalog:${environment}] 档案刷新失败，保留上次核对记录。`);
      }
    }));
  } catch {
    console.error("[catalog] 无法获取工作台列表，保留上次核对记录。");
  }
  if (!stopping) timer = setTimeout(refresh, POLL_MS);
}

void refresh();
