import assert from "node:assert/strict";
import test from "node:test";
import { createInputReleaseTracker } from "../lib/rfb-input.mjs";

const handshake = Buffer.concat([Buffer.from("RFB 003.008\n", "ascii"), Buffer.from([1, 1])]);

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

test("合并在同一 WebSocket 帧的握手、按键和鼠标仍按 RFB 字节流解析", () => {
  const tracker = createInputReleaseTracker();
  tracker.observe(Buffer.concat([
    handshake,
    standardKey(0xffe1, true),
    Buffer.from([5, 1, 0, 200, 0, 199]),
  ]));
  assert.deepEqual(tracker.releaseFrames(), [
    standardKey(0xffe1, false),
    Buffer.from([5, 0, 0, 200, 0, 199]),
  ]);
});

test("跨多个 WebSocket 帧拆分的 RFB 消息仍能配对释放", () => {
  const tracker = createInputReleaseTracker();
  const keyDown = standardKey(0x61, true);
  tracker.observe(handshake.subarray(0, 5));
  tracker.observe(Buffer.concat([handshake.subarray(5), keyDown.subarray(0, 3)]));
  tracker.observe(keyDown.subarray(3));
  assert.deepEqual(tracker.releaseFrames(), [standardKey(0x61, false), Buffer.from([5, 0, 0, 0, 0, 0])]);
});

test("已释放按键不重复补发但鼠标始终补发最终零掩码", () => {
  const tracker = createInputReleaseTracker();
  tracker.observe(Buffer.concat([
    handshake,
    standardKey(0x61, true),
    standardKey(0x61, false),
    Buffer.from([5, 1, 0, 10, 0, 20]),
    Buffer.from([5, 0, 0, 10, 0, 20]),
  ]));
  assert.deepEqual(tracker.releaseFrames(), [Buffer.from([5, 0, 0, 10, 0, 20])]);
});

test("QEMU 扩展按键按扫描码配对并补发 keyup", () => {
  const tracker = createInputReleaseTracker();
  tracker.observe(Buffer.concat([
    handshake,
    qemuKey(0xffe1, 0x2a, true),
    qemuKey(0xffe2, 0x36, true),
    qemuKey(0xffe1, 0x2a, false),
  ]));
  assert.deepEqual(tracker.releaseFrames(), [qemuKey(0xffe2, 0x36, false), Buffer.from([5, 0, 0, 0, 0, 0])]);
});

test("扩展鼠标帧使用普通零掩码帧安全释放", () => {
  const tracker = createInputReleaseTracker();
  tracker.observe(Buffer.concat([handshake, Buffer.from([5, 0x81, 0x01, 0x02, 0x03, 0x04, 0x01])]));
  assert.deepEqual(tracker.releaseFrames(), [Buffer.from([5, 0, 0x01, 0x02, 0x03, 0x04])]);
});

test("正常消息可跨帧，残缺或未知消息不生成猜测性的释放帧", () => {
  const partial = createInputReleaseTracker();
  partial.observe(Buffer.concat([handshake, standardKey(0x61, true).subarray(0, 3)]));
  assert.equal(partial.releaseFrames(), null);

  const unknown = createInputReleaseTracker();
  unknown.observe(Buffer.concat([handshake, Buffer.from([9, 1, 2, 3])]));
  assert.equal(unknown.releaseFrames(), null);
});

test("握手尚未进入输入阶段时断线无需补发", () => {
  const tracker = createInputReleaseTracker();
  tracker.observe(Buffer.from("RFB 003.008\n", "ascii"));
  assert.deepEqual(tracker.releaseFrames(), []);
});

test("只在完整键鼠消息后通知活动，不传递按键内容；握手、刷新和断线补帧不计入", (t) => {
  const mark = t.mock.fn();
  const tracker = createInputReleaseTracker(mark);
  const key = standardKey(0x61, true);
  tracker.observe(Buffer.concat([handshake, Buffer.from([3, 1, 0, 0, 0, 0, 4, 0, 3, 0]), key.subarray(0, 7)]));
  tracker.renewHeld();
  assert.equal(mark.mock.callCount(), 0);
  tracker.observe(key.subarray(7));
  tracker.observe(Buffer.concat([standardKey(0x61, false), qemuKey(0x62, 0x30, true), qemuKey(0x62, 0x30, false)]));
  tracker.observe(Buffer.from([5, 0, 1, 2, 3, 4]));
  tracker.renewHeld();
  tracker.releaseFrames();
  assert.deepEqual(mark.mock.calls.map(call => call.arguments), [[], [], [], [], []]);
});

test("长按续期覆盖组合键与扩展鼠标，标记位不表示按住，解析失效不再续期", (t) => {
  const mark = t.mock.fn();
  const tracker = createInputReleaseTracker(mark);
  tracker.observe(handshake);
  function checkHeld(frame, held) {
    tracker.observe(frame);
    const before = mark.mock.callCount();
    tracker.renewHeld();
    assert.equal(mark.mock.callCount() - before, held ? 1 : 0);
  }
  checkHeld(standardKey(0x61, true), true);
  checkHeld(qemuKey(0x62, 0x30, true), true);
  checkHeld(standardKey(0x61, false), true);
  checkHeld(Buffer.from([5, 0x80, 0, 0, 0, 0, 1]), true);
  checkHeld(qemuKey(0x62, 0x30, false), true);
  checkHeld(Buffer.from([5, 0x80, 0, 0, 0, 0, 0]), false);
  checkHeld(Buffer.from([5, 1, 0, 0, 0, 0]), true);
  checkHeld(Buffer.from([9]), false);
});
