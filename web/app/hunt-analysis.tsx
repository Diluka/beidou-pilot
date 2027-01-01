"use client";

import { useEffect, useState } from "react";
import type { HuntTeamView, PartySummary } from "@/lib/hunt-team";
import type { HuntRange } from "@/lib/hunt-timeline";
import type { WorkbenchEnvironment } from "@/lib/workbench-selection";
import { comparison, figures, referenceRates } from "./hunts/comparison";
import { aggregateReport, report } from "./hunts/details";
import { clock, duration, status } from "./hunts/format";
import HuntSupplies from "./hunts/supplies";
import HuntTimelineChart from "./hunts/timeline";

type Query = {
  role: string; team: string; round: string;
  range: HuntRange | null; minutes: number;
  compare: "previous" | "before" | "";
};

type Pin = { team: string; mapId: number; channel?: number; range: HuntRange; summary: PartySummary };

function localTime(ms: number) {
  return new Date(ms - new Date(ms).getTimezoneOffset() * 60000).toISOString().slice(0, -1);
}

function interval({ startMs, lastMs }: HuntRange) {
  return `${clock.format(startMs)} – ${clock.format(lastMs)}`;
}

export default function HuntAnalysis({ environment, initialRole }: { environment: WorkbenchEnvironment; initialRole: string }) {
  const [query, setQuery] = useState<Query>({ team: "", round: "", role: initialRole, range: null, minutes: 0, compare: "previous" });
  const [focus, setFocus] = useState({ role: initialRole, whole: false });
  const [tab, setTab] = useState("综合");
  const [plan, setPlan] = useState({ minutes: "60", hp: "500", mp: "300", reserve: "20" });
  const [result, setResult] = useState<{ view: HuntTeamView; query: Query } | null>(null);
  const [pin, setPin] = useState<Pin | null>(null);
  const [custom, setCustom] = useState<HuntRange | null>(null);
  const [error, setError] = useState("");

  useEffect(() => {
    const { role, team, round, range, minutes, compare } = query;
    const params = new URLSearchParams({ scope: "session" });
    for (const [key, value] of Object.entries({ role, team, round, compare })) if (value) params.set(key, value);
    if (range) {
      params.set("from", String(range.startMs));
      params.set("to", String(range.lastMs));
    } else if (minutes) params.set("minutes", String(minutes));
    const url = `/api/fleet/${environment}/hunts?${params}`;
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
            setResult({ view: body, query });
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

  const view = result?.view, timeline = view?.timeline, summary = view?.summary;
  const round = view?.rounds.find(r => r.id === view.round);
  const busy = result?.query !== query;
  const pinned = pin && pin.team === view?.team && pin.mapId === round?.mapId && pin.channel === round.channel ? pin : null;
  const baseline = busy ? null : pinned?.summary ?? timeline?.baseline ?? null;
  const reference = summary && referenceRates(summary, baseline);
  const selected = timeline?.selection ?? round;
  const before = busy ? null : pinned?.range ?? (baseline?.startMs != null && baseline.lastMs != null ?
    { startMs: baseline.startMs, lastMs: baseline.lastMs } : null);
  const overlap = before && selected && before.startMs < selected.lastMs && selected.startMs < before.lastMs;
  const label = pinned ? "固定对照" : query.compare === "before" ? "前一等长时段" : "上一场";
  const note = busy ? "正在更新统计…" : before ? `${label} ${interval(before)}${overlap ? "（与选区重叠）" : ""}` :
    pin ? "固定对照与当前队伍、地图或频道不同" : query.compare ? `暂无可比的${label}` : "仅看所选时段";
  const segmentCount = selected && timeline?.segments.filter(s => s.startMs < selected.lastMs && s.lastMs > selected.startMs).length;
  const gap = selected && summary ? Math.max(0, selected.lastMs - selected.startMs - summary.coveredMs) : 0;
  const index = Math.max(0, view?.members.findIndex(m => m.role === focus.role) ?? -1);
  const active = view?.members[index];
  const member = summary?.members.find(m => m.role === active?.role)?.report;
  const aggregate = focus.role === "all";
  const showFull = !!active?.full && (focus.whole || (!member && !query.range && !query.minutes));
  const run = showFull ? active?.full : member;

  function change(team: string, roundId: string) {
    const target = view?.rounds.find(r => r.id === roundId);
    const range = target && target.lastMs > target.startMs ? { startMs: target.startMs, lastMs: target.lastMs } : null;
    setResult(null);
    setError("");
    setCustom(null);
    if (team !== view?.team) setPin(null);
    setFocus({ role: team === view?.team ? focus.role : initialRole, whole: false });
    setQuery({ ...query, team, round: roundId, role: "", range, minutes: 0 });
  }

  function choose(range: HuntRange | null, minutes = 0) {
    setCustom(null);
    setFocus({ ...focus, whole: false });
    // An absolute selection must keep pointing at its original session after a new hunt starts.
    const anchor = range && (timeline?.segments.find(s => s.startMs === range.startMs && s.lastMs === range.lastMs) ??
      timeline?.segments.find(s => s.startMs <= range.startMs && s.lastMs >= range.lastMs));
    setQuery({ ...query, ...(range && view?.team && round ? { team: view.team, round: anchor?.id ?? round.id, role: "" } : {}), range, minutes });
  }

  return <main className="hunt-analysis">
    <header className="hunt-row">
      <div className="hunt-actions"><i className="hunt-star" aria-hidden="true" /><h1>狩猎分析</h1>
        <span className="hunt-env">{environment === "dev" ? "开发服" : "常驻服"} · 只读</span>
        {round && !error && <b className="hunt-map">{round.mapName || `地图 ${round.mapId}`}{round.channel && ` · ${round.channel} 频道`}</b>}
      </div>
      <div className="hunt-actions">
        {view && !error && <span role="status">{busy ? "正在重算选区…" : `更新于 ${clock.format(view.generatedAt)} · 每 5 秒刷新`}</span>}
        <button className="hunt-link" onClick={() => setQuery({ ...query })}>刷新</button>
      </div>
    </header>
    {error ? <div className="hunt-card hunt-message" role="alert">
      <p>{error}</p>
      {query.round && <button onClick={() => change(query.team, "")}>跟随最新</button>}
      <button onClick={() => change("", "")}>重新选择队伍</button>
    </div> : !view ? <p role="status">正在读取狩猎记录…</p> : !view.teams.length ? <p role="status">此分区暂无工作台。</p> : <>
      <div className="hunt-filters">
        <select aria-label="队伍与个人" value={view.team ?? ""} onChange={e => change(e.target.value, "")}>
          {view.teams.map(t => <option key={t.id} value={t.id}>{t.label}</option>)}
        </select>
        <select aria-label="定位狩猎记录" value={query.round} disabled={!view.rounds.length}
          onChange={e => change(view.team ?? "", e.target.value)}>
          <option value="">跟随最新 · 共 {view.rounds.length} 个时段</option>
          {view.rounds.map(r => <option key={r.id} value={r.id}>
            锁定 · {clock.format(r.startMs)} · {r.mapName || `地图 ${r.mapId}`}{r.channel && ` · ${r.channel} 频道`} · {status[r.status]}
          </option>)}
        </select>
        {timeline && <>
          <div className="hunt-switch" aria-label="统计范围">
            {[0, 5, 15].map(n => <button key={n} aria-pressed={!custom && !query.range && query.minutes === n}
              onClick={() => choose(null, n)}>{n ? `近 ${n} 分` : "同图整场"}</button>)}
            <button aria-expanded={!!custom} aria-pressed={!!custom || !!query.range}
              onClick={() => setCustom(custom ? null : timeline.selection)}>自定义</button>
          </div>
          <label>对照<select value={pin ? "pinned" : query.compare} disabled={busy} onChange={e => {
            const value = e.target.value;
            if (value === "pin" && summary && view.team && round) {
              setPin({ team: view.team, mapId: round.mapId, channel: round.channel, range: timeline.selection, summary });
              setQuery({ ...query, compare: "" });
            } else if (value === "" || value === "previous" || value === "before") {
              setPin(null);
              setQuery({ ...query, compare: value });
            }
          }}>
            <option value="">不对照</option><option value="previous">上一场</option><option value="before">前一等长时段</option>
            <option value="pin" disabled={!summary?.coveredMs}>固定当前选区作对照</option>
            {pin && <option value="pinned">已固定 · {duration(pin.summary.coveredMs)}</option>}
          </select></label>
        </>}
      </div>
      {custom && timeline && <form className="hunt-custom" onSubmit={e => {
        e.preventDefault();
        const data = new FormData(e.currentTarget);
        const startMs = Date.parse(String(data.get("from"))), lastMs = Date.parse(String(data.get("to")));
        if (startMs >= timeline.startMs && lastMs <= timeline.lastMs && startMs < lastMs) choose({ startMs, lastMs });
        else {
          const end = e.currentTarget.querySelector<HTMLInputElement>("input[name=to]")!;
          end.setCustomValidity("结束时间须晚于开始时间，且位于同一场内。");
          end.reportValidity();
        }
      }} onInput={e => e.currentTarget.querySelector<HTMLInputElement>("input[name=to]")!.setCustomValidity("")}>
        {(["from", "to"] as const).map(key => <label key={key}>{key === "from" ? "开始" : "结束"}
          <input name={key} type="datetime-local" required step="any" min={localTime(timeline.startMs)} max={localTime(timeline.lastMs)}
            defaultValue={localTime(key === "from" ? custom.startMs : custom.lastMs)} />
        </label>)}
        <button className="primary">应用</button><button type="button" onClick={() => setCustom(null)}>取消</button>
        <span>请选择 {interval(timeline)} 内的时间，结束须晚于开始。</span>
      </form>}
      {!round || !summary || !selected ? <section className="hunt-card hunt-message" role="status">
        <h2>暂无狩猎样本</h2>
        {view.members.map(m => <p key={m.role}>{m.name} · {m.issue ?? "等待首次采样"}</p>)}
      </section> : <div className="hunt-panels" aria-busy={busy}>
        <section className="hunt-card hunt-overview" aria-label="狩猎总览">
          <div className="hunt-row hunt-period">
            <div><b>{interval(selected)}</b> <span data-status={round.status}>{status[round.status]}</span>
              {segmentCount && segmentCount > 1 ? ` · ${segmentCount} 段合并` : ""} · 有效 {duration(summary.coveredMs)}
              {gap > 0 && ` · 排除空档 ${duration(gap)}`}</div>
            <span>机器人覆盖 {summary.observed} / {view.expected ?? "?"}{view.nonBots.length > 0 && ` · 另 ${view.nonBots.length} 名玩家未计入`}</span>
          </div>
          {figures(view, summary, reference ?? null, note)}
          {timeline && <HuntTimelineChart key={`${view.team}:${timeline.startMs}`} timeline={timeline} members={view.members}
            baseline={reference ?? null} onRange={choose} />}
          {summary.reason && <p className={summary.complete ? "hunt-info" : "hunt-info warning"}>{summary.reason}</p>}
          {view.nonBots.length > 0 && <p className="hunt-info">队伍含 {view.nonBots.length} 名非机器人队员（{view.nonBots.join("、")}），不参与覆盖、占比与叠加。</p>}
        </section>
        {comparison(view, summary, baseline, aggregate ? "all" : active?.role ?? "", role => setFocus({ role, whole: false }), tab, setTab)}
        <HuntSupplies view={view} plan={plan} setPlan={setPlan} />
        {aggregate ? <section id="hunt-detail" className="hunt-card hunt-detail" data-member="all">
          <h2>成员叠加 · 对比时段</h2>
          <div className="hunt-body">{aggregateReport(summary, view.nonBots, view.expected)}</div>
        </section> : active && <section id="hunt-detail" className="hunt-card hunt-detail" data-member={index}>
          <div className="hunt-row">
            <h2><b>{active.name}</b> · {showFull ? "个人整轮" : "对比时段详情"}</h2>
            <div className="hunt-switch">
              <button disabled={!member} aria-pressed={!showFull} onClick={() => setFocus({ role: active.role, whole: false })}>对齐上表</button>
              <button disabled={!active.full} aria-pressed={showFull} onClick={() => setFocus({ role: active.role, whole: true })}>个人整轮</button>
            </div>
          </div>
          {active.issue && <p className="warning">{active.issue}</p>}
          {showFull && <p>以下为定位记录对应的个人整轮，时间范围可能与上表不同，不参与队伍比较。</p>}
          {run ? <div className="hunt-body">
            <p>{interval(run)} · {status[(active.full ?? run).status]}{active.full?.status === "stale" && "，结束状态未知"}</p>
            {report(run, showFull)}
          </div> : <p>此时段没有可核实的个人样本。</p>}
        </section>}
      </div>}
    </>}
  </main>;
}
