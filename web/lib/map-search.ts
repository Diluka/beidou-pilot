export type MapOption = { id: number; name: string; region: string };

// 保留原文展示；“通天塔20”也能找到“通天塔<20层>”，“森林II”能找到“森林Ⅱ”。
function mapTerm(text: string) {
  return text.normalize("NFKC").toLowerCase().replace(/[^\p{L}\p{N}]/gu, "");
}

export function filterMaps(maps: MapOption[], search: string) {
  const terms = search.trim().split(/\s+/).map(mapTerm).filter(Boolean);
  if (!terms.length) return [];
  const matches: { map: MapOption; rank: number }[] = [];
  for (const map of maps) {
    const id = String(map.id);
    const name = mapTerm(map.name);
    const region = mapTerm(map.region);
    if (!terms.every(term => id.includes(term) || name.includes(term) || region.includes(term))) continue;
    const term = terms[0];
    const rank = id === term ? 0 : name === term ? 1 : id.startsWith(term) || name.startsWith(term) ? 2
      : region === term ? 3 : name.includes(term) || id.includes(term) ? 4 : 5;
    matches.push({ map, rank });
  }
  return matches.sort((a, b) => a.rank - b.rank || a.map.id - b.map.id).map(({ map }) => map);
}
