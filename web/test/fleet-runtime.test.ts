import assert from "node:assert/strict";
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import fs from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
import { Worker } from "node:worker_threads";
import { FleetStore } from "../lib/fleet/store.ts";
import { coordinate, FleetBusy } from "../lib/fleet/runtime.ts";
import { fleetView } from "../lib/fleet/status.ts";
import { webEnabled } from "../lib/fleet/protocol.ts";

function workspace(t: TestContext) {
  const root = fs.mkdtempSync(join(tmpdir(), "fleet-host-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  return root;
}

async function heartbeat(store: FleetStore) {
  const watcher = fs.watch(store.directory);
  const signal = AbortSignal.timeout(8000);
  try {
    let state = store.loadState();
    while (!state || state.stopped) {
      await once(watcher, "change", { signal });
      state = store.loadState();
    }
    return state;
  } finally {
    watcher.close();
  }
}

test("只有指定环境显式启用时才托管；不继承另一区的授权", t => {
  const saved = process.env;
  process.env = { ...saved, BEIDOU_FLEET_DEV: "1", BEIDOU_FLEET_LIVE: "0" };
  t.after(() => { process.env = saved; });
  assert.ok(webEnabled("dev"));
  assert.equal(webEnabled("live"), false);
  process.env.BEIDOU_FLEET_LIVE = "1";
  delete process.env.BEIDOU_FLEET_DEV;
  assert.ok(webEnabled("live"));
  assert.equal(webEnabled("dev"), false);
});

test("无浏览器时 Web 工作线程也发布心跳；同区独占、关闭释放、重启不继承旧轮", async t => {
  const root = workspace(t);
  const store = new FleetStore(root, "dev");
  fs.mkdirSync(store.directory, { recursive: true });
  const worker = new Worker(new URL("../lib/fleet/worker.ts", import.meta.url), {
    workerData: { root, environment: "dev" }, env: { ...process.env, BEIDOU_FLEET_DEV: "1" },
  });
  const done = once(worker, "exit");
  const active = await heartbeat(store).catch(async error => { await worker.terminate(); throw error; });
  worker.postMessage("stop");
  assert.equal((await done)[0], 0);
  assert.equal(active.owner, "web");
  assert.equal(store.loadState()?.stopped, true);
  assert.equal(fs.existsSync(join(root, "private/botfleet/live")), false);
  const stop = coordinate(store, false, error => { throw error; });
  try {
    const other = await heartbeat(store);
    assert.notEqual(active.epoch, other.epoch);
    assert.throws(() => coordinate(store, false, error => { throw error; }), FleetBusy);
    assert.equal(spawnSync("flock", ["-n", "-E", "3", join(store.directory, ".lock"), "true"]).status, 3);
  } finally {
    stop();
  }
  assert.equal(fleetView(root, "dev").service, "stopped");
  assert.equal(spawnSync("flock", ["-n", join(store.directory, ".lock"), "true"]).status, 0);
});

test("独立命令沿用预览、常驻服授权、冲突退出码和正常关闭协议", async t => {
  const root = workspace(t);
  execFileSync("git", ["init", "-q", root]);
  fs.mkdirSync(join(root, "tools"));
  const program = join(root, "tools/botfleet");
  fs.copyFileSync(new URL("../../tools/botfleet", import.meta.url), program);
  fs.cpSync(new URL("../lib/fleet", import.meta.url), join(root, "web/lib/fleet"), { recursive: true });
  fs.writeFileSync(join(root, "web/package.json"), '{"type":"module"}');
  const run = (...args: string[]) => spawnSync(program, args, { encoding: "utf8", timeout: 5000 });
  assert.equal(run("run", "live").status, 2);
  assert.equal(run("run", "other").status, 2);
  for (const command of ["plan", "status"]) assert.deepEqual(JSON.parse(run(command, "dev").stdout).groups, {});
  assert.ok(!fs.existsSync(join(root, "private")));
  const store = new FleetStore(root, "dev");
  fs.mkdirSync(store.directory, { recursive: true });
  const child = spawn(program, ["run", "dev"]);
  const done = once(child, "exit");
  try {
    assert.equal((await heartbeat(store)).owner, "cli");
    assert.equal(run("run", "dev").status, 3);
    assert.equal(JSON.parse(run("status", "dev").stdout).owner, "cli");
  } finally {
    child.kill("SIGTERM");
    assert.deepEqual(await done, [0, null]);
  }
  assert.equal(store.loadState()?.stopped, true);
});

test("损坏的持久记录不可接管，锁释放且不伪造在线状态", t => {
  const root = workspace(t);
  const store = new FleetStore(root, "dev");
  fs.mkdirSync(store.directory, { recursive: true });
  fs.writeFileSync(join(store.directory, "attach-state.json"), "{bad");
  assert.throws(() => coordinate(store, false, error => { throw error; }));
  assert.equal(fleetView(root, "dev").service, "absent");
  fs.writeFileSync(join(store.directory, "service-state.json"), '{"epoch":"e","groups":{"7:42":{"phase":"steady"}}}');
  assert.throws(() => fleetView(root, "dev"));
  const stop = coordinate(store, true, error => { throw error; });
  stop();
  assert.equal(fleetView(root, "dev").service, "stopped");
});
