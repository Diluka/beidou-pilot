"use client";

import { useState } from "react";
import type { Policy, TacticsView } from "../lib/coop/tactics/store.ts";
import type { Environment } from "../lib/fleet/protocol.ts";

const policies = { fixed: "等宽分区", experience: "经验优先", free: "自由行动" };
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

export function TacticsPanel({ environment, teams }: { environment: Environment; teams: TacticsView[] }) {
  const [feedback, setFeedback] = useState<{ ref: string; pending: boolean; message: string } | null>(null);

  async function select({ partyRef, rosterVersion }: TacticsView, policy: Policy) {
    setFeedback({ ref: partyRef, pending: true, message: "正在提交…" });
    try {
      const response = await fetch(`/api/fleet/${environment}/tactics`, {
        method: "POST", headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ partyRef, rosterVersion, policy }), signal: AbortSignal.timeout(5000),
      });
      const message = response.status === 202 ? `已受理${policies[policy]}，实际执行以成员回执为准。`
        : response.status === 409 ? "名册已变化，请按最新队伍重新选择。" : "未能设置战术，请核对登录与协调器状态。";
      setFeedback({ ref: partyRef, pending: false, message });
    } catch {
      setFeedback({ ref: partyRef, pending: false, message: "受理结果未知，请先核对当前偏好。" });
    }
  }

  return teams.map(team => {
    const { plan, preview, partyRef } = team;
    return (
      <section key={partyRef} className="fleet-group" aria-label={`队伍 ${team.partyId} 战术`}>
        <div className="fleet-heading">
          <strong>战术 · 队伍 #{team.partyId} · 地图 {team.mapId}</strong>
          <span>名册 v{team.rosterVersion} · {team.members.map(m => `${m.name} #${m.characterId}`).join("、")}</span>
        </div>
        <div className="fleet-heading">
          <div className="segmented" role="group" aria-label="本轮狩猎偏好">
            {(Object.keys(policies) as Policy[]).map(policy => (
              <button key={policy} type="button" aria-pressed={team.policy === policy}
                disabled={feedback?.pending || (team.policy === policy && !plan.rollback)}
                onClick={() => select(team, policy)}>{policies[policy]}</button>
            ))}
          </div>
          <span>{team.version ? `偏好 v${team.version}` : "默认偏好"}：{policies[team.policy]}</span>
        </div>
        {feedback?.ref === partyRef && <p role="status">{feedback.message}</p>}
        <p><strong className="fleet-state">{plan.rollback ? "已回退" : plan.trial ? "限时试行" : "协调器选用"}：{plans[plan.policy]}</strong>
          {" · "}{plan.reason}</p>
        {plan.platforms && <ul>{Object.entries(plan.platforms).map(([bot, area]) => (
          <li key={bot}><strong>{bot}</strong>拟定责任区 <code>{zones(area.platforms)}</code></li>
        ))}</ul>}
        <details>
          <summary>战术预演 · {preview ? `${decisions[preview.decision]}${plans[preview.recommended]}` : "等待有效样本"}</summary>
          {preview && <>
            <p>{preview.reason} · 地形 {preview.terrainVersion ?? "未知"}</p>
            <p className="hint">只比较同队、同场景与相同角色条件。共同有效时间满 60 秒才显示速率，交接和入区计入决策成本。</p>
            <p className="hint">实机按秒对齐，每段首尾无法确定归属的经验不计入收益，显示的是保守估计。</p>
            {Object.entries(preview.platforms).map(([name, area]) => (
              <p key={name}>候选 · {name} <code>{zones(area.platforms)}</code></p>
            ))}
            {preview.reports.map(report => (
              <div key={report.policy}>
                <div className="fleet-heading">
                  <strong>{plans[report.policy]} · {report.perMinute === null ? report.coveredMs ? "覆盖不足" : "未测"
                    : `${Number(report.perMinute.toFixed(1))} EXP/分`}</strong>
                  <span>实收 {report.exp ?? "未知"} · 共同 {seconds(report.coveredMs)} · 缺失 {seconds(report.missingMs)}</span>
                  <span>到位 {seconds(report.settledMs)} · 交接 {seconds(report.handoffMs)} · 单端可见峰值 {report.peakVisible ?? "未知"}</span>
                </div>
                {report.coveredMs > 0 && <ul>{report.members.map(member => (
                  <li key={member.name}><strong>{member.name}</strong>平台 {member.platform ?? "未知"} · 实收 {member.exp ?? "未知"}
                    <span>换台 {member.transfers} 次 / {seconds(member.transferMs)} · 在绳 {seconds(member.ropeMs)} · 等待 {seconds(member.waitMs)} · 入区 {seconds(member.positioningMs)}</span>
                  </li>
                ))}</ul>}
              </div>
            ))}
          </>}
        </details>
      </section>
    );
  });
}

export default TacticsPanel;
