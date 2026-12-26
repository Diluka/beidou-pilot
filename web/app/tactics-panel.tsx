"use client";

import { useState } from "react";
import type { Policy, TacticsView } from "../lib/coop/tactics/store.ts";
import type { FleetView } from "../lib/fleet-view.ts";

const policies = { auto: "自动分工", fixed: "等宽分区", experience: "经验优先", free: "自由行动" };
const plans = { ...policies, experience: "平台分工" };
const decisions = { hold: "维持", trial: "建议试行", adopt: "建议采用", rollback: "建议退回" };

function seconds(ms: number) {
  return `${Number((ms / 1000).toFixed(1))} 秒`;
}

function zones(platforms: string) {
  return platforms.split(",").map(area => {
    const [index, left, right] = area.split(":");
    return `#${index} [${left}, ${right}]`;
  }).join("、");
}

type Props = {
  environment: FleetView["environment"];
  team: TacticsView;
  expired?: boolean;
  bots: ReadonlyMap<string, FleetView["bots"][number]>;
};

export function TacticsPanel({ environment, team, bots, expired = false }: Props) {
  const { plan, preview, partyRef, rosterVersion, version } = team;
  const [feedback, setFeedback] = useState<{ version: number; pending: boolean; message: string } | null>(null);
  const auto = preview?.auto?.unsafe ? undefined : preview?.auto;
  const changes = auto && preview?.decision !== "rollback" ? auto.changed : null;
  const report = preview?.reports.find(r => r.policy === plan.policy);
  const retry = team.policy === "experience" && plan.rollback;

  async function select(policy: Policy) {
    setFeedback({ version, pending: true, message: "正在提交…" });
    try {
      const response = await fetch(`/api/fleet/${environment}/tactics`, {
        method: "POST", headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ partyRef, rosterVersion, policy }), signal: AbortSignal.timeout(5000),
      });
      const message = response.status === 202 ? `已受理${policies[policy]}，实际执行以成员回执为准。`
        : response.status === 409 ? "名册已变化，请按最新队伍重新选择。" : "未能设置战术，请核对登录与协调器状态。";
      setFeedback({ version, pending: false, message });
    } catch {
      setFeedback({ version, pending: false, message: "受理结果未知，请先核对当前偏好。" });
    }
  }

  return (
    <section className="tactics" aria-label={`队伍 ${team.partyId} 战术`} data-expired={expired}>
      <div className="fleet-heading">
        <strong>{expired ? "上次偏好" : version ? `偏好 v${version}` : "默认偏好"}：{policies[team.policy]}</strong>
        <span>名册 v{rosterVersion}</span>
        {retry && !expired && <span>再次选择经验优先可重试</span>}
      </div>
      <div className="segmented" role="group" aria-label="本轮狩猎偏好">
        {(Object.keys(policies) as Policy[]).map(policy => (
          <button key={policy} type="button" aria-pressed={team.policy === policy}
            disabled={expired || feedback?.pending || (team.policy === policy && !retry)}
            onClick={() => select(policy)}>{policies[policy]}</button>
        ))}
      </div>
      <p className="hint">自动分工只在选场时参考建议区，不要求返区。手选等宽或经验优先时，分区生效后须按区行动；自由行动不分区。</p>
      {!expired && feedback?.version === version && <p role="status">{feedback.message}</p>}
      <div className="tactics-plan">
        <strong className="fleet-state">{expired ? "上次选用" : plan.rollback ? "已回退" : plan.trial ? "限时试行" : "协调器选用"}：{plans[plan.policy]}</strong>
        {team.policy === "auto" && !plan.advisory && !expired && <p className="hint">全员确认支持建议前，仍按原分区执行。</p>}
        <p className="hint">{report ? `${plan.advisory ? "共同观察" : "共同到位"} ${seconds(report.settledMs)} · 实收 ${report.exp ?? "未知"} · ${report.perMinute === null
          ? "速率待测" : `${Number(report.perMinute.toFixed(1))} EXP/分`}` : "等待共同实收样本"}</p>
        <p>{plan.reason}</p>
      </div>
      <details>
        <summary>{expired ? "历史预演" : "战术预演"} · {preview ? `${decisions[preview.decision]}${plans[preview.recommended]}` : "等待有效样本"}
          {changes && (changes.length === 0 ? " · 分工不变" : ` · 拟调整 ${changes.length > 2 ? `${changes.length} 人` : changes.join("、")}`)}</summary>
        <p className="tactics-reason">{preview && preview.reason !== plan.reason ? preview.reason : "预演依据同上"}</p>
        <p className="hint">实际分工见成员回执。确认建议和获得经验都不代表已进入建议区。{preview && `地形 ${preview.terrainVersion ?? "未知"}`}</p>
        <ul>{team.members.map(({ name, characterId }) => {
          const id = `${environment}/${name}`;
          const bot = bots.get(id);
          const band = !expired && bot?.partyId === team.partyId && bot.mapId === team.mapId && bot.characterId === characterId ? bot.band : null;
          const area = plan.platforms?.[id];
          const candidate = preview?.platforms[name];
          const evidence = auto?.members.find(m => m.name === name);
          const current = report?.members.find(m => m.name === name);
          return (
            <li key={name}>
              <strong>{name} #{characterId}</strong>
              <span>{plan.advisory ? "建议" : "选用"} · {area ? <code>{zones(area.platforms)}</code> : plan.policy === "fixed" && band && bot?.advisory === plan.advisory
                ? <code>{plan.advisory ? "建议区" : "主区"} [{band.x_min}, {band.x_max}{band.x_max_inclusive ? "]" : ")"}</code> : plans[plan.policy]}</span>
              {candidate && <span>候选 · {candidate.platforms === area?.platforms && candidate.terrain_version === area.terrain_version
                ? "不变" : <code>{zones(candidate.platforms)}</code>}</span>}
              {evidence && <span className="hint">
                {current && report && `现方案实收 ${current.exp ?? "未知"} / ${seconds(report.coveredMs)} · `}
                {evidence.anchor && <>锚点 <code>{zones(evidence.anchor)}</code> · </>}
                范围内实测站位{evidence.prior && "（含近期历史站位）"}
                {" · "}实收 {evidence.expMs ? `${evidence.exp} EXP / ${seconds(evidence.expMs)}` : "未测"} · 可见 HP 下降 {evidence.hpMs
                  ? `${evidence.hpDown} / ${seconds(evidence.hpMs)}` : "未测"} · 往返 {evidence.travelMs === null ? "未测" : seconds(evidence.travelMs)} · 当前等待 {seconds(evidence.waitMs)}
              </span>}
            </li>
          );
        })}</ul>
        {auto && <p className="hint">锚点是实测中心。实收和 HP 下降汇总候选范围内本人有记录的站位格，不代表整个平台的预期收益与承压。</p>}
        <details>
          <summary>实收与转场成本 · 三种执行方案</summary>
          <p className="hint">只比较同队、同场景与相同角色条件。共同有效时间满 60 秒才显示速率，交接和入区计入决策成本。</p>
          <p className="hint">实机按秒对齐，每段首尾无法确定归属的经验不计入收益，显示的是保守估计。</p>
          {preview?.reports.map(report => (
            <div key={report.policy}>
              <div className="fleet-heading">
                <strong>{plans[report.policy]} · {report.perMinute === null ? report.coveredMs ? "覆盖不足" : "未测"
                  : `${Number(report.perMinute.toFixed(1))} EXP/分`}</strong>
                <span>实收 {report.exp ?? "未知"} · 共同 {seconds(report.coveredMs)} · 缺失 {seconds(report.missingMs)}</span>
                <span>扣除入区后 {seconds(report.settledMs)} · 交接 {seconds(report.handoffMs)} · 单端可见峰值 {report.peakVisible ?? "未知"}</span>
              </div>
              {report.coveredMs > 0 && <ul>{report.members.map(member => (
                <li key={member.name}><strong>{member.name}</strong>平台 {member.platform ?? "未知"} · 实收 {member.exp ?? "未知"}
                  <span>换台 {member.transfers} 次 / {seconds(member.transferMs)} · 在绳 {seconds(member.ropeMs)} · 等待 {seconds(member.waitMs)} · 入区 {seconds(member.positioningMs)}</span>
                </li>
              ))}</ul>}
            </div>
          )) ?? <p>等待有效样本</p>}
        </details>
      </details>
    </section>
  );
}

export default TacticsPanel;
