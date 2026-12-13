"use client";

import { useEffect, useState } from "react";
import type { HuntAnalysis, HuntReport } from "@/lib/hunt-analysis";
import type { MoveTargets } from "@/lib/quick-actions";

const phases = { fight: "战斗", travel: "移动", wait: "等待", paused: "暂停", unknown: "未知" };
const modes = { solo: "单人", party: "组队", coordinated: "分区", unknown: "未知" };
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

function duration(ms: number) {
  const seconds = Math.round(ms / 100) / 10;
  return seconds < 60 ? `${seconds} 秒` : `${Math.floor(seconds / 60)} 分 ${amount(seconds % 60)} 秒`;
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

function report(run: HuntReport, targets?: MoveTargets | null) {
  const skills = run.skills.map((id) => targets?.skills.find((s) => s.id === id)?.name || (id ? `#${id}` : "普通攻击"));
  const hotspots = run.platforms.filter((p) => p.dwellMs > 0).slice(0, 3);
  return <>
    <div>
      <strong>地图 {run.mapId} · 角色 #{run.characterId} · 职业 {run.job ?? "未知"} · Lv {run.level ?? "未知"}</strong>
      <p>技能 {skills.join("、") || "未知"} · 武器 {run.weapon ?? "未知"} · 最后记录 {clock.format(run.lastMs)} · {modes[run.lastMode]} / {phases[run.lastPhase]}</p>
      {run.endReason && <p>结束原因：{endings.get(run.endReason) ?? run.endReason}</p>}
      {run.partial && <p className="hint warning">本轮记录不完整，以下仅统计可读片段。</p>}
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
      <p>贡献奖励非独占击杀。角色经验来自经验条，不含跨级区间，不归因于击杀，不与贡献奖励相加。</p>
      <p>— 表示未知或样本不足，每分钟数值需有效覆盖至少 60 秒。</p>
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
        <table>
          <thead><tr><th>模式</th><th>时长</th><th>有效时长</th><th>EXP</th><th>EXP / 分</th></tr></thead>
          <tbody>{Object.entries(modes).map(([key, label]) => {
            const { durationMs, exp } = run.modes[key as keyof typeof modes];
            return <tr key={key}><th>{label}</th><td>{duration(durationMs)}</td><td>{duration(exp.coveredMs)}</td>
              <td>{amount(exp.value)}</td><td>{amount(exp.perMinute)}</td></tr>;
          })}</tbody>
        </table>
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
          <strong>{targets?.mobTypes?.find((mob) => mob.templateId === m.templateId)?.name || `#${m.templateId}`}</strong>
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

export default function HuntAnalysisPanel({ roleId, targets }: { roleId: string; targets?: MoveTargets | null }) {
  const [open, setOpen] = useState(false);
  const [selected, setSelected] = useState("");
  const [result, setResult] = useState<HuntAnalysis | string>("正在读取…");
  useEffect(() => {
    if (!open) return;
    const path = roleId.split("/").map(encodeURIComponent).join("/");
    let active = true;
    let request: AbortController;
    let timeout: number, next: number, expiry: number;
    async function poll() {
      request = new AbortController();
      const started = Date.now();
      timeout = window.setTimeout(() => request.abort(), 5000);
      try {
        const response = await fetch(`/api/workbenches/${path}/hunt-analysis`, { cache: "no-store", signal: request.signal });
        const { ok, analysis } = await response.json() as { ok: boolean; analysis?: HuntAnalysis };
        if (!active) return;
        if (!response.ok || !ok || analysis?.role !== roleId) throw new Error("分析读取失败");
        window.clearTimeout(expiry);
        const remaining = analysis.validForMs - (Date.now() - started);
        setResult({ ...analysis, validForMs: remaining });
        if (remaining > 0) expiry = window.setTimeout(() => setResult({ ...analysis, validForMs: 0 }), remaining);
      } catch {
        if (!active) return;
        window.clearTimeout(expiry);
        setResult(request.signal.aborted ? "读取超时，将自动重试" : "读取失败，将自动重试");
      }
      window.clearTimeout(timeout);
      next = window.setTimeout(poll, 3000);
    }
    void poll();
    return () => {
      active = false;
      request.abort();
      window.clearTimeout(timeout);
      window.clearTimeout(next);
      window.clearTimeout(expiry);
    };
  }, [open, roleId]);

  const analysis = typeof result !== "string" && result.role === roleId ? result : null;
  const runs = analysis?.runs ?? [];
  const run = selected ? runs.find((r) => r.id === selected) : runs[0];
  return <details className="panel hunt-analysis" onToggle={(event) => {
    setOpen(event.currentTarget.open);
    if (!event.currentTarget.open) setResult("正在读取…");
  }}>
    <summary><strong>狩猎分析 · {roleId.split("/")[1]}</strong><span>收益、时间分布与平台热点</span></summary>
    {open && <div className="hunt-body">
      {!analysis ? <p role="status">{typeof result === "string" ? result : "正在读取…"}</p> : <>
        {(analysis.truncated || analysis.skipped > 0) && <p className="hint warning">
          {analysis.truncated && "历史已截断，仅显示最近记录。"}{analysis.skipped > 0 && `已跳过 ${analysis.skipped} 条无效记录。`}
        </p>}
        {!runs.length ? <p>暂无狩猎样本。使用支持采样的机器人开始狩猎后，即可在这里查看记录。</p> : <>
          <div className="hunt-toolbar">
            <select aria-label="狩猎轮次" value={selected} onChange={(event) => setSelected(event.target.value)}>
              <option value="">跟随最新 · 共 {runs.length} 轮</option>
              {selected && !run && <option value={selected}>所选轮次已超出历史范围</option>}
              {runs.map((r, i) => <option key={r.id} value={r.id}>
                {i + 1} · {clock.format(r.startMs)} · 地图 {r.mapId} · {duration(r.durationMs)}
              </option>)}
            </select>
            {run && <span className="pill">{run.status === "ended" ? "已结束" : run.status === "recent" && analysis.validForMs > 0
              ? "近期有样本" : "样本已过期，结束状态未知"}</span>}
          </div>
          {run && report(run, targets)}
        </>}
      </>}
    </div>}
  </details>;
}
