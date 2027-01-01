import type { HuntReport } from "@/lib/hunt-analysis";
import type { CombatReport, PartySummary } from "@/lib/hunt-team";
import { amount, clock, duration, percent, phases } from "./format";

const modes = { solo: "单人", party: "组队", coordinated: "分区", unknown: "未知" };
const endings = new Map(Object.entries({
  executor_missing: "执行体心跳超时", restock: "转去补给", pet_care: "转去照料宠物",
  hp_insufficient: "生命值不足以施放技能", mp_insufficient: "法力不足以施放技能",
  advance_handoff: "转去转职", maintenance: "维护交接",
  reward_handoff: "转去领奖", character_dead: "角色死亡", cancelled: "已取消", goal_cancelled: "目标取消",
  superseded: "切换到新指令", map_changed: "地图变化", character_changed: "角色变化", session_changed: "会话变化",
  handler_error: "狩猎指挥异常", failed: "任务失败", shutdown: "机器人停止",
}));

function skillName(id: number, names?: HuntReport["skillNames"]) {
  return id < 0 ? "未知技能" : id === 0 ? "普通攻击" : names?.[id] || `#${id}`;
}

function share(ms: number, total: number) {
  return total ? `（${Math.round(ms / total * 100)}%）` : "";
}

function trendChart(trend: HuntReport["trend"]) {
  const values = trend.flatMap(({ exp }) => exp !== null && Number.isFinite(exp) ? [exp] : []);
  if (!trend.some((p, i) => Number.isFinite(p.exp) && Number.isFinite(trend[i - 1]?.exp))) return <p>连续经验样本不足，暂时无法比较。</p>;
  const start = trend[0].elapsedMs, end = trend[trend.length - 1].elapsedMs;
  const peak = Math.max(...values);
  const path = trend.map(({ exp, elapsedMs }, i) => {
    if (exp === null || !Number.isFinite(exp)) return "";
    const x = 5 + 390 * (elapsedMs - start) / Math.max(1, end - start);
    const y = 85 - 80 * exp / Math.max(1, peak);
    return `${Number.isFinite(trend[i - 1]?.exp) ? "L" : "M"}${x},${y}`;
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
          <td className="hunt-damage" style={{ backgroundSize: `${c.damage > 0 ? s.damage * 100 / c.damage : 0}% 100%` }}>
            {amount(!s.hits && (s.unknown || s.unknownSegments) ? null : s.damage)}</td>
        </tr>)}</tbody>
      </table>
    </div> : <p>有效覆盖内没有实际出手。</p>}
  </section>;
}

export function report(run: HuntReport, whole: boolean) {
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
          <span>驻留实收 {amount(p.exp?.value ?? null)} EXP · {amount(p.exp?.perMinute ?? null)} / 分</span>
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

export function aggregateReport(summary: PartySummary, nonBots: string[], expected: number | null) {
  const aggregate = summary.aggregate;
  if (!aggregate) return <p>此时段没有可叠加的成员样本。</p>;
  const memberTime = Object.values(aggregate.phases).reduce((sum, ms) => sum + ms, 0);
  const fields = { exp: "经验", mesos: "金币", rewards: "贡献奖励", rewardExp: "奖励经验", attacks: "攻击意图",
    ammo: "弹药", potions: "药食", hp: "HP", mp: "MP" };
  const partial = (Object.keys(fields) as (keyof typeof fields)[]).flatMap(key => {
    const n = summary.members.filter(m => Number.isFinite(m.report?.[key].value)).length;
    return n && n < summary.members.length ? [`${fields[key]} ${n}/${summary.members.length} 人`] : [];
  });
  return <>
    {aggregate.combat.coveredMs
      ? combatDetails(aggregate.combat, aggregate.skillNames)
      : <p className="hint warning">缺少连续战斗样本，无法判断出手和伤害。</p>}
    <div>
      <strong>已观察 {summary.observed}{expected !== null && ` / ${expected}`} 名机器人成员 · 共同时段</strong>
      {nonBots.length > 0 && <p>队伍另有 {nonBots.length} 名非机器人队员（{nonBots.join("、")}），不参与叠加。</p>}
      <p>只汇总各项有数据的成员。阶段与模式时长按成员人时合计。</p>
      {!!partial.length && <p className="warning">部分覆盖：{partial.join("，")}。</p>}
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
      <p>各项有效时长取参与该项计算的成员中最短的覆盖。全部缺样时显示 —；每分钟经验只累计有效观察满 60 秒的成员。</p>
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
