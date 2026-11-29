import assert from "node:assert/strict";
import test from "node:test";
import { createInputReleaseTracker } from "../lib/rfb-input.mjs";

function standardKey(keysym, down) {
  const frame = Buffer.alloc(8);
  frame[0] = 4;
  frame[1] = down ? 1 : 0;
  frame.writeUInt32BE(keysym, 4);
  return frame;
}

function qemuKey(keysym, scancode, down) {
  const frame = Buffer.alloc(12);
  frame[0] = 255;
  frame.writeUInt16BE(down ? 1 : 0, 2);
  frame.writeUInt32BE(keysym, 4);
  frame.writeUInt32BE(scancode, 8);
  return frame;
}

test("断线补发标准按键与鼠标释放帧", () => {
  const tracker = createInputReleaseTracker();
  tracker.observe(standardKey(0xffe1, true));
  tracker.observe(Buffer.from([5, 1, 0, 200, 0, 199]));
  assert.deepEqual(tracker.releaseFrames(), [
    standardKey(0xffe1, false),
    Buffer.from([5, 0, 0, 200, 0, 199]),
  ]);
});

test("已收到的释放不会在断线时重复补发", () => {
  const tracker = createInputReleaseTracker();
  tracker.observe(standardKey(0x61, true));
  tracker.observe(standardKey(0x61, false));
  tracker.observe(Buffer.from([5, 1, 0, 10, 0, 20]));
  tracker.observe(Buffer.from([5, 0, 0, 10, 0, 20]));
  assert.deepEqual(tracker.releaseFrames(), []);
});

test("QEMU 扩展按键按扫描码配对并补发 keyup", () => {
  const tracker = createInputReleaseTracker();
  tracker.observe(qemuKey(0xffe1, 0x2a, true));
  tracker.observe(qemuKey(0xffe2, 0x36, true));
  tracker.observe(qemuKey(0xffe1, 0x2a, false));
  assert.deepEqual(tracker.releaseFrames(), [qemuKey(0xffe2, 0x36, false)]);
});

test("扩展鼠标帧使用普通零掩码帧安全释放", () => {
  const tracker = createInputReleaseTracker();
  tracker.observe(Buffer.from([5, 0x81, 0x01, 0x02, 0x03, 0x04, 0x01]));
  assert.deepEqual(tracker.releaseFrames(), [Buffer.from([5, 0, 0x01, 0x02, 0x03, 0x04])]);
});

test("未知或畸形帧不影响输入释放状态", () => {
  const tracker = createInputReleaseTracker();
  tracker.observe(Buffer.from([4, 1]));
  tracker.observe(Buffer.from([9, 1, 2, 3]));
  assert.deepEqual(tracker.releaseFrames(), []);
});
