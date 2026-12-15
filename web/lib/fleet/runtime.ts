import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { Fleet } from "./engine.ts";
import { POLL } from "./protocol.ts";
import type { FleetStore } from "./store.ts";
import type { HuntLink } from "./remote.ts";

export class FleetBusy extends Error {}

// flock applies to the open file description. The utility exits immediately; Node keeps
// the descriptor until after release. This interlocks with older hosts as well as the CLI.
function acquire(directory: string) {
  fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
  const file = path.join(directory, ".lock");
  const fd = fs.openSync(file, fs.constants.O_CREAT | fs.constants.O_NOFOLLOW | fs.constants.O_RDWR, 0o600);
  try {
    const result = spawnSync("flock", ["-n", "-E", "3", "3"], { stdio: ["ignore", "ignore", "inherit", fd] });
    if (result.error) throw result.error;
    if (result.status === 3) throw new FleetBusy("该分区已有协调器运行");
    if (result.status !== 0) throw new Error("无法取得协调器文件锁");
    return fd;
  } catch (error) {
    fs.closeSync(fd);
    throw error;
  }
}

export function coordinate(store: FleetStore, retry: boolean, onError: (error: unknown) => void,
                           connect?: (clock: () => number) => HuntLink) {
  const fd = acquire(store.directory);
  let link: HuntLink | undefined;
  let fleet: Fleet;
  const offset = Date.now() - performance.now();
  const clock = () => Math.round(performance.now() + offset);
  let stopped = false;
  let timer: NodeJS.Timeout;

  function stop() {
    if (stopped) return;
    stopped = true;
    clearTimeout(timer);
    try {
      fleet.shutdown(clock());
    } finally {
      try { link?.close(); } finally { fs.closeSync(fd); }
    }
  }

  function poll() {
    const now = clock();
    try {
      if (Math.abs(Date.now() - now) > 1000) throw new Error("系统时间与单调时钟偏差超过 1 秒");
      store.saveState(fleet.tick(now));
      timer = setTimeout(poll, Math.max(0, now + POLL - clock()));
    } catch (error) {
      try { stop(); } catch (releaseError) { console.error("无法完成协调清退", releaseError); }
      onError(error);
    }
  }

  try {
    link = connect?.(clock);
    fleet = new Fleet(store, link);
    fleet.start(clock(), retry);
  } catch (error) {
    try { link?.close(); } finally { fs.closeSync(fd); }
    throw error;
  }
  timer = setTimeout(poll, 0);
  return stop;
}
