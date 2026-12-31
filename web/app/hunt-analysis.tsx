"use client";

import { useEffect, useState } from "react";
import { jobNames } from "@/lib/management";
import type { HuntReport } from "@/lib/hunt-analysis";
import type { CombatReport, HuntTeamView, PartySummary } from "@/lib/hunt-team";
import type { WorkbenchEnvironment } from "@/lib/workbench-selection";

const phases = { fight: "战斗", travel: "移动", wait: "等待", paused: "暂停", unknown: "未知" };
const modes = { solo: "单人", party: "组队", coordinated: "分区", unknown: "未知" };
const status = { recent: "近期有样本", stale: "样本已过期", ended: "已结束" };
const endings = new Map(Object.entries({
  executor_missing: "执行体心跳超时", restock: "转去补给", pet_care: "转去照料宠物", hp_floor: "生命值触及安全下限",
  advance_handoff: "转去转职", maintenance: "维护交接",
  reward_handoff: "转去领奖", character_dead: "角色死亡", cancelled: "已取消", goal_cancelled: "目标取消",
  superseded: "切换到新指令", map_changed: "地图变化", character_changed: "角色变化", session_changed: "会话变化",
  handler_error: "狩猎指挥异常", failed: "任务失败", shutdown: "机器人停止",
}));
const clock = new Intl.DateTimeFormat("zh-CN", {
  month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", second: "2-digit", hour12: false,
});

function amount(value: number | null) {
  return value === null ? "—" : value.toLocaleString("zh-CN", { maximumFractionDigits: 2 });
}

function percent(value: number | null) {
  return value === null ? "—" : `${amount(value * 100)}%`;
}

function skillName(id: number, names?: HuntReport["skillNames"]) {
  return id < 0 ? "未知技能" : id === 0 ? "普通攻击" : names?.[id] || `#${id}`;
}

function duration(ms: number) {
  const seconds = `${(ms % 60000 / 1000).toLocaleString("zh-CN")} 秒`;
  return ms < 60000 ? seconds : `${Math.floor(ms / 60000)} 分 ${seconds}`;
}

function share(ms: number, total: number) {
  return total ? `（${Math.round(ms / total * 100)}%）` : "";
}

function trendChart(trend: HuntReport["trend"]) {
  const values = trend.flatMap(({ exp }) => exp === null ? [] : [exp]);
  if (!trend.some((p, i) => p.exp !== null && trend[i - 1]?.exp != null)) return <p>连续经验样本不足，暂时无法比较。</p>;
  const start = trend[0].elapsedMs, end = trend[trend.length - 1].elapsedMs;
  const peak = Math.max(...values);
  const path = trend.map(({ exp, elapsedMs }, i) => {
    if (exp === null) return "";
    const x = 5 + 390 * (elapsedMs - start) / Math.max(1, end - start);
    const y = 85 - 80 * exp / Math.max(1, peak);
    return `${trend[i - 1]?.exp == null ? "M" : "L"}${x},${y}`;
  }).join(" ");
  return <>
    <svg viewBox="0 0 400 90" role="img" aria-label={`角色累计经验增量，最高 ${amount(peak)}`}>
      <path d="M5 5H395 M5 45H395 M5 85H395" stroke="var(--line)" />
      <path d={path} stroke="var(--cyan)" strokeWidth="2" fill="none" />
    </svg>
    <div className="hunt-row"><span>{duration(start)}</span><span>纵轴 0 – {amount(peak)} EXP</span><span>{duration(end)}</span></div>
  </>;
}

function mapChart({ platforms, track }: HuntReport) {
  const lines = platforms.flatMap(({ id, left, right, y, dwellMs, avgVisible }) =>
    left === null || right === null || y === null ? [] : [{ id, left, right, y, dwellMs, avgVisible }]);
  if (!lines.length && !track.length) return <p>暂无平台坐标和角色轨迹。</p>;
  const xs = [...lines.flatMap((p) => [p.left, p.right]), ...track.map((p) => p.x)];
  const ys = [...lines.map((p) => p.y), ...track.map((p) => p.y)];
  const left = Math.min(...xs), top = Math.min(...ys);
  const width = Math.max(...xs) - left, height = Math.max(...ys) - top;
  const scale = Math.min(460 / Math.max(1, width), 185 / Math.max(1, height));
  const x = (v: number) => 240 + (v - left - width / 2) * scale;
  const y = (v: number) => 105 + (v - top - height / 2) * scale;
  const maxDwell = Math.max(1, ...lines.map((p) => p.dwellMs));
  const last = track.at(-1);
  return <>
    <svg viewBox="0 0 480 210" role="img" aria-label="地图平台驻留热度与角色采样轨迹示意">
      {lines.map((p) => <line key={p.id} x1={x(p.left)} x2={x(p.right)} y1={y(p.y)} y2={y(p.y)}
        stroke="var(--cyan)" strokeOpacity={0.2 + 0.8 * p.dwellMs / maxDwell} strokeWidth="5" strokeLinecap="round">
        <title>平台 {p.id} · 驻留 {duration(p.dwellMs)} · 平均可见 {amount(p.avgVisible)}</title>
      </line>)}
      <path d={track.map((p, i) => `${!i || p.breakBefore ? "M" : "L"}${x(p.x)},${y(p.y)}`).join(" ")}
        fill="none" stroke="var(--accent)" strokeWidth="1.5" />
      {last && <circle cx={x(last.x)} cy={y(last.y)} r="4" fill="var(--accent)"><title>末次位置</title></circle>}
    </svg>
    <p>{lines.length ? "平台按参考高度示意，青色越亮驻留越久。" : "暂无平台坐标。"}
      {last ? `黄绿线为最近 ${track.length} 个位置，缺口断开，圆点为末次位置。` : "暂无轨迹。"}</p>
  </>;
}

function modeTable(table: HuntReport["modes"]) {
  return <table>
    <thead><tr><th>模式</th><th>时长</th><th>有效时长</th><th>EXP</th><th>EXP / 分</th></tr></thead>
    <tbody>{Object.entries(table).map(([key, row]) => <tr key={key}>
      <th>{modes[key as keyof typeof modes]}</th><td>{duration(row.durationMs)}</td>
      <td>{duration(row.exp.coveredMs)}</td><td>{amount(row.exp.value)}</td><td>{amount(row.exp.perMinute)}</td>
    </tr>)}</tbody>
  </table>;
}

function combatDetails(c: CombatReport, names?: HuntReport["skillNames"]) {
  const unknown = c.unknown > 0 || c.unknownSegments > 0;
  return <section className="hunt-combat">
    <div className="hunt-row">
      <h3>实际出手 · {amount(c.attempts)} 次</h3>
      <span>战斗覆盖 {(c.coveredMs / 1000).toLocaleString("zh-CN")} 秒 · 显示伤害 {amount(c.dps === null ? null : c.damage)} · {amount(c.dps)} DPS · {amount(c.dph)} DPH</span>
    </div>
    {c.attempts > 0 && <div className="hunt-distribution" aria-hidden="true">
      <i data-result="effective" style={{ flexGrow: c.effective }} />
      <i data-result="empty" style={{ flexGrow: c.empty }} />
      <i data-result="miss" style={{ flexGrow: c.allMiss }} />
      <i data-result="unknown" style={{ flexGrow: c.unknown }} />
    </div>}
    <div className="hunt-outcomes">
      <strong data-result="effective">有效 {c.effective} / {c.attempts - c.unknown} 次 · {percent(c.effectiveRate)}</strong>
      <span data-result="empty">打空 {c.empty} 次</span><span data-result="miss">全 MISS {c.allMiss} 次</span>
      <span data-result="unknown" className={unknown ? "warning" : ""}>未知 {c.unknown} 次 / {c.unknownSegments} 段</span>
      <strong>命中 {c.hits} / {c.hits + c.misses} 段 · {percent(c.hitRate)}</strong>
      <span>MISS {c.misses} 段</span>
    </div>
    {unknown && <p className="hint warning">部分结果未判定，命中段与伤害仅计已确认部分。未知出手和未知段分别不计入对应比率。</p>}
    {c.skills.length > 0 ? <div className="hunt-skills">
      <table aria-label="技能与普通攻击明细">
        <thead><tr><th>技能</th><th>出手</th><th>有效</th><th>打空</th><th>全 MISS</th><th>未知出手</th>
          <th>命中段</th><th>MISS 段</th><th>未知段</th><th>显示伤害</th></tr></thead>
        <tbody>{c.skills.map(s => <tr key={s.skillId}>
          <th>{skillName(s.skillId, names)}</th><td>{amount(s.attempts)}</td><td>{amount(s.effective)}</td>
          <td>{amount(s.empty)}</td><td>{amount(s.allMiss)}</td><td>{amount(s.unknown)}</td>
          <td>{amount(s.hits)}</td><td>{amount(s.misses)}</td><td>{amount(s.unknownSegments)}</td>
          <td>{amount(!s.hits && (s.unknown || s.unknownSegments) ? null : s.damage)}</td>
        </tr>)}</tbody>
      </table>
    </div> : <p>有效覆盖内没有实际出手。</p>}
  </section>;
}

function report(run: HuntReport, whole: boolean) {
  const skills = run.skills.map(id => skillName(id, run.skillNames));
  const hotspots = run.platforms.filter((p) => p.dwellMs > 0).slice(0, 3);
  return <>
    {run.combat?.coveredMs ? combatDetails(run.combat, run.skillNames) : <p className="hint warning">缺少连续战斗样本，无法判断出手和伤害。</p>}
    <div>
      <strong>地图 {run.mapId} · 角色 #{run.characterId} · 职业 {run.job ?? "未知"} · Lv {run.level ?? "未知"}</strong>
      <p>技能 {skills.join("、") || "未知"} · 武器 {run.weapon ?? "未知"} · 最后记录 {clock.format(run.lastMs)} · {modes[run.lastMode]} / {phases[run.lastPhase]}</p>
      {run.endReason && <p>结束原因：{endings.get(run.endReason) ?? run.endReason}</p>}
      {run.partial && <p className="hint warning">{whole ? "本轮记录不完整，以下仅统计可读片段。" : "仅统计共同窗口内的记录，可切换至个人整轮核对。"}</p>}
    </div>
    <div className="hunt-metrics">
      <div>角色经验增量<strong>{amount(run.exp.value)}</strong>{amount(run.exp.perMinute)} EXP / 分 · 有效 {duration(run.exp.coveredMs)}</div>
      <div>金币净变化<strong>{amount(run.mesos.value)}</strong>有效 {duration(run.mesos.coveredMs)}</div>
      <div>贡献奖励<strong>{amount(run.rewards.value)} 次</strong>{amount(run.rewardExp.value)} EXP · 有效 {duration(run.rewards.coveredMs)}
        {run.rewardExp.coveredMs !== run.rewards.coveredMs && `（奖励经验有效 ${duration(run.rewardExp.coveredMs)}）`}</div>
      <div>攻击意图<strong>{amount(run.attacks.value)} 次</strong>有效 {duration(run.attacks.coveredMs)}</div>
    </div>
    <div>
      <strong>库存观察下降</strong>　弹药 {amount(run.ammo.value)} · 药食 {amount(run.potions.value)}（不代表确认消耗）
      <p>攻击意图不是实际出手，贡献奖励非独占击杀。角色经验来自经验条，不含跨级区间，不归因于击杀，不与贡献奖励相加。</p>
      <p>— 表示未知或样本不足，每分钟数值需有效覆盖至少 60 秒。</p>
    </div>
    <div>
      <strong>生命与魔法观察下降</strong>　HP {amount(run.hp.value)} · MP {amount(run.mp.value)}（不代表实际消耗）
      <p>只计相邻可比且上限不变的样本下降量，有效 {duration(run.hp.coveredMs)} / {duration(run.mp.coveredMs)}；恢复与用药会抵消。</p>
    </div>
    <div className="hunt-grid">
      <section>
        <h3>时间分布 · {run.samples} 个样本 · 在绳 {duration(run.ropeMs)}</h3>
        <p>总计 {duration(run.durationMs)} · 覆盖 {duration(run.coveredMs)}{share(run.coveredMs, run.durationMs)} · 缺口 {run.gaps} 处 / {duration(run.gapMs)}</p>
        <div className="hunt-phases" aria-hidden="true">
          {Object.entries(run.phases).map(([key, ms]) => <span key={key} data-phase={key} style={{ flexGrow: ms }} />)}
        </div>
        <div className="hunt-labels">
          {Object.entries(run.phases).map(([key, ms]) => <span key={key} data-phase={key}>
            {phases[key as keyof typeof phases]} {duration(ms)}{share(ms, run.coveredMs)}
          </span>)}
        </div>
        <p>按狩猎指令阶段估算，占比不含缺口。战斗阶段也可能在走位。</p>
        <h3>分模式经验</h3>
        {modeTable(run.modes)}
        <h3>累计经验增量 · 按本轮经过时间</h3>
        {trendChart(run.trend)}
      </section>
      <section>
        <h3>平台热点与轨迹 · 示意</h3>
        {mapChart(run)}
        <h3>驻留较久的平台</h3>
        {hotspots.map((p) => <div className="hunt-row" key={p.id}>
          <strong>#{p.id}</strong><span>{duration(p.dwellMs)}</span><span>平均可见 {amount(p.avgVisible)}</span><span>刷怪点 {amount(p.spawns)}</span>
        </div>)}
        {!hotspots.length && <p>暂无连续驻留记录。</p>}
      </section>
      <section>
        <h3>常见怪物 · {run.mobSamples} 次观察</h3>
        {run.monsters.slice(0, 4).map((m) => <div className="hunt-row" key={m.templateId}>
          <strong>#{m.templateId}</strong>
          <span>平均可见 {amount(m.avgVisible)}</span><span>峰值 {m.peak}</span>
        </div>)}
        {!run.monsters.length && <p>未记录到可见怪物。</p>}
      </section>
      <section>
        <h3>常见平台转移 · 采样估算</h3>
        {run.transfers.slice(0, 4).map((t) => <div className="hunt-row" key={`${t.from}:${t.to}`}>
          <strong>#{t.from} → #{t.to}</strong><span>{t.count} 次</span><span>平均 {duration(t.elapsedMs / t.count)}</span>
        </div>)}
        {!run.transfers.length && <p>暂无连续的平台转移样本。</p>}
      </section>
    </div>
  </>;
}

function aggregateReport(summary: PartySummary, nonBots: string[], expected: number | null) {
  const aggregate = summary.aggregate;
  if (!aggregate) return <p>此时段没有可叠加的成员样本。</p>;
  const memberTime = Object.values(aggregate.phases).reduce((sum, ms) => sum + ms, 0);
  return <>
    {aggregate.combat.coveredMs
      ? combatDetails(aggregate.combat, aggregate.skillNames)
      : <p className="hint warning">缺少连续战斗样本，无法判断出手和伤害。</p>}
    <div>
      <strong>已观察 {summary.observed}{expected !== null && ` / ${expected}`} 名机器人成员 · 共同时段</strong>
      {nonBots.length > 0 && <p>队伍另有 {nonBots.length} 名非机器人队员（{nonBots.join("、")}），不参与叠加。</p>}
      <p>以下为所有已观察成员的可加数据之和；时长按成员人时合计，不表示墙钟时间。</p>
    </div>
    <div className="hunt-metrics">
      <div>角色经验增量<strong>{amount(aggregate.exp.value)}</strong>{amount(aggregate.exp.perMinute)} EXP / 分 · 有效 {duration(aggregate.exp.coveredMs)}</div>
      <div>金币净变化<strong>{amount(aggregate.mesos.value)}</strong>有效 {duration(aggregate.mesos.coveredMs)}</div>
      <div>贡献奖励<strong>{amount(aggregate.rewards.value)} 次</strong>{amount(aggregate.rewardExp.value)} EXP · 有效 {duration(aggregate.rewards.coveredMs)}
        {aggregate.rewardExp.coveredMs !== aggregate.rewards.coveredMs && `（奖励经验有效 ${duration(aggregate.rewardExp.coveredMs)}）`}</div>
      <div>攻击意图<strong>{amount(aggregate.attacks.value)} 次</strong>有效 {duration(aggregate.attacks.coveredMs)}</div>
    </div>
    <div>
      <strong>库存观察下降</strong>　弹药 {amount(aggregate.ammo.value)} · 药食 {amount(aggregate.potions.value)}（不代表确认消耗）
      <p>有效时长为成员中最短的有效覆盖；经验、金币、贡献奖励、攻击意图、库存和生命/魔法下降按成员相加，任一成员缺少该项时显示 —；每分钟经验为成员个人效率之和。</p>
    </div>
    <div>
      <strong>生命与魔法观察下降</strong>　HP {amount(aggregate.hp.value)} · MP {amount(aggregate.mp.value)}（不代表实际消耗）
      <p>只计相邻可比且上限不变的样本下降量；有效 {duration(aggregate.hp.coveredMs)} / {duration(aggregate.mp.coveredMs)}，为成员最短有效覆盖。</p>
    </div>
    <div className="hunt-grid">
      <section>
        <h3>时间分布 · {aggregate.samples} 个成员样本 · 在绳 {duration(aggregate.ropeMs)}</h3>
        <p>成员时长合计 {duration(aggregate.durationMs)} · 共同覆盖 {duration(summary.coveredMs)} · 成员缺口合计 {aggregate.gaps} 处 / {duration(aggregate.gapMs)}</p>
        <div className="hunt-phases" aria-hidden="true">
          {Object.entries(aggregate.phases).map(([key, ms]) => <span key={key} data-phase={key} style={{ flexGrow: ms }} />)}
        </div>
        <div className="hunt-labels">
          {Object.entries(aggregate.phases).map(([key, ms]) => <span key={key} data-phase={key}>
            {phases[key as keyof typeof phases]} {duration(ms)}{share(ms, memberTime)}
          </span>)}
        </div>
        <p>按成员人时相加，占比不含缺口；同一时刻多名成员分别计时。</p>
        <h3>分模式经验 · 成员合计</h3>
        {modeTable(aggregate.modes)}
        <p>时长与有效时长为成员人时合计，EXP / 分为成员个人效率之和，缺样时不折算。</p>
        <h3>累计经验增量 · 成员叠加</h3>
        {trendChart(aggregate.trend)}
        <p>按同一时间轴对成员保留的趋势点插值后相加；任一成员该处未知时断开。</p>
      </section>
      <section>
        <h3>常见平台转移 · 成员合计</h3>
        {aggregate.transfers.slice(0, 4).map((t) => <div className="hunt-row" key={`${t.from}:${t.to}`}>
          <strong>#{t.from} → #{t.to}</strong><span>{t.count} 次</span><span>平均 {duration(t.elapsedMs / t.count)}</span>
        </div>)}
        {!aggregate.transfers.length && <p>暂无可叠加的连续平台转移样本。</p>}
        <p>平台驻留、可见怪物与角色轨迹属于各端观察，不叠加。</p>
      </section>
    </div>
  </>;
}

function comparison(view: HuntTeamView, selected: string, whole: boolean, select: (role: string, whole: boolean) => void) {
  const { expected, summary, members } = view;
  const round = view.rounds.find(r => r.id === view.round);
  if (!round || !summary) return <section className="panel" role="status">
    <h2>暂无狩猎样本</h2>
    {members.map(m => <p key={m.role}>{m.name} · {m.issue ?? "等待首次采样"}</p>)}
  </section>;

  const rows = members.map(m => ({ ...m, window: summary.members.find(s => s.role === m.role) }));
  const active = rows.find(m => m.role === selected) ?? rows[0];
  const showFull = !!active?.full && (whole || !active.window?.report);
  const run = showFull ? active.full : active?.window?.report;
  const hasOthers = view.nonBots.length > 0;
  const scope = summary.complete ? (expected === 1 ? "个人" : hasOthers ? "机器人" : "全队") : "已观测";
  const shareLabel = hasOthers ? "成员占比" : "队内占比";
  const aggregateSelected = selected === "all";
  const aggregateShare = summary.complete && summary.damage ? 1 : null;
  return <>
    <section className="panel hunt-overview" aria-label="狩猎总览">
      <div className="hunt-row">
        <h2>{round.mapName || `地图 ${round.mapId}`}{round.channel && ` · ${round.channel} 频道`} <span data-status={round.status}>{status[round.status]}</span></h2>
        <span>{clock.format(summary.startMs ?? round.startMs)} — {clock.format(summary.lastMs ?? round.lastMs)}</span>
      </div>
      <div className="hunt-totals">
        <div>{scope}显示伤害<strong>{amount(summary.damage)}</strong></div>
        <div>{scope} DPS<strong>{amount(summary.dps)}</strong></div>
        <div>{scope}实收经验 / 分<strong>{amount(summary.expPerMinute)}</strong></div>
        <div>共同有效时长 · 覆盖 {summary.observed} / {expected ?? "?"} {hasOthers ? "个机器人" : "人"}<strong>{duration(summary.coveredMs)}</strong></div>
      </div>
      {summary.reason && <p className={summary.complete ? "hint" : "hint warning"}>{summary.reason}</p>}
      {hasOthers && <p className="hint">队伍含 {view.nonBots.length} 名非机器人队员（{view.nonBots.join("、")}），不参与覆盖、占比与叠加。</p>}
      <div className="hunt-comparison">
        <div className="hunt-columns" aria-hidden="true">
          <span>成员 · 点击看详情</span><span>显示伤害</span><span>{shareLabel}</span><span>DPS</span><span>DPH</span><span>有效攻击占比</span><span>命中率</span>
        </div>
        <button className="hunt-member" data-member="all" aria-pressed={aggregateSelected}
          aria-controls="hunt-detail" onClick={() => select("all", false)}>
          <span className="hunt-person"><b>成员叠加</b><small>
            已观察 {summary.observed}{expected !== null && ` / ${expected}`} 名机器人成员 · 共同时段
          </small></span>
          <span><small>显示伤害</small>{amount(summary.damage)}</span>
          <span className="hunt-ratio"><small>{shareLabel}</small><i aria-hidden="true">
            {aggregateShare !== null && <i style={{ width: `${aggregateShare * 100}%` }} />}</i>{percent(aggregateShare)}</span>
          <span><small>DPS</small>{amount(summary.dps)}</span>
          <span><small>DPH</small>{amount(summary.aggregate?.combat.dph ?? null)}</span>
          <span><small>有效攻击占比</small>{percent(summary.aggregate?.combat.effectiveRate ?? null)}</span>
          <span><small>命中率</small>{percent(summary.aggregate?.combat.hitRate ?? null)}</span>
        </button>
        {rows.map((m, index) => {
          const c = m.window?.report?.combat;
          const ratio = m.window?.share ?? null;
          const damage = c?.dps == null ? null : c.damage;
          return <button key={m.role} className="hunt-member" data-member={index} aria-pressed={active === m}
            aria-controls="hunt-detail" onClick={() => select(m.role, false)}>
            <span className="hunt-person"><b>{m.name}</b><small>
              {m.full?.job != null && `${jobNames[m.full.job] ?? `职业 ${m.full.job}`} · `}
              {m.full ? status[m.full.status] : "缺样"}{m.full && !c?.coveredMs && " · 战斗缺样"}
              {c && (c.unknown > 0 || c.unknownSegments > 0) && " · 有未知结果"}
            </small></span>
            <span><small>显示伤害</small>{amount(damage)}</span>
            <span className="hunt-ratio"><small>{shareLabel}</small><i aria-hidden="true">{ratio !== null && <i style={{ width: `${ratio * 100}%` }} />}</i>{percent(ratio)}</span>
            <span><small>DPS</small>{amount(c?.dps ?? null)}</span>
            <span><small>DPH</small>{amount(c?.dph ?? null)}</span>
            <span><small>有效攻击占比</small>{percent(c?.effectiveRate ?? null)}</span>
            <span><small>命中率</small>{percent(c?.hitRate ?? null)}</span>
          </button>;
        })}
      </div>
      <details className="hunt-legend">
        <summary>指标说明 · 显示伤害不等于实际扣血，— 表示未知或分母为零</summary>
        <p>仅统计各自客户端确认的显示伤害，不衡量治疗等支援价值。{hasOthers
          ? "成员占比 = 个人显示伤害 ÷ 同一时段已观察机器人成员显示伤害，非机器人队员不参与统计。"
          : "队内占比 = 个人显示伤害 ÷ 同一时段全队显示伤害。"}缺样或总伤害为零时不计算。</p>
        <p>DPS = 显示伤害 ÷ 有效秒数（含走位，队伍按共同时间，不累加人秒）；DPH = 显示伤害 ÷ 正伤害命中段数。</p>
        <p>有效攻击占比 = 至少一段正伤害的出手 ÷ 已知结果的出手。多目标、多段只算一次，打空与全 MISS 均无效。命中率 = 命中段 ÷（命中段 + MISS 段）。</p>
        <p>实收经验效率为同一时段内各成员个人效率之和，每人按经验有效覆盖折算，至少需要 60 秒。可在详情核对每人的覆盖和增量。</p>
      </details>
    </section>
    {aggregateSelected ? <section id="hunt-detail" className="panel" data-member="all">
      <div className="hunt-row">
        <h2><b>成员叠加</b> · 对比时段</h2>
      </div>
      <div className="hunt-body">
        <p>{clock.format(summary.startMs ?? round.startMs)} — {clock.format(summary.lastMs ?? round.lastMs)} · {status[round.status]}</p>
        {aggregateReport(summary, view.nonBots, expected)}
      </div>
    </section> : active && <section id="hunt-detail" className="panel" data-member={rows.indexOf(active)}>
      <div className="hunt-row">
        <h2><b>{active.name}</b> · {showFull ? "个人整轮" : "对比时段详情"}</h2>
        <div className="hunt-switch">
          <button disabled={!active.window?.report} aria-pressed={!showFull} onClick={() => select(active.role, false)}>对齐上表</button>
          <button disabled={!active.full} aria-pressed={showFull} onClick={() => select(active.role, true)}>个人整轮</button>
        </div>
      </div>
      {active.issue && <p className="hint warning">{active.issue}</p>}
      {showFull && <p>以下为个人整轮，时间范围可能与上表不同，不参与队伍比较。</p>}
      {run ? <div className="hunt-body">
        <p>{clock.format(run.startMs)} — {clock.format(run.lastMs)} · {status[(active.full ?? run).status]}
          {active.full?.status === "stale" && "，结束状态未知"}</p>
        {report(run, showFull)}
      </div> : <p>此时段没有可核实的个人样本。</p>}
    </section>}
  </>;
}

export default function HuntAnalysis({ environment, initialRole }: { environment: WorkbenchEnvironment; initialRole: string }) {
  const [query, setQuery] = useState({ team: "", round: "", role: initialRole });
  const [focus, setFocus] = useState({ role: initialRole, whole: false });
  const [view, setView] = useState<HuntTeamView | null>(null);
  const [error, setError] = useState("");

  useEffect(() => {
    const params = new URLSearchParams();
    for (const [key, value] of Object.entries(query)) if (value) params.set(key, value);
    const url = `/api/fleet/${environment}/hunts${params.size ? `?${params}` : ""}`;
    let timer: number;
    let controller: AbortController | null = null;
    const refresh = async () => {
      window.clearTimeout(timer);
      if (window.document.hidden || controller) return;
      controller = new AbortController();
      const { signal } = controller;
      const timeout = window.setTimeout(() => controller?.abort("timeout"), 10000);
      try {
        const response = await fetch(url, { cache: "no-store", signal });
        const body = await response.json();
        if (!signal.aborted) {
          if (response.ok) {
            setView(body);
            setError("");
          } else {
            setError(response.status === 401 ? "登录已过期，请在工作台重新登录。" : body.error.message);
          }
        }
      } catch {
        if (signal.reason === "timeout") setError("读取超时，请稍后重试。");
        else if (!signal.aborted) setError("读取失败，请检查工作台连接。");
      } finally {
        window.clearTimeout(timeout);
        if (controller) {
          controller = null;
          timer = window.setTimeout(refresh, 5000);
        }
      }
    };
    void refresh();
    window.document.addEventListener("visibilitychange", refresh);
    return () => {
      window.clearTimeout(timer);
      controller?.abort();
      controller = null;
      window.document.removeEventListener("visibilitychange", refresh);
    };
  }, [environment, query]);

  function change(team: string, round: string) {
    setView(null);
    setError("");
    setFocus({ role: team === view?.team ? focus.role : initialRole, whole: false });
    setQuery({ team, round, role: "" });
  }

  return <main className="hunt-analysis">
    <header className="hunt-row">
      <div className="workspace-title"><h1>狩猎分析</h1><span className="pill">{environment === "dev" ? "开发服" : "常驻服"} · 只读</span></div>
      <div className="workspace-title">
        {view && !error && <span>更新于 {clock.format(view.generatedAt)} · 每 5 秒刷新</span>}
        <button onClick={() => setQuery({ ...query })}>刷新</button>
      </div>
    </header>
    {error ? <div className="panel" role="alert">
      <p>{error}</p>
      <div className="workspace-title">
        {query.round && <button onClick={() => change(query.team, "")}>跟随最新</button>}
        <button onClick={() => change("", "")}>重新选择队伍</button>
      </div>
    </div> : !view ? <p role="status">正在读取狩猎记录…</p> : !view.teams.length ? <p role="status">此分区暂无工作台。</p> : <>
      <div className="hunt-filters">
        <label>队伍与个人<select value={view.team ?? ""} onChange={e => change(e.target.value, "")}>
          {view.teams.map(t => <option key={t.id} value={t.id}>{t.label}</option>)}
        </select></label>
        <label>狩猎时段<select value={query.round} disabled={!view.rounds.length}
          onChange={e => change(view.team ?? "", e.target.value)}>
          <option value="">跟随最新 · 共 {view.rounds.length} 个时段</option>
          {view.rounds.map(r => <option key={r.id} value={r.id}>
              锁定 · {clock.format(r.startMs)} · {r.mapName || `地图 ${r.mapId}`}{r.channel && ` · ${r.channel} 频道`} · {status[r.status]}
          </option>)}
        </select></label>
      </div>
      {comparison(view, focus.role, focus.whole, (role, whole) => setFocus({ role, whole }))}
    </>}
  </main>;
}
