import { readFile } from "node:fs/promises";
import path from "node:path";
import { repositoryRoot } from "./processes.ts";
import type { MapOption } from "./map-search.ts";

export async function mapCatalog(): Promise<MapOption[]> {
  const directory = path.join(repositoryRoot(), ".agents/skills/beidou-game-guide/references");
  const [graph, index] = await Promise.all([
    readFile(path.join(directory, "world-graph.json"), "utf8"),
    readFile(path.join(directory, "world-map.md"), "utf8"),
  ]);
  const data: unknown = JSON.parse(graph);
  if (!data || typeof data !== "object" || !("maps" in data) || !Array.isArray(data.maps)) {
    throw new Error("静态地图目录无效。");
  }
  // 攻略分册的连续编号区间仅用于补充检索地区，不能推导区间内有哪些地图。
  const regions = Array.from(index.matchAll(/^\| \[(.+?)\]\(world-map\/\d+\.md\) .*?\| (\d+)～(\d+) \|$/gm),
    ([, name, first, last]) => ({ name, first: Number(first), last: Number(last) }));
  const options: MapOption[] = [];
  const rows: unknown[] = data.maps;
  for (const map of rows) {
    if (!map || typeof map !== "object" || !("id" in map) || !("name" in map)) continue;
    const { id, name } = map;
    if (typeof id !== "number" || !Number.isInteger(id) || id <= 0 || id >= 999999999 || typeof name !== "string") continue;
    const region = regions.find(({ first, last }) => id >= first && id <= last);
    options.push({ id, name, region: region?.name ?? "" });
  }
  return options;
}
