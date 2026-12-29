import assert from "node:assert/strict";
import fs from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { createRemoteActivity } from "../lib/remote-activity.mjs";
import { createInputReleaseTracker } from "../lib/rfb-input.mjs";

function fixture(t) {
  const root = fs.mkdtempSync(join(tmpdir(), "web-remote-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  t.mock.timers.enable({ apis: ["Date"], now: 1_800_000_000_000 });
  const roles = join(root, "private/workbenches/dev");
  const bot = join(roles, "hero/bot");
  fs.mkdirSync(bot, { recursive: true });
  return { root, roles, bot, file: join(bot, "remote-input"), mark: createRemoteActivity(root) };
}

test("主窗和弹窗按工作台共享秒级限频，旁观或关窗不清除其他连接的长按", (t) => {
  const { file, roles, mark } = fixture(t);
  const connect = () => {
    const tracker = createInputReleaseTracker(() => mark("dev/hero"));
    tracker.observe(Buffer.from("RFB 003.008\n\x01\x01"));
    return tracker;
  };
  const viewer = connect();
  const main = connect();
  const popup = connect();
  viewer.observe(Buffer.from([3, 1, 0, 0, 0, 0, 4, 0, 3, 0]));
  viewer.renewHeld();
  assert.equal(fs.existsSync(file), false);
  main.observe(Buffer.from([4, 1, 0, 0, 0, 0, 0, 97]));
  const stamp = () => fs.readFileSync(file, "utf8");
  assert.equal(stamp(), "1800000000\n");
  const first = fs.statSync(file);
  for (let i = 0; i < 101; i++) popup.observe(Buffer.from([5, 1, 0, i, 0, 0]));
  assert.equal(fs.statSync(file).ino, first.ino);
  fs.mkdirSync(join(roles, "other/bot"), { recursive: true });
  mark("dev/other");
  assert.equal(fs.readFileSync(join(roles, "other/bot/remote-input"), "utf8"), stamp());
  main.releaseFrames();
  for (let i = 1; i <= 4; i++) {
    t.mock.timers.tick(5000);
    popup.renewHeld();
    assert.equal(stamp(), `${1800000000 + i * 5}\n`);
  }
  t.mock.timers.tick(1000);
  popup.observe(Buffer.from([5, 0, 0, 100, 0, 0]));
  t.mock.timers.tick(20000);
  popup.renewHeld();
  viewer.renewHeld();
  viewer.releaseFrames();
  assert.equal(stamp(), "1800000021\n");
});

test("不创建缺失的邮箱，不跟随工作台、邮箱和时间戳链接，失败不影响下一次记录", (t) => {
  const { root, roles, bot, file, mark } = fixture(t);
  const warn = t.mock.method(console, "warn", () => {});
  fs.mkdirSync(join(roles, "empty"));
  mark("dev/empty");
  assert.deepEqual(fs.readdirSync(join(roles, "empty")), []);
  assert.equal(warn.mock.callCount(), 0);
  const outside = join(root, "outside");
  fs.mkdirSync(join(outside, "bot"), { recursive: true });
  fs.symlinkSync(outside, join(roles, "linked"));
  fs.symlinkSync(join(outside, "bot"), join(roles, "empty/bot"));
  mark("dev/linked");
  t.mock.timers.tick(1000);
  mark("dev/empty");
  assert.deepEqual(fs.readdirSync(join(outside, "bot")), []);
  const target = join(outside, "sentinel");
  fs.writeFileSync(target, "unchanged");
  fs.symlinkSync(target, file);
  mark("dev/hero");
  assert.equal(fs.readFileSync(target, "utf8"), "unchanged");
  assert.ok(fs.lstatSync(file).isSymbolicLink());
  assert.equal(warn.mock.callCount(), 3);
  fs.unlinkSync(file);
  t.mock.timers.tick(1000);
  mark("dev/hero");
  assert.deepEqual(fs.readdirSync(bot), ["remote-input"]);
  assert.equal(fs.readFileSync(file, "utf8"), "1800000002\n");
});
