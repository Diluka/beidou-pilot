import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempDisposableSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { projectMaps, readMaps, replayMaps } from "../lib/hunt-maps/read.ts";
import { renderMaps } from "../lib/hunt-maps/render.ts";

const cli = join(import.meta.dirname, "../../tools/hunt-maps");
const scene = { run_id: "secret-run", request_id: "secret-request", character_id: 8379201,
  map_id: 42, generation: 4, terrain_version: "t1-12abcdef" };
const base = { schema: "beidou-hunt-maps/v1", ts_ms: 100000, scene };
const cells = [1, 2, 3].map(platform => ({
  id: `p${platform}:x-20-80`, platform, x_from: -20, x_to: 80,
  player_context: { other_players: "seen", party_relation: platform === 1 ? "teammate" : "non_teammate", exp_sharing: "unknown" },
  mob_presence: { mean_count: platform === 3 ? null : 2, observed_ms: platform === 3 ? 0 : 12000 },
  bins: [{ from_ms: 0, to_ms: 30000, mean_count: platform === 1 ? 4 : 0, observed_ms: platform === 3 ? 0 : 10000 },
    { from_ms: 30000, to_ms: 32000, mean_count: platform === 1 ? 0 : 4, observed_ms: platform === 3 ? 0 : 2000 }],
  actor_exposure: { dwell_ms: 6000, hp_down_observed: { total: 12, observed_ms: 5000 },
    potions_down_observed: { total: 2, observed_ms: 5000 } },
  exp_yield: { observed_ms: 6000, exp_received: platform === 1 ? 12 : 36, basis: "character_exp_delta",
    by_source: platform === 1 ? { party_shared: 12 } : { unknown: 36 } },
  combat_activity: { scope: "remote", covered_bins: 6, active_bins: platform === 1 ? 5 : 1,
    active_bins_by_relation: platform === 1 ? { teammate: 5 } : { non_teammate: 1 } },
}));
const heat = { ...base, heatmap: { from_ms: 0, to_ms: 32000, last_sample_ms: 32000, bin_ms: 30000, cells } };
const trend = { ...base, trends: { from_ms: 30500, to_ms: 31800, last_sample_ms: 31800, sample_ms: 50, bin_ms: 250,
  nearby_radius: 600, encounter: [], targets: [{ object_id: 101, direction: "receding", closing_speed: -110,
    points: [ { at_ms: 30500, distance: 140, samples: 4 }, { at_ms: 30750, distance: 90, samples: 5 },
      { at_ms: 31000, samples: 0 }, { at_ms: 31500, distance: 180, samples: 4 }, { at_ms: 31750, distance: 220, samples: 2 } ] }] },
  ranking: { at_ms: 31800, attribution: "encounter", pressure: "unknown", yield: "unknown",
    recent: { cell_id: "p2:x-20-80", from_ms: 1500, to_ms: 30500, pressure: "limited", yield: "observed", exp_received: 21 },
    targets: [{ object_id: 101, tier: 2, motion: "receding", reason: "opportunity_with_exp", basis: "recent" }] } };

test("同一格网分层、按观察条件展示；无覆盖不补零，短桶不参与色阶", () => {
  const maps = projectMaps(heat, trend, 100900);
  assert.equal(maps.aligned, true);
  const projected = maps.heat!.heatmap.cells;
  assert.deepEqual(projected.map(c => c.bins.map(b => b.mean_count)), [[4, 0], [0, 4], [null, null]]);
  assert.equal(projected[0].actor_exposure.hp_potions_used, null);
  const html = renderMaps(maps);
  for (const text of ["p1:x-20-80", "p2:x-20-80", "队友 · 共享未知", "非队友 · 共享未知", "36 / 6000 ms",
    "5 / 6 桶", "药食库存下降", "12 / 5000 ms", "#fbe3af", "#e7eaed", "至 32000"]) assert.ok(html.includes(text), text);
});

test("距离只连相邻有效桶，方向和档位来自同拍排序，不推断缺失的场景压力", () => {
  const maps = projectMaps(heat, trend);
  const html = renderMaps(maps);
  assert.equal(html.match(/<line /g)?.length, 2);
  assert.equal(html.match(/<circle /g)?.length, 4);
  assert.match(html, /场景承压：未知/);
  assert.match(html, /同格近期背景 p2:x-20-80/);
  assert.match(html, /远离中，场景有实收经验/);
  assert.equal(projectMaps(null, { ...trend, ranking: { ...trend.ranking, at_ms: 31400 } }).trend!.ranking, null);
});

test("按发布时刻分图过期；重进同图、换角色、换地形、换请求均不能拼接", () => {
  const maps = projectMaps(heat, trend, 102000);
  assert.equal(maps.heat?.status, "recent");
  assert.equal(maps.trend?.status, "history");
  assert.equal(projectMaps(heat, null, 110000).heat?.status, "history");
  assert.equal(projectMaps(null, trend, 99999).trend?.status, "history");
  for (const change of [{ run_id: "other" }, { request_id: "other" }, { generation: 5 }, { character_id: 1 },
    { terrain_version: "t1-00000000" }, { map_id: 43 }]) {
    const result = projectMaps(heat, { ...trend, scene: { ...scene, ...change } }, 100500);
    assert.equal(result.aligned, false);
    assert.equal(result.trend?.status, "history");
    assert.match(renderMaps(result), /禁止跨图归因/);
  }
});

test("从工作台采集两份快照，导出后回放仅标历史；目录与文件链接均拒绝", async t => {
  const tmp = mkdtempDisposableSync(join(tmpdir(), "hunt-maps-"));
  t.after(() => tmp.remove());
  const root = tmp.path, dev = join(root, "private/workbenches/dev"), bot = join(dev, "local/bot");
  mkdirSync(bot, { recursive: true });
  assert.equal((await readMaps(root, "dev", "local")).aligned, null);
  writeFileSync(join(bot, "hunt-heat.json"), JSON.stringify(heat));
  writeFileSync(join(bot, "hunt-trends.json"), JSON.stringify(trend));
  const maps = await readMaps(root, "dev", "local", 100500);
  assert.equal(maps.trend?.status, "recent");
  const file = join(root, "replay.json");
  writeFileSync(file, JSON.stringify(maps));
  const replay = await replayMaps(file);
  assert.equal(replay.heat?.status, "history");
  assert.deepEqual(replay.heat?.heatmap, maps.heat?.heatmap);
  assert.deepEqual(replay.trend?.trends, maps.trend?.trends);
  assert.deepEqual(replay.trend?.ranking, maps.trend?.ranking);
  const live = join(root, "private/workbenches/live/local");
  mkdirSync(join(live, "bot"), { recursive: true });
  writeFileSync(join(live, "bot/hunt-heat.json"), JSON.stringify({ ...heat, scene: { ...scene, map_id: 99 } }));
  const otherEnvironment = await readMaps(root, "live", "local");
  assert.equal(otherEnvironment.heat?.scene.map_id, 99);
  assert.equal(otherEnvironment.trend, null);
  assert.equal((await readMaps(root, "dev", "local")).heat?.scene.map_id, 42);
  symlinkSync(live, join(dev, "alias"));
  await assert.rejects(readMaps(root, "dev", "alias"));
  const other = join(dev, "other/bot");
  mkdirSync(other, { recursive: true });
  symlinkSync(join(bot, "hunt-heat.json"), join(other, "hunt-heat.json"));
  await assert.rejects(readMaps(root, "dev", "other"));
  await assert.rejects(readMaps(root, "dev", "../local"));
  await assert.rejects(readMaps(root, "other", "local"));
});

test("CLI 同源合成回放与脱敏：无脚本、路径或任意输入透传", t => {
  const tmp = mkdtempDisposableSync(join(tmpdir(), "hunt-maps-"));
  t.after(() => tmp.remove());
  const file = join(tmp.path, "secret-example.json");
  writeFileSync(file, JSON.stringify({ ...heat, ...trend, extra: "<script>secret</script>" }));
  const json = execFileSync(cli, ["--replay", file], { encoding: "utf8" });
  assert.equal(JSON.parse(json).aligned, true);
  const html = execFileSync(cli, ["--replay", file, "--html"], { encoding: "utf8" });
  assert.equal(html, renderMaps(JSON.parse(json)) + "\n");
  assert.doesNotMatch(json + html, /<script|secret|8379201|request_id|run_id|character_id/);
  writeFileSync(file, "secret invalid");
  const failed = spawnSync(cli, ["--replay", file], { encoding: "utf8" });
  assert.equal(failed.status, 1);
  assert.doesNotMatch(failed.stderr + failed.stdout, /secret/);
  assert.throws(() => projectMaps(heat, { ...trend, ranking: { ...trend.ranking, pressure: "<script>" } }));
  assert.throws(() => projectMaps({ ...heat, heatmap: { ...heat.heatmap, cells: [{ ...cells[0], id: "<script>" }] } }, null));
});
