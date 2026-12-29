// A worker thread per environment keeps synchronous snapshot I/O off the HTTP/RFB loop.
import { parentPort, workerData } from "node:worker_threads";
import { coordinate, FleetBusy } from "./runtime.ts";
import { FleetStore } from "./store.ts";
import { POLL, type Environment } from "./protocol.ts";
import { isTacticsBusy } from "../coop/tactics/store.ts";
import type { FleetInput } from "../coop/dispatch.ts";
import type { ChatConfig } from "../coop/chat-config.ts";
import { startChat } from "../coop/chat-director.ts";
import { HuntLink, Observers } from "./remote.ts";

const { root, environment, chat }: { root: string; environment: Environment; chat?: ChatConfig } = workerData;

let stop: (() => void) | undefined;
let stopChat: (() => void) | undefined;
let retry: NodeJS.Timeout;
let lastError = "";
const observers = new Observers();
let link: HuntLink | undefined;
function failed(error: unknown, delay = 10_000) {
  stopChat?.();
  stopChat = undefined;
  link = undefined;
  const message = error instanceof FleetBusy ? "已有协调器，等待原进程释放锁" : String(error);
  if (message !== lastError) console.error(`[botfleet:${environment}] ${message}`);
  lastError = message;
  retry = setTimeout(start, delay);
}

function start() {
  try {
    const store = new FleetStore(root, environment, "web");
    stop = coordinate(store, false, failed, clock => {
      link = new HuntLink(root, store, observers, plan => parentPort!.postMessage(plan), clock);
      return link;
    });
    console.log(`[botfleet:${environment}] 协调器已启动`);
    if (chat) stopChat = startChat(store, chat);
    lastError = "";
  } catch (error) {
    failed(error, isTacticsBusy(error) ? POLL : undefined);
  }
}

parentPort!.on("message", (input: FleetInput | "stop") => {
  if (input !== "stop") {
    if (input.event === "assignment.result") {
      input.reply.postMessage(link?.result(input.message) ?? { ok: false, code: "worker_unavailable" });
      input.reply.close();
    } else observers.receive(input);
    return;
  }
  clearTimeout(retry);
  stopChat?.();
  stop?.();
  parentPort!.close();
});
start();
