import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import test from "node:test";
import { CoopStore, StoreError } from "../lib/coop/store.ts";

class RedisStub extends EventEmitter {
  isOpen = false;
  full = false;
  values = new Map<string, string>();
  writes: { key: string; ttl: number }[] = [];

  async connect() { this.isOpen = true; }
  destroy() { this.isOpen = false; }
  async info() { return `used_memory:${this.full ? 120 : 10}\r\nmaxmemory:100\r\n`; }
  async get(key: string) { return this.values.get(key) ?? null; }
  async set(key: string, value: string, options: { PX: number }) {
    if (this.full) throw new Error("OOM command not allowed when used memory > 'maxmemory'.");
    this.writes.push({ key, ttl: options.PX });
    this.values.set(key, value);
  }
  async eval(script: string, options: { keys: string[]; arguments: string[] }) {
    return { script, ...options };
  }
}

test("同名工作台的读写与脚本 KEYS 按环境隔离，不改变 ARGV 和 TTL", async () => {
  const client = new RedisStub();
  const store = new CoopStore(() => client);
  await Promise.all([
    store.set("dev", "bots:a:state", "one", 3000),
    store.set("live", "bots:a:state", "two", 2000),
  ]);
  assert.deepEqual(client.writes, [
    { key: "bd:v1:dev:bots:a:state", ttl: 3000 },
    { key: "bd:v1:live:bots:a:state", ttl: 2000 },
  ]);
  assert.equal(await store.get("dev", "bots:a:state"), "one");
  assert.equal(await store.get("live", "bots:a:state"), "two");
  assert.deepEqual(await store.eval("dev", "return ARGV[1]", ["a", "b"], ["live:a"]), {
    script: "return ARGV[1]", keys: ["bd:v1:dev:a", "bd:v1:dev:b"], arguments: ["live:a"],
  });
  store.close();
  assert.equal(client.isOpen, false);
});

test("冷启动握手超时拒写，恢复后不补发已过时的分配", async () => {
  const stalled = new RedisStub();
  const recovered = new RedisStub();
  let resume!: () => void;
  stalled.connect = () => {
    stalled.isOpen = true;
    return new Promise<void>((resolve) => { resume = resolve; });
  };
  let first = true;
  const store = new CoopStore(() => first ? stalled : recovered, 15);
  assert.equal(store.health(), "offline");
  await assert.rejects(store.set("dev", "assignments:a", "old", 8000), { reason: "offline" });
  assert.equal(stalled.isOpen, false);
  first = false;
  assert.equal(await store.probe(), "ready");
  resume();
  assert.equal(await store.get("dev", "assignments:a"), null);
  assert.equal(stalled.writes.length, 0);
  assert.equal(store.health(), "ready");
});

test("停机与回复超时不能伪装成空库；新连接不受旧连接报错影响", async () => {
  const old = new RedisStub();
  let client = old;
  const store = new CoopStore(() => client, 15);
  await store.set("dev", "assignments:a", "active", 8000);
  old.emit("error", new Error("disconnected"));
  assert.equal(store.health(), "offline");
  client = new RedisStub();
  client.get = () => new Promise(() => {});
  await assert.rejects(store.get("dev", "assignments:a"), { reason: "offline" });
  assert.equal(client.isOpen, false);
  client = new RedisStub();
  assert.equal(await store.get("dev", "assignments:a"), null);
  old.emit("error", new Error("late event"));
  assert.equal(store.health(), "ready");
});

test("写满拒写，读取成功不掩盖容量故障，释放后可恢复", async () => {
  const client = new RedisStub();
  const store = new CoopStore(() => client);
  await store.set("dev", "assignments:a", "keep", 8000);
  client.full = true;
  await assert.rejects(store.set("dev", "telemetry:a", "sample", 1000), { reason: "full" });
  assert.equal(await store.get("dev", "assignments:a"), "keep");
  assert.equal(store.health(), "full");
  assert.equal(await store.probe(), "full");
  client.full = false;
  assert.equal(await store.probe(), "ready");
  assert.equal(await store.get("dev", "telemetry:a"), null);
});

test("后台探测失败可降级，拒绝向调用层暴露底层连接细节", async () => {
  const client = new RedisStub();
  client.connect = async () => { throw new Error("private connection details"); };
  const store = new CoopStore(() => client);
  assert.equal(await store.probe(), "offline");
  await assert.rejects(store.get("dev", "bots:a:state"), (error) =>
    error instanceof StoreError && error.message === "Redis offline");
});
