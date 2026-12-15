import type { Maps } from "./read.ts";

type Heat = NonNullable<Maps["heat"]>;
type Trend = NonNullable<Maps["trend"]>;
type Cell = Heat["heatmap"]["cells"][number];
type Value = number | null | undefined;

const direction = { approaching: "逼近", receding: "远离", stationary: "基本停留", unknown: "趋势不明" };
const reason = {
  closing_under_pressure: "承压时逼近", closing_in_crowd: "周围怪多且在逼近", opportunity_with_exp: "远离中，场景有实收经验",
  opportunity: "可能错过机会", closing: "正在逼近", stationary: "基本停留", unknown: "证据不足",
};
const fmt = (v: Value) => v == null ? "—" : String(v);
const rate = (amount: Value, ms: Value) => amount == null || !ms ? null : amount * 1000 / ms;
const fraction = (v: Value) => v == null ? "—" : Number(v.toPrecision(5));

function caption(part: Heat | Trend) {
  const { scene, ts_ms, status } = part;
  const info = "heatmap" in part ? part.heatmap : part.trends;
  return `<p><b>${status === "recent" ? "读取时近期发布" : "仅供历史复盘"}</b> · 地图 ${scene.map_id} / 第 ${scene.generation} 代 · 地形 ${scene.terrain_version}
    · 场景 ${scene.id}<br>发布 ${fmt(ts_ms)}（Unix 毫秒） · 窗口 ${info.from_ms}–${info.to_ms} ms · 最后采样 ${info.last_sample_ms} ms · 桶宽 ${info.bin_ms} ms</p>`;
}

function table(labels: string[], rows: string[]) {
  return `<div class="scroll"><table><thead><tr>${labels.map(label => `<th>${label}</th>`).join("")}</tr></thead>
    <tbody>${rows.join("")}</tbody></table></div>`;
}

function shade(value: Value, max: number, low: boolean) {
  if (value == null) return "#e7eaed";
  if (low) return "#fbe3af";
  return `hsl(174 53% ${96 - (max > 0 ? value / max : 0) * 38}%)`;
}

function context(ctx: Cell["player_context"]) {
  const players = { none: "未见他人", seen: "见到他人", incomplete: "观察不完整" };
  const party = { teammate: "队友", non_teammate: "非队友", mixed: "混合", unknown: "关系未知" };
  const sharing = { unknown: "共享未知", shared: "共享", confirmed: "确认共享", none: "未共享" };
  const status = { joined: "已入队", none: "未入队", unknown: "队伍状态未知" };
  return `${players[ctx.other_players]} · ${party[ctx.party_relation]} · ${sharing[ctx.exp_sharing]}${ctx.party_status ? ` · ${status[ctx.party_status]}` : ""}`;
}

function heatLayers(c: Cell) {
  const { mob_presence: mob, actor_exposure: actor, exp_yield: exp, combat_activity: combat } = c;
  const combatRate = combat?.covered_bins && combat.active_bins != null ? combat.active_bins / combat.covered_bins : null;
  return [
    { label: "怪物均数", value: mob.mean_count, coverage: mob.observed_ms, last: mob.last_sample_ms },
    { label: "实收经验 / 秒", value: rate(exp?.exp_received, exp?.observed_ms), coverage: exp?.observed_ms,
      total: exp?.exp_received, last: exp?.last_sample_ms },
    { label: "交战桶占比", value: combatRate, coverage: combat?.covered_bins, total: combat?.active_bins,
      last: combat?.last_sample_ms, bins: true },
    ...([ ["HP 下降 / 秒", actor.hp_down_observed], ["确认承伤 / 秒", actor.damage_taken],
      ["药食库存下降 / 秒", actor.potions_down_observed], ["确认药耗 / 秒", actor.hp_potions_used] ] as const).map(([label, layer]) => ({ label,
      value: rate(layer?.total, layer?.observed_ms), coverage: layer?.observed_ms, total: layer?.total,
      last: layer?.last_sample_ms, bins: false })),
  ];
}

function spatial(cells: Cell[]) {
  const starts = [...new Set(cells.flatMap(c => c.bins.map(b => b.from_ms)))].sort((a, b) => a - b);
  const rows = cells.map(c => ({ c, layers: heatLayers(c) }));
  const labels = rows[0].layers.map(layer => layer.label);
  const max = labels.map((_, i) => Math.max(0, ...rows.map(r => {
    const layer = r.layers[i];
    return (layer.coverage ?? 0) >= (layer.bins ? 5 : 5000) ? layer.value ?? 0 : 0;
  })));
  const platforms = [...new Set(cells.map(c => c.platform))];
  const left = Math.min(...cells.map(c => c.x_from)), right = Math.max(...cells.map(c => c.x_to));
  const scale = 820 / (right - left);
  const figures = labels.map((label, i) => {
    const height = platforms.length * 24 + 30;
    const grid = platforms.map((p, n) => `<text x="5" y="${n * 24 + 17}">P${p}</text>`);
    const blocks = rows.map(({ c, layers }) => {
      const layer = layers[i];
      const fill = shade(layer.value, max[i], (layer.coverage ?? 0) < (layer.bins ? 5 : 5000));
      return `<rect x="${60 + (c.x_from - left) * scale}" y="${platforms.indexOf(c.platform) * 24}" width="${(c.x_to - c.x_from) * scale}" height="22" fill="${fill}" stroke="white"><title>${c.id} · ${fraction(layer.value)} · 有效 ${fmt(layer.coverage)} ${layer.bins ? "桶" : "ms"}</title></rect>`;
    });
    return `<figure><figcaption>${label} · 充分样本色阶 0–${fraction(max[i])}</figcaption>
      <svg role="img" aria-label="${label}" viewBox="0 0 900 ${height}">${grid.join("")}${blocks.join("")}
      <text x="60" y="${height - 8}">X ${left}</text><text x="880" text-anchor="end" y="${height - 8}">${right}</text></svg></figure>`;
  });
  const details = table(["平台与区间", "驻留 ms", ...labels, "经验来源<br>本人 / 共享 / 未知", "交战桶<br>本人 / 队友 / 非队友 / 未知"],
    rows.map(({ c, layers }) => {
      const src = c.exp_yield?.by_source, rel = c.combat_activity?.active_bins_by_relation;
      return `<tr><th>${c.id}</th><td>${fmt(c.actor_exposure.dwell_ms)}</td>${layers.map((layer, i) => {
        const low = (layer.coverage ?? 0) < (layer.bins ? 5 : 5000);
        return `<td style="background:${shade(layer.value, max[i], low)}">${fraction(layer.value)}${low && layer.value != null ? " 证据不足" : ""}
          <small>${"total" in layer ? `${fmt(layer.total)} / ` : ""}${fmt(layer.coverage)} ${layer.bins ? "桶" : "ms"} · 末 ${fmt(layer.last)}</small></td>`;
      }).join("")}<td>${[src?.own_combat, src?.party_shared, src?.unknown].map(fmt).join(" / ")}</td>
        <td>${[rel?.self, rel?.teammate, rel?.non_teammate, rel?.unknown].map(fmt).join(" / ")}</td></tr>`;
    }));
  const peak = cells.reduce((v, c) => Math.max(v, ...c.bins.map(b => b.observed_ms >= 5000 ? b.mean_count ?? 0 : 0)), 0);
  const bins = table(["桶起点 ms →", ...starts.map(String)], cells.map(c => `<tr><th>${c.id}</th>${starts.map(start => {
    const b = c.bins.find(b => b.from_ms === start);
    return `<td style="background:${shade(b?.mean_count, peak, (b?.observed_ms ?? 0) < 5000)}">${fmt(b?.mean_count)}
      <small>${fmt(b?.observed_ms)} ms · 至 ${fmt(b?.to_ms)}</small></td>`;
  }).join("")}</tr>`));
  return `<h3>${context(cells[0].player_context)}</h3><div class="grid">${figures.join("")}</div>${details}<h4>热点迁移 · 怪物均数与有效毫秒</h4>${bins}`;
}

function heatView(heat: Heat) {
  const groups = new Map<string, Cell[]>();
  for (const c of heat.heatmap.cells) {
    const key = context(c.player_context);
    if (!groups.has(key)) groups.set(key, []);
    groups.get(key)!.push(c);
  }
  return `${caption(heat)}${heat.heatmap.truncated ? "<b>发布时已截断，部分在场条件未收录。</b>" : ""}<p>横轴为 X 左闭右开区间，纵轴为平台编号（不代表海拔）。灰色或 — 表示未覆盖或未知；白色为空间格之外。
    黄色为证据不足（不足 5 秒或 5 个交战桶），不参与色阶；绿色越深值越大，仅在同一条件、同一图层内比较。</p>
    <p>表内小字为总量（如有）/ 有效分母及最后采样毫秒。HP 下降仅为代理量；经验按领取站位统计，不归给单怪。交战关系桶可重叠，不相加。
    ${heat.heatmap.cells.some(c => c.combat_activity?.scope === "remote") ? "远端交战只统计其他玩家的实际出手。" : ""}</p>
    ${[...groups.values()].map(group => spatial(group.sort((a, b) => a.platform - b.platform || a.x_from - b.x_from))).join("") || "暂无空间格。"}`;
}

function line(times: number[], values: Value[], width: number) {
  const valid = values.filter((v): v is number => v != null);
  if (!valid.length) return "—";
  const low = Math.min(...valid), high = Math.max(...valid);
  const points = values.map((v, i) => v == null ? null : {
    x: 6 + (times[i] - times[0]) / (times.at(-1)! - times[0] || 1) * 148,
    y: high === low ? 18 : 31 - (v - low) / (high - low) * 26,
  });
  return `<svg width="160" height="36" aria-hidden="true">${points.map((p, i) => {
    if (!p) return "";
    const prev = points[i - 1];
    const segment = prev && times[i] - times[i - 1] === width
      ? `<line x1="${prev.x}" y1="${prev.y}" x2="${p.x}" y2="${p.y}" stroke="#007c76" stroke-width="2"/>` : "";
    return `${segment}<circle cx="${p.x}" cy="${p.y}" r="3" fill="#006862"/>`;
  }).join("")}</svg>`;
}

function trendView(trend: Trend) {
  const { trends: t, ranking: r } = trend;
  const times = [...new Set([...t.encounter, ...t.targets.flatMap(target => target.points)].map(p => p.at_ms))].sort((a, b) => a - b);
  function series<T extends { at_ms: number; samples: number }>(points: T[], metrics: [string, (p: T) => Value][],
    position: (p: T) => string) {
    const slots = times.map(at => points.find(p => p.at_ms === at));
    const output = metrics.map(([name, metric]) => {
      const values = slots.map(p => p?.samples ? metric(p) : null);
      return `<tr><th>${name}</th><td>${line(times, values, t.bin_ms)}</td>${values.map(v => `<td>${fmt(v)}</td>`).join("")}</tr>`;
    });
    output.push(`<tr><th>格 · 位置 (X, Y)</th><td></td>${slots.map(p => `<td>${p?.samples ? position(p) : "—"}</td>`).join("")}</tr>`,
      `<tr><th>样本数</th><td></td>${slots.map(p => `<td>${fmt(p?.samples)}</td>`).join("")}</tr>`);
    return output;
  }
  const rows = series(t.encounter, [["周围怪物均数", p => p.nearby_count], ["HP 下降", p => p.hp_down_observed],
    ["HP 恢复", p => p.hp_up_observed], ["药耗", p => p.hp_potions_used], ["实收经验", p => p.exp_received],
    ["远端出手次数", p => p.remote_attacks], ["远端有效毫秒", p => p.remote_observed_ms], ["有效毫秒", p => p.observed_ms],
    ["HP 有效毫秒", p => p.hp_observed_ms], ["经验有效毫秒", p => p.exp_observed_ms]],
  p => `${p.actor_cell_id ?? "—"}<small>${fmt(p.actor_x)}, ${fmt(p.actor_y)}</small>`);
  for (const target of t.targets) {
    rows.push(`<tr><th colspan="${times.length + 2}">对象 ${target.object_id} · ${direction[target.direction]} · 接近速度 ${fmt(target.closing_speed)} / 秒</th></tr>`,
      ...series(target.points, [["相对距离", p => p.distance], ["相对 X", p => p.relative_dx], ["相对 Y", p => p.relative_dy]],
        p => `${p.cell_id ?? "—"}<small>${fmt(p.x)}, ${fmt(p.y)}</small>`));
  }
  const pressure = { high: "高", limited: "有限", unknown: "未知" };
  const gain = { observed: "有实收", none_observed: "未见增量", unknown: "未知" };
  const basis = { live: "交战短窗", recent: "同格近期背景" };
  const prior = r?.recent;
  return `${caption(trend)}${t.player_context ? `<p>${context(t.player_context)}</p>` : ""}<p>目标取样间隔 ${t.sample_ms} ms · 周围半径 ${t.nearby_radius}。位置、距离和怪数为桶内均值；相对位移也可能源于自己移动。
    每行独立纵轴，缺样断线，不推断仇恨。承压、药耗与经验仅属于场景。${t.exp_source === "unknown" ? "经验来自总量变化，来源未知。" : ""}</p>
    ${times.length ? table(["场景 / 对象", "变化", ...times.map(ms => `${ms} ms`)], rows) : "暂无时间桶。"}
    <h3>采样时的候选顺序</h3>${r ? `<p>${r.at_ms} ms · 场景承压：${pressure[r.pressure]} · 经验：${gain[r.yield]}。档位越大越优先，同档可交换，顺序不代表出手指令。</p>
    <p>HP 上限 ${fmt(t.max_hp)} · 下降 ${fmt(r.hp_down_observed)} / 恢复 ${fmt(r.hp_up_observed)}（${fmt(r.loss_bins)} 个下降桶，覆盖 ${fmt(r.hp_observed_ms)} ms） · 实收经验 ${fmt(r.exp_received)}（覆盖 ${fmt(r.exp_observed_ms)} ms） · 药耗未知</p>
    ${prior ? `<p>同格近期背景 ${prior.cell_id} · ${prior.from_ms}–${prior.to_ms} ms · 承压：${pressure[prior.pressure]} · HP 下降 ${fmt(prior.hp_down_observed)} / 恢复 ${fmt(prior.hp_up_observed)}（${fmt(prior.loss_bins)} 个下降桶，覆盖 ${fmt(prior.hp_observed_ms)} ms） · 经验：${gain[prior.yield]} ${fmt(prior.exp_received)}（覆盖 ${fmt(prior.exp_observed_ms)} ms）</p>` : ""}
    ${table(["对象", "档位", "运动", "证据窗口", "理由"], r.targets.map(v => `<tr><td>${v.object_id}</td><td>${v.tier}</td><td>${direction[v.motion]}</td><td>${v.basis ? basis[v.basis] : "—"}</td><td>${reason[v.reason]}</td></tr>`))}` : "暂无与最后采样对齐的排序。"}`;
}

export function renderMaps(maps: Maps) {
  const alignment = maps.aligned === null ? "图不齐，无法对齐" : maps.aligned ? "同一场景，按各自窗口复核" : "场景身份不同，禁止跨图归因";
  return `<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
<title>狩猎复盘 · 空间与交战</title><style>
body{font:15px/1.65 system-ui,sans-serif;color:#193149;background:#f1f5f6;margin:3vw}main{max-width:1440px;margin:auto}
h1,h2,h3{line-height:1.25}h3{margin-top:2em}section{background:white;border-radius:16px;padding:2vw;margin-top:24px}
p{color:#445769;overflow-wrap:anywhere}b{color:#006862}.scroll{overflow:auto}table{border-collapse:collapse;white-space:nowrap;width:100%;font-variant-numeric:tabular-nums}
th,td{padding:8px 12px;text-align:right;border-bottom:1px solid #d9e2e5}th{background:#edf3f6;text-align:left}th:first-child{position:sticky;left:0}
small{display:block;color:#394d59}figure{margin:0;min-width:0}figure svg{width:100%;font-size:16px}figcaption{font-weight:600}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,440px),1fr));gap:18px;margin:22px 0}
</style><main><h1>狩猎复盘</h1><p>${maps.source === "replay" ? "离线回放 · 仅供历史复盘" : `静态快照 · 读取于 ${maps.read_ms}（Unix 毫秒），不代表仍在运行`} · ${alignment}</p>
<section><h2>01　空间热力</h2>${maps.heat ? heatView(maps.heat) : "未找到热力快照。"}</section>
<section><h2>02　交战趋势</h2>${maps.trend ? trendView(maps.trend) : "未找到趋势快照。"}</section></main></html>`;
}
