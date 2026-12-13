import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
import { readHuntAnalysis } from "../lib/hunt-log.ts";

const start = 1_800_000_000_000;
const session = "b".repeat(32);
function row(seq: number, extra: Record<string, unknown> = {}) {
  return JSON.stringify({ schema: 1, run: `${session}:1`, seq, ts_ms: start + seq * 1000, elapsed_ms: (seq - 1) * 1000,
    character_id: 42, map_id: 10, scene_generation: 7, phase: "fight", mode: "solo", level: 33,
    x: 10, y: 20, platform: 1, exp: 100 + seq, combat_task: `${session}:${session}:t1`, attacks: seq, ...extra }) + "\n";
}

function fixture(t: TestContext) {
  const root = mkdtempSync(join(tmpdir(), "hunt-reader-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const bot = join(root, "private/workbenches/dev/test/bot");
  mkdirSync(bot, { recursive: true });
  return { root, bot, read: (now = start + 4500) => readHuntAnalysis(root, "dev", "test", now) };
}

test("无工作台样本时不创建目录，跨分区和路径链接不读取", async t => {
  const { root, bot, read } = fixture(t);
  assert.deepEqual(await read(), { role: "dev/test", validForMs: 0, skipped: 0, truncated: false, runs: [] });
  writeFileSync(join(bot, "hunt.jsonl"), row(1));
  assert.deepEqual((await readHuntAnalysis(root, "live", "test")).runs, []);
  assert.equal(existsSync(join(root, "private/workbenches/live")), false);
  await assert.rejects(readHuntAnalysis(root, "else", "test"));
  await assert.rejects(readHuntAnalysis(root, "dev", "../live/test"));
  symlinkSync(join(root, "private/workbenches/dev/test"), join(root, "private/workbenches/dev/link"), "dir");
  await assert.rejects(readHuntAnalysis(root, "dev", "link"));
  symlinkSync(join(bot, "hunt.jsonl"), join(bot, "hunt.1.jsonl"));
  await assert.rejects(read());
});

test("跨文件拼接同一轮，不依赖协调器或在线工作台；私有会话号不进响应", async t => {
  const { bot, read } = fixture(t);
  writeFileSync(join(bot, "hunt.1.jsonl"), row(1, { platforms: [[1, -10, 100, 20, 2]], mobs: [] }) + row(2));
  writeFileSync(join(bot, "hunt.jsonl"), row(3, { mobs: [[1, 100100, 2]], request_id: "local-private-value", skill: 0 }) + row(4));
  const result = await read();
  assert.equal(result.skipped, 0);
  assert.equal(result.validForMs, 4500);
  assert.doesNotMatch(JSON.stringify(result), /bbbbbbbb|combat_task|request_id|local-private-value|private\//);
  assert.equal(result.runs.length, 1);
  const [report] = result.runs;
  assert.equal(report.status, "recent");
  assert.equal(report.samples, 4);
  assert.equal(report.partial, false);
  assert.equal(report.exp.value, 3);
  assert.equal(report.attacks.value, 3);
  assert.deepEqual(report.skills, [0]);
  assert.equal(report.platforms[0].dwellMs, 3000);
  assert.equal(report.platforms[0].avgVisible, 1);
  assert.equal(report.platforms[0].spawns, 2);
  const expired = await read(start + 9001);
  assert.equal(expired.runs[0].id, report.id);
  assert.equal(expired.runs[0].status, "stale");
  assert.equal(expired.validForMs, 0);
});

test("截断、损坏和异常字段不补收益，完整结束标记不计为观察", async t => {
  const { bot, read } = fixture(t);
  const malformed = ["\n", "{bad\n", row(4, { phase: "other" }), row(5, { mode: "__proto__" }), row(6, { exp: null }),
    row(7, { platforms: [[1, 2, -5, 1, 2]] }), row(8, { mobs: [[1, 5, 513]] })];
  writeFileSync(join(bot, "hunt.jsonl"), row(3) + malformed.join("") + row(9) + row(10) +
    row(11, { end_reason: "executor_missing" }) + row(12).trimEnd());
  const result = await read(start + 12000);
  assert.equal(result.skipped, malformed.length + 1);
  assert.equal(result.truncated, true);
  assert.equal(result.validForMs, 0);
  const [report] = result.runs;
  assert.equal(report.status, "ended");
  assert.equal(report.endReason, "executor_missing");
  assert.equal(report.samples, 3);
  assert.equal(report.exp.value, 1);
  assert.equal(report.gaps, 1);
  assert.equal(report.partial, true);
});

test("同名工作台换人、切图、换代或重启都单独成轮，只有最新未终止轮可标记近期", async t => {
  const { bot, read } = fixture(t);
  const cases = [{}, { character_id: 43 }, { map_id: 11 }, { scene_generation: 8 }, { run: "c".repeat(32) + ":1" }];
  writeFileSync(join(bot, "hunt.jsonl"), cases.map(fields => row(1, fields) + row(2, fields)).join(""));
  const result = await read();
  assert.equal(result.runs.length, 5);
  assert.equal(new Set(result.runs.map(r => r.id)).size, 5);
  assert.equal(result.runs[0].status, "recent");
  assert.ok(result.runs.slice(1).every(r => r.status === "stale"));
  assert.ok(result.runs.every(r => r.exp.value === 1));
});

test("仅返回最近十二轮，保留执行顺序而非墙钟顺序，拒绝超大文件", async t => {
  const { bot, read } = fixture(t);
  const file = join(bot, "hunt.jsonl");
  writeFileSync(file, Array.from({ length: 20 }, (_, i) => row(1, {
    run: `${session}:${i + 1}`, ts_ms: start - i * 1000, map_id: i,
  })).join(""));
  const result = await read();
  assert.equal(result.truncated, true);
  assert.equal(result.runs.length, 12);
  assert.equal(result.runs[0].mapId, 19);
  assert.equal(result.runs.at(-1)?.mapId, 8);
  writeFileSync(file, " ".repeat(2 * 1024 * 1024 + 1));
  await assert.rejects(read(), /采样文件/);
});
