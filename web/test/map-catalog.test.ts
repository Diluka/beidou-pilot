import assert from "node:assert/strict";
import test from "node:test";
import { mapCatalog } from "../lib/map-catalog.ts";
import { filterMaps } from "../lib/map-search.ts";

test("地图目录只投影可选 ID、原名和分册地区，未把链接和门户当作目的地", async () => {
  const maps = await mapCatalog();
  assert.ok(maps.length > 5000);
  assert.equal(new Set(maps.map(map => map.id)).size, maps.length);
  assert.ok(maps.every(map => map.id > 0 && map.id < 999999999 && map.region));
  assert.deepEqual(filterMaps(maps, "通天塔２０"), [{ id: 200080200, name: "通天塔<20层>", region: "天空之城" }]);
  assert.equal(filterMaps(maps, "猴子森林ii")[0].id, 100040103);
  assert.equal(filterMaps(maps, "玩具城")[0].id, 220000000);
  assert.ok(filterMaps(maps, "废弃都市 地铁").some(map => map.id === 103000103));
  assert.equal(filterMaps(maps, "200080200")[0].name, "通天塔<20层>");
  assert.equal(filterMaps(maps, "200080")[0].id, 200080000);
  assert.deepEqual(filterMaps(maps, "蘑菇村村民家").map(map => [map.id, map.region]),
    [[20001, "小蜗牛"], [30001, "蜗牛花园"]]);
  assert.deepEqual(filterMaps(maps, "不存在的地区"), []);
  assert.deepEqual(filterMaps(maps, "  "), []);
});
