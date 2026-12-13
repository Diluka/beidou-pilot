// A worker thread per enabled environment keeps synchronous snapshot I/O off the HTTP/RFB loop.
import { parentPort, workerData } from "node:worker_threads";
import { coordinate, FleetBusy } from "./runtime.ts";
import { FleetStore } from "./store.ts";
import { webEnabled, type Environment } from "./protocol.ts";

const { root, environment }: { root: string; environment: Environment } = workerData;
if (!webEnabled(environment)) throw new Error("未启用该分区的 Web 协调器");

let stop: (() => void) | undefined;
let retry: NodeJS.Timeout;
let lastError = "";
function failed(error: unknown) {
  const message = error instanceof FleetBusy ? "已有协调器，等待原进程释放锁" : String(error);
  if (message !== lastError) console.error(`[botfleet:${environment}] ${message}`);
  lastError = message;
  retry = setTimeout(start, 10_000);
}

function start() {
  try {
    const store = new FleetStore(root, environment, "web");
    stop = coordinate(store, false, failed);
    console.log(`[botfleet:${environment}] 协调器已启动`);
    lastError = "";
  } catch (error) {
    failed(error);
  }
}

parentPort!.once("message", () => {
  clearTimeout(retry);
  stop?.();
  parentPort!.close();
});
start();
