import { useId, useMemo, useState, type PointerEvent } from "react";
import { dragRange, graph, position, rate, type Drag } from "@/lib/hunt-brush";
import type { HuntRange, HuntRates, HuntTimeline } from "@/lib/hunt-timeline";

const metrics = {
  expPerMinute: { tab: "经验", title: "实收经验 / 分", unit: "经验/分", color: "var(--lime)" },
  dps: { tab: "DPS", title: "DPS", unit: "DPS", color: "var(--blue)" },
  potionsPerMinute: { tab: "药食", title: "药食下降 / 分", unit: "份/分", color: "var(--orange)" },
  ammoPerMinute: { tab: "弹药", title: "弹药下降 / 分", unit: "发/分", color: "var(--cyan)" },
};
type Metric = keyof HuntRates;
type Props = {
  timeline: HuntTimeline;
  members: { role: string; name: string }[];
  baseline: HuntRates | null;
  onRange: (range: HuntRange | null) => void;
};

const clock = new Intl.DateTimeFormat("zh-CN", { hour: "2-digit", minute: "2-digit", second: "2-digit", hour12: false });
const number = new Intl.NumberFormat("zh-CN", { maximumFractionDigits: 2 });

function displayRate(value: number | null | undefined, unit = "") {
  const observed = rate(value);
  return observed === null ? "暂无数据" : number.format(observed) + unit;
}

function period(range: HuntRange) {
  return `${clock.format(range.startMs)} – ${clock.format(range.lastMs)}`;
}

function same(a: HuntRange, b: HuntRange) {
  return a.startMs === b.startMs && a.lastMs === b.lastMs;
}

function spanStyle(part: HuntRange, range: HuntRange) {
  return { left: `${position(part.startMs, range)}%`, right: `${100 - position(part.lastMs, range)}%` };
}

export default function HuntTimelineChart({ timeline: latest, members, baseline, onRange }: Props) {
  const [metric, setMetric] = useState<Metric>("expPerMinute");
  const [selected, setSelected] = useState<string[]>([]);
  const [drag, setDrag] = useState<Drag | null>(null);
  const [hoverFraction, setHoverFraction] = useState<number | null>(null);
  const id = useId();
  // A polling response must not change the time scale under a captured pointer.
  const timeline = drag?.timeline ?? latest;
  const { selection, overview, bins = overview, segments } = timeline;
  const shown = drag?.preview ?? selection;
  const active = useMemo(() => members.map((m, index) => ({ ...m, index })).filter(m => selected.includes(m.role)),
    [members, selected]);
  const reference = active.length ? null : rate(baseline?.[metric]);
  const info = metrics[metric];
  const main = useMemo(() => graph(selection, bins, active.map(m => m.role), metric, reference),
    [selection, bins, active, metric, reference]);
  const mini = useMemo(() => graph(timeline, overview, [], metric, null), [timeline, overview, metric]);
  const hover = hoverFraction === null ? null : Math.min(selection.lastMs - 1,
    selection.startMs + hoverFraction * (selection.lastMs - selection.startMs));
  const hovered = hover === null ? null : bins.find(bin => bin.startMs <= hover && hover < bin.lastMs);

  function handlers(isMini: boolean) {
    const range = isMini ? timeline : selection;
    function cancel(event: PointerEvent) {
      if (event.pointerId === drag?.id) setDrag(null);
    }
    return {
      onPointerDown(event: PointerEvent<HTMLDivElement>) {
        if (drag || event.button !== 0 || range.lastMs <= range.startMs) return;
        const { left, width } = event.currentTarget.getBoundingClientRect();
        const target = (event.target as HTMLElement).dataset.drag;
        const kind = target === "left" || target === "right" || target === "move" ? target : "draw";
        event.currentTarget.setPointerCapture(event.pointerId);
        setHoverFraction(null);
        setDrag({ id: event.pointerId, origin: event.clientX, width, left, timeline, mini: isMini, kind, preview: null });
      },
      onPointerMove(event: PointerEvent<HTMLDivElement>) {
        if (drag) {
          if (drag.id === event.pointerId) setDrag({ ...drag, preview: dragRange(drag, event.clientX) });
        } else if (!isMini && event.pointerType !== "touch") {
          const { left, width } = event.currentTarget.getBoundingClientRect();
          setHoverFraction(Math.min(1, Math.max(0, (event.clientX - left) / width)));
        }
      },
      onPointerUp(event: PointerEvent<HTMLDivElement>) {
        if (event.pointerId !== drag?.id) return;
        const result = dragRange(drag, event.clientX);
        setDrag(null);
        if (result && !same(result, selection)) onRange(same(result, timeline) ? null : result);
      },
      onPointerCancel: cancel,
      onLostPointerCapture: cancel,
      onPointerLeave: () => setHoverFraction(null),
      onDoubleClick: () => onRange(null),
    };
  }

  function plot(model: typeof main, range: HuntRange, isMini: boolean) {
    const gradient = `${id}-${isMini ? "mini" : "main"}`;
    return <>
      {model.gaps.map(gap => <span key={gap.startMs} className="hunt-axis-gap" style={spanStyle(gap, range)} />)}
      <svg viewBox="0 0 100 100" preserveAspectRatio="none" aria-hidden="true">
        <defs><linearGradient id={gradient} x1="0" y1="0" x2="0" y2="1">
          <stop stopColor={info.color} stopOpacity={isMini ? .45 : .24} />
          <stop offset="1" stopColor={info.color} stopOpacity="0" />
        </linearGradient></defs>
        {model.lines.map(({ line, area }, index) => {
          const member = isMini ? null : active[index];
          return line && <g key={member?.role ?? "total"} data-member={member?.index}>
            {!member && <path d={area} fill={`url(#${gradient})`} />}
            <path d={line} fill="none" stroke={member ? "var(--member)" : info.color}
              vectorEffect="non-scaling-stroke" strokeWidth={isMini ? 1.4 : 2.2} strokeLinejoin="round" />
          </g>;
        })}
      </svg>
    </>;
  }

  return <>
    <div className="hunt-axis-main">
      <div className="hunt-axis-heading">
        <b>{info.title}</b>
        {reference !== null && <span className="hunt-axis-key">对照均值 {number.format(reference)}</span>}
        <div className="hunt-axis-tabs" role="group" aria-label="趋势指标">
          {(Object.keys(metrics) as Metric[]).map(key => <button type="button" key={key} aria-pressed={key === metric}
            onClick={() => setMetric(key)}>{metrics[key].tab}</button>)}
        </div>
      </div>
      {members.length > 1 && <div className="hunt-axis-members" role="group" aria-label="成员曲线，可多选">
        <button type="button" aria-pressed={!active.length} onClick={() => setSelected([])}>合计</button>
        {members.map(({ role, name }, i) => <button type="button" key={role} data-member={i}
          aria-pressed={selected.includes(role)} onClick={() => setSelected(prev => prev.includes(role)
            ? prev.filter(r => r !== role) : [...prev, role])}>{name}</button>)}
      </div>}
      <div className="hunt-axis-plot" aria-label="拖动框选时间段" {...handlers(false)}>
        {!main.empty && main.ticks.map(value => <div key={value} className="hunt-axis-grid" style={{ top: `${main.y(value)}%` }}>
          <span>{Math.abs(value) >= 100000 ? `${number.format(value / 10000)}万` : number.format(value)}</span>
        </div>)}
        {plot(main, selection, false)}
        {main.empty ? <span className="hunt-axis-empty">暂无数据</span> : reference !== null &&
          <span className="hunt-axis-reference" style={{ top: `${main.y(reference)}%` }} />}
        <div className="hunt-axis-ticks">{Array.from({ length: 7 }, (_, i) => <span key={i}>
          {clock.format(selection.startMs + (selection.lastMs - selection.startMs) * i / 6)}
        </span>)}</div>
        {drag?.preview && !drag.mini && <div className="hunt-axis-shade" style={spanStyle(shown, selection)} />}
        {hoverFraction !== null && <div className="hunt-axis-cross" style={{ left: `${hoverFraction * 100}%` }}>
          <div className="hunt-axis-tip" data-flip={hoverFraction > .5}>
            {hovered ? <>
              <span>{period(hovered)}</span>
              <div>{info.tab}合计<b>{displayRate(hovered[metric])}</b></div>
              {members.map(({ role, name }, i) => {
                const value = hovered.members.find(m => m.role === role)?.[metric];
                return <div key={role} data-member={i}>{name}<b>{displayRate(value)}</b></div>;
              })}
            </> : "无样本"}
          </div>
        </div>}
      </div>
      <div className="hunt-axis-hint">{drag?.preview ? `松开查看 ${period(shown)}` :
        <><i />无样本　·　拖动框选时段，双击恢复整场</>}</div>
    </div>
    <div className="hunt-axis-overview">
      <div className="hunt-axis-summary"><b>同图时间轴</b><span>{period(timeline)}</span>
        <button type="button" onClick={() => onRange(null)}>恢复整场 ↺</button>
      </div>
      <div className="hunt-axis-track">
        <div className="hunt-axis-mini" aria-label="整场趋势，拖动选区平移，拖动两侧调整范围" {...handlers(true)}>
          {plot(mini, timeline, true)}
          <div className="hunt-axis-window" style={spanStyle(shown, timeline)} data-drag={same(selection, timeline) ? "draw" : "move"}>
            <span className="hunt-axis-handle" data-drag="left" title="调整开始时间" />
            <span className="hunt-axis-handle" data-drag="right" title="调整结束时间" />
          </div>
        </div>
        <div className="hunt-axis-segments">{segments.map((segment, i) => {
          const seconds = Math.round((segment.lastMs - segment.startMs) / 1000);
          return <button type="button" key={segment.id} title={period(segment)} disabled={segment.lastMs <= segment.startMs}
            aria-pressed={same(selection, segment)}
            style={{ flexGrow: seconds }} onClick={() => onRange({ startMs: segment.startMs, lastMs: segment.lastMs })}>
            第 {i + 1} 段 · {seconds >= 60 && `${Math.floor(seconds / 60)} 分`}{(seconds % 60 > 0 || seconds < 60) && ` ${seconds % 60} 秒`}
            <b style={{ color: info.color }}>{displayRate(segment[metric], ` ${info.unit}`)}</b>
          </button>;
        })}</div>
      </div>
    </div>
  </>;
}
