import type { HuntReport } from "@/lib/hunt-analysis";
import type { HuntTeamView, PartySummary } from "@/lib/hunt-team";
import type { HuntRates } from "@/lib/hunt-timeline";
import { jobNames } from "@/lib/management";
import { amount, duration, percent, phases } from "./format";

type Member = PartySummary["members"][number];
type Source = (member: Member) => number | null;
const rate = (count: number, ms: number) => ms > 0 ? count * 60_000 / ms : null;
const exp: Source = ({ report }) => report?.exp.perMinute ?? null;
const dps: Source = ({ report }) => report?.combat?.dps ?? null;
const food: Source = ({ report }) => report?.potions.perMinute ?? null;
const ammo: Source = ({ report }) => report?.ammo.perMinute ?? null;
const effective: Source = ({ report }) => report?.combat?.effectiveRate ?? null;
const attacks = (key: "attempts" | "effective" | "empty" | "allMiss"): Source => ({ report }) => {
  const c = report?.combat;
  return c ? rate(c[key], c.coveredMs) : null;
};
const travel: Source = ({ report }) => report?.coveredMs ? report.phases.travel / report.coveredMs : null;
const power: Source = ({ report }) => {
  const c = report?.combat;
  return c?.effective && !c.unknownSegments ? c.damage / c.effective : null;
};

type Column = [label: string, read: Source, style?: "percent" | "lower" | "total" | "neutral"];
const columns: Record<string, Column[]> = {
  综合: [["实收经验 / 分", exp], ["DPS", dps], ["出手 / 分", attacks("attempts"), "neutral"],
    ["有效出手率", effective, "percent"], ["移动占比", travel, "percent"]],
  伤害: [["显示伤害", m => dps(m) === null ? null : m.report!.combat!.damage, "total"],
    ["伤害占比", m => m.share, "percent"], ["DPS", dps], ["DPH", m => m.report?.combat?.dph ?? null],
    ["命中率", m => m.report?.combat?.hitRate ?? null, "percent"]],
  出手: [["出手 / 分", attacks("attempts"), "neutral"], ["有效 / 分", attacks("effective")],
    ["打空 / 分", attacks("empty"), "lower"], ["全 MISS / 分", attacks("allMiss"), "lower"], ["有效出手率", effective, "percent"]],
  消耗: [["药食下降 / 分", food, "lower"], ["弹药下降 / 分", ammo, "lower"],
    ["HP 下降 / 分", m => m.report?.hp.perMinute ?? null, "lower"], ["MP 下降 / 分", m => m.report?.mp.perMinute ?? null, "lower"],
    ["金币净变 / 分", m => m.report?.mesos.perMinute ?? null]],
};

function change(value: number | null, base: number | null, style?: Column[2] | "relative" | "cost", neutral = false) {
  const relative = style === "relative" || style === "cost";
  if (value === null || base === null || style === "total" || (relative && base === 0)) return null;
  const delta = relative ? (value / base - 1) * 100 : (value - base) * (style === "percent" ? 100 : 1);
  if (!Number.isFinite(delta)) return null;
  const unit = relative ? "%" : style === "percent" ? " 个百分点" : "";
  const plain = Math.abs(delta) < 0.005 || style === "neutral" || neutral;
  return <small className={plain ? "" : (delta > 0) !== (style === "lower" || style === "cost") ? "hunt-up" : "hunt-down"}>
    {Math.abs(delta) < 0.005 ? "持平" : `${delta > 0 ? "+" : "−"}${amount(Math.abs(delta))}${unit}`}
  </small>;
}

// A difference between sums is meaningful only with the same contributors on both sides.
export function referenceRates(summary: PartySummary, baseline: PartySummary | null): HuntRates | null {
  if (!baseline) return null;
  function ids(s: PartySummary, read: Source) {
    return s.members.flatMap(m => m.report && Number.isFinite(read(m)) ? [m.report.characterId] : []).sort().join(",");
  }
  const compare = (read: Source, value: number | null) => ids(summary, read) === ids(baseline, read) ? value : null;
  return {
    expPerMinute: compare(exp, baseline.expPerMinute),
    dps: summary.complete && baseline.complete ? compare(dps, baseline.dps) : null,
    potionsPerMinute: compare(food, baseline.aggregate?.potions.perMinute ?? null),
    ammoPerMinute: compare(ammo, baseline.aggregate?.ammo.perMinute ?? null),
  };
}

export function figures(view: HuntTeamView, summary: PartySummary, reference: HuntRates | null, note: string) {
  const scope = !summary.complete ? "已观测" : view.nonBots.length ? "机器人" : view.expected === 1 ? "个人" : "全队";
  function coverage(read: Source) {
    const n = summary.members.filter(m => Number.isFinite(read(m))).length;
    return n < summary.members.length ? <small className="hunt-coverage">{n}/{summary.members.length} 人</small> : null;
  }
  function inventory(key: "potions" | "ammo", label: string, unit: string, read: Source) {
    const metric = summary.aggregate?.[key];
    const value = metric?.perMinute ?? null;
    return <div>{label}下降 / 分{coverage(read)}
      <div className="hunt-value"><strong>{amount(value)}</strong>
        {change(value, reference?.[`${key}PerMinute`] ?? null, "cost")}</div>
      <p>累计 {amount(metric?.value ?? null)} {unit}{coverage(m => m.report?.[key].value ?? null)}</p>
    </div>;
  }
  return <div className="hunt-figures">
    <div>
      <b>{scope}实收经验 / 分</b>{coverage(exp)}
      <div className="hunt-value"><strong>{amount(summary.expPerMinute)}</strong>
        {change(summary.expPerMinute, reference?.expPerMinute ?? null, "relative")}</div>
      <p>实收 {amount(summary.aggregate?.exp.value ?? null)} EXP{coverage(m => m.report?.exp.value ?? null)}</p>
      <p>{note}</p>
    </div>
    <div className="hunt-aux">
      <div>{scope} DPS{coverage(dps)}<div className="hunt-value"><strong>{amount(summary.dps)}</strong>
        {change(summary.dps, reference?.dps ?? null, "relative")}</div></div>
      {inventory("potions", "药食", "份", food)}
      {inventory("ammo", "弹药", "发", ammo)}
    </div>
  </div>;
}

function timeBar(run: HuntReport, label: string) {
  return <div className="hunt-time"><span>{label}</span>{run.coveredMs ? <div>
    {Object.entries(run.phases).map(([key, ms]) => ms > 0 && <span key={key} data-phase={key} style={{ flex: ms }}
      title={`${phases[key as keyof typeof phases]} ${duration(ms)} · ${percent(ms / run.coveredMs)}`}>
      {ms / run.coveredMs >= 0.09 && `${Math.round(ms * 100 / run.coveredMs)}%`}</span>)}
  </div> : "—"}</div>;
}

function breakdown(name: string, member: Member, before: Member | undefined, tab: string, color: number) {
  const run = member.report!, c = run.combat!;
  const terms: Column[] = tab === "消耗" ? columns.消耗.slice(0, 4) : tab === "出手" ? columns.出手.slice(1, 4) :
    [["每分钟出手", attacks("attempts")], ["有效出手率", effective, "percent"], ["每次有效出手伤害", power]];
  const differences = terms.flatMap(([label, read, style]) => {
    const current = read(member), prior = before && read(before);
    if (current === null || prior == null) return [];
    const display = style === "percent" ? percent : amount;
    return display(current) === display(prior) ? [] : [`${label}从 ${display(prior)} ${current > prior ? "升" : "降"}至 ${display(current)}`];
  });
  const old = before?.report;
  const moving = travel(member), prior = before && travel(before);
  return <div className="hunt-breakdown" data-member={color}>
    <section className="hunt-card">
      <h3><span>{name}</span> {tab === "消耗" ? "消耗速度" : tab === "出手" ? "出手结果" : `DPS ${amount(c.dps)}`}
        {tab !== "消耗" && tab !== "出手" && before && change(c.dps, dps(before), "relative")}</h3>
      <p>{differences.length ? `${differences.join("，")}。` : tab === "消耗" ? "只累计下降量，恢复和补入可能抵消。" :
        `${c.attempts} 次出手中，${c.effective} 次有效，${c.empty} 次打空，${c.allMiss} 次全 MISS，${c.unknown} 次未判定。`}</p>
      <div className="hunt-terms">{terms.map(([label, read, style]) => {
        const display = style === "percent" ? percent : amount;
        return <div key={label}>{label}<strong>{display(read(member))}</strong>{before && <small>对照 {display(read(before))}</small>}</div>;
      })}</div>
    </section>
    <section className="hunt-card">
      <div className="hunt-row"><h3>{name} · 时间分配</h3><div className="hunt-labels">
        {Object.entries(phases).map(([key, label]) => {
          const phase = key as keyof typeof phases;
          return run.phases[phase] || old?.phases[phase] ? <span key={key} data-phase={phase}>{label}</span> : null;
        })}
      </div></div>
      {timeBar(run, "选区")}{old && timeBar(old, "对照")}
      <p>战斗 {duration(run.phases.fight)}，移动 {duration(run.phases.travel)}，等待 {duration(run.phases.wait)}。
        {moving !== null && prior != null && <>移动占比 {change(moving, prior, "percent", true)}</>}</p>
    </section>
  </div>;
}

export function comparison(view: HuntTeamView, summary: PartySummary, baseline: PartySummary | null, selected: string,
  select: (role: string) => void, tab: string, setTab: (tab: string) => void) {
  const rows = view.members.map(({ role, name, full }) => {
    const member = summary.members.find(m => m.role === role);
    const report = member?.report;
    const before = report ? baseline?.members.find(m => m.report?.characterId === report.characterId) : undefined;
    return { role, name, member, before, job: (report ?? full)?.job };
  });
  const index = rows.findIndex(r => r.role === selected), active = rows[index];
  const cols = columns[tab];
  const read = cols[0][1];
  const max = Math.max(1, ...rows.flatMap(({ member, before }) => [member, before].flatMap(m => {
    const value = m && read(m);
    return value != null && Number.isFinite(value) ? [value] : [];
  })));
  const marked = baseline && cols[0][2] !== "total";
  return <>
    <section className="hunt-card hunt-compare">
      <div className="hunt-row hunt-heading"><h2>成员对比</h2>
        <div className="hunt-actions"><div className="hunt-switch">{Object.keys(columns).map(t =>
          <button key={t} aria-pressed={tab === t} onClick={() => setTab(t)}>{t}</button>)}</div>
          <button className="hunt-link" data-member="all" aria-controls="hunt-detail" aria-pressed={selected === "all"}
            onClick={() => select("all")}>成员叠加</button>
        </div>
      </div>
      <div className="hunt-comparison">
        <div className="hunt-columns" aria-hidden="true"><span>队员 · 点击看详情</span>{cols.map(([label]) => <span key={label}>{label}</span>)}</div>
        {rows.map(({ role, name, member, before, job }, i) => {
          const c = member?.report?.combat;
          return <button key={role} className="hunt-member" data-member={i} aria-pressed={selected === role}
            aria-controls="hunt-detail" onClick={() => select(role)}>
            <span className="hunt-person"><b>{name}</b><small>{job != null && (jobNames[job] ?? `职业 ${job}`)}
              {!c?.coveredMs ? " · 缺样" : c.unknown || c.unknownSegments ? " · 未判定" : ""}</small></span>
            {cols.map(([label, value, style], j) => {
              const now = member ? value(member) : null, prev = before ? value(before) : null;
              return <span key={label} className={j === 0 ? "hunt-leading" : undefined}>
                {j === 0 && <span className="hunt-meter" aria-hidden="true">
                  {now !== null && Number.isFinite(now) && <i style={{ width: `${now * 100 / max}%` }} />}
                  {marked && prev !== null && Number.isFinite(prev) && <b style={{ left: `${prev * 100 / max}%` }} />}
                </span>}
                <span className="hunt-cell"><span className="hunt-sr">{label}</span>{style === "percent" ? percent(now) : amount(now)}
                  {change(now, prev, style, value === travel)}</span>
              </span>;
            })}
          </button>;
        })}
      </div>
      <div className="hunt-row hunt-caption"><span>{marked ? "白线为本人对照值，数字下方为差值" : "横条共用同一刻度，按选区统计"}</span>
        <details><summary>指标说明 · — 代表未知或分母为零</summary>
          <p>只计本人客户端确认的显示伤害，不表示实际扣血或治疗贡献。伤害占比 = 个人显示伤害 ÷ 同一时段机器人成员显示伤害。缺样、未判定或总伤害为零时不计算。</p>
          <p>DPS 按共同有效秒数计算。DPH 按正伤害段数计算；每次有效出手伤害按有效出手次数计算。有效出手率排除未判定出手，命中率按命中与 MISS 段计算。</p>
          <p>实收经验含组队等来源。经验和库存等每分钟数值要求各自至少 60 秒有效样本，出手按战斗覆盖折算。合计只计有数据的成员，参与者不一致的合计不算涨跌。总伤害不直接对比不同时长。</p>
          <p>弹药合计箭矢、飞镖和子弹。弹药和药食只累计相邻采样间的库存下降，补入可能抵消消耗，丢弃也会减少库存。</p>
        </details>
      </div>
    </section>
    {active?.member?.report?.combat?.coveredMs ? breakdown(active.name, active.member, active.before, tab, index) : null}
  </>;
}
