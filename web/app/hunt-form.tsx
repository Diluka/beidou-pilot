"use client";

import { useState } from "react";
import type { HuntPreference } from "@/lib/contracts";
import { attackSkillChoices, combatReason, type MoveTargets, type QuickContext } from "@/lib/quick-actions";

const phases: Record<string, string> = {
  starting: "准备狩猎", fight: "清理当前区域", travel: "前往下一群", scout: "探查刷怪点",
  wait: "等待目标", paused: "狩猎暂停", stopped: "狩猎已停止",
};

const reasons: Record<string, string> = {
  nearby: "先清附近的怪物", field_selected: "已选定下一群", better_field: "已改道前往更合适的怪群",
  field_moved: "怪群移动，已调整接战位置", airborne_timeout: "等待落地超时", on_rope_no_exit: "未找到离绳落点",
  field_empty: "原区域已空", route_blocked: "路线受阻", no_candidates: "暂时没有可到达的怪群",
  no_monsters: "暂未看到活怪，等待刷新", no_reachable_field: "看得到怪物，但暂时没有可到达的攻击位置",
  scouting: "查看其他平台", world_unavailable: "等待场景信息恢复", map_changed: "已离开原地图",
  character_dead: "角色已死亡", cancelled: "已取消", superseded: "已切换到新指令",
  character_changed: "当前角色已变化", session_changed: "机器人会话已变化", goal_cancelled: "已取消狩猎",
  movement_priority: "等待当前移动结束", terrain_unavailable: "等待地图地形信息恢复",
  directive_unavailable: "无法发布狩猎指令，请检查机器人日志",
  executor_missing: "移动或战斗执行器未就绪", resource_unavailable: "暂时无法分配动作资源",
  handler_error: "狩猎指挥异常，请查看机器人日志", failed: "狩猎任务失败，请查看机器人日志",
};

export default function HuntForm({ disabled, botReady, quick, targets, acceptedId: receiptId, submittedRun, run }: {
  disabled: boolean;
  botReady: boolean;
  quick: QuickContext;
  targets: MoveTargets | null;
  acceptedId?: string;
  submittedRun?: string;
  run: (preference: HuntPreference) => void;
}) {
  const [skillText, setSkillText] = useState("");
  const [hpText, setHpText] = useState("");
  const [avoidDamage, setAvoidDamage] = useState(true);

  if (!botReady || !targets) return <p className="hint">等待新框架机器人就绪并发布当前地图。旧行为机器人请用「机器人 → 打猎」。</p>;
  if (!targets.huntSupported) return <p className="hint warning">当前版本未提供全图狩猎，请重新构建客户端并启动新版机器人。</p>;
  if (targets.characterId !== quick.characterId || targets.mapId !== quick.mapId) {
    return <p className="hint warning">狩猎状态与当前角色或地图不符，等待更新。</p>;
  }

  // 同名工作台重建后，旧运行的受理回执不能再阻止新实例启动狩猎。
  const acceptedId = submittedRun === quick.runId ? receiptId : undefined;
  // 新一轮刚受理时，上一轮的停止回执可能还在目标快照里。
  const hunt = acceptedId && targets.hunt?.phase === "stopped" && acceptedId !== targets.hunt.requestId
    ? undefined : targets.hunt;
  const pending = !!acceptedId && !hunt;
  const active = hunt && hunt.phase !== "stopped";
  const travelling = hunt?.phase === "travel" || hunt?.phase === "scout";
  const { options, skillId, unavailable } = attackSkillChoices(targets, skillText);
  const hpFloor = hpText.trim() === "" ? undefined : Number(hpText);
  const hpValid = hpFloor === undefined || (hpFloor >= 0 && hpFloor <= 1);
  const canWait = !skillText && (unavailable === "mp_insufficient" || unavailable === "projectile_ammo_unverified");
  const canStart = !disabled && !pending && !active && (!unavailable || canWait) && hpValid && quick.hp !== 0;

  return (
    <form className="combat-form" onSubmit={(event) => {
      event.preventDefault();
      if (canStart) run({ avoidDamage, ...(skillId !== undefined && { skillId }), ...(hpFloor !== undefined && { hpFloor }) });
    }}>
      {pending && <p className="hint" role="status">狩猎请求已受理，尚未读到进展。请先核对角色状态，不要重复提交。</p>}
      {hunt && <div role="status">
        {acceptedId && acceptedId !== hunt.requestId && <p className="hint warning">以下状态来自另一轮狩猎，与上次网页受理的请求不同。</p>}
        <strong>{phases[hunt.phase] ?? "等待狩猎状态"}</strong>
        {hunt.reason && ` · ${reasons[hunt.reason] ?? combatReason(hunt.reason)}`}
        <p className="hint">
          {hunt.platform !== undefined && `平台 ${hunt.platform} · `}
          {hunt.phase === "fight" && `区内可选 ${hunt.count} 只 · `}
          {hunt.phase === "travel" && `目标区域 ${hunt.count} 只 · `}
          {travelling && hunt.x !== undefined && `目的地 (${hunt.x}, ${hunt.y}) · `}
          {travelling && hunt.avoidDamage !== undefined && (hunt.avoidDamage ? "沿途防御 · " : "只赶路 · ")}
          {hunt.hpFloor !== undefined && `HP 下限 ${Number((hunt.hpFloor * 100).toFixed(2))}% · `}
          指令版本 {hunt.version}
        </p>
        <p className="hint">
          {hunt.skillId > 0 && `${targets.skills.find((item) => item.id === hunt.skillId)?.name ?? `技能 ${hunt.skillId}`} · `}
          {hunt.targetId > 0 && `${targets.mobs.find((item) => item.objectId === hunt.targetId)?.label ?? `怪物 ${hunt.targetId}`} · `}
          已请求攻击 {hunt.attacks} 次{hunt.hits > 0 && ` · 观察到目标掉血 ${hunt.hits} 次`}
        </p>
      </div>}
      {active ? <p className="hint">点击上方「停止」结束本轮狩猎。切换标签页不会停止狩猎。</p> : <>
        <p className="hint">先清附近，再前往当前地图上怪物集中的区域。没有合适目标时等待刷新或探路。</p>
        <div className="preference-fields">
          <label className="field-label">
            攻击技能
            <select value={skillText} disabled={disabled} onChange={(event) => setSkillText(event.target.value)}>
              {options.map((option) => (
                <option key={option.value} value={option.value} disabled={option.disabled}>{option.label}</option>
              ))}
            </select>
          </label>
          <label className="field-label">
            HP 下限（默认 0.3）
            <input type="number" min="0" max="1" step="any" value={hpText} placeholder="剩余 30% 时停止"
              disabled={disabled} onChange={(event) => setHpText(event.target.value)} />
          </label>
        </div>
        <label className="build-option">
          <input type="checkbox" checked={avoidDamage} disabled={disabled} onChange={(event) => setAvoidDamage(event.target.checked)} />
          转场时沿途防御（只打挡路怪）
        </label>
        {quick.hp === 0 && <p className="hint warning">角色已死亡，请先复活。</p>}
        {unavailable && <p className="hint warning">
          {combatReason(unavailable)}。{skillText && "请改为自动选择或另选技能。"}
          {canWait && "可以开始狩猎。没有可替代的攻击时将暂停，等待资源恢复。"}
        </p>}
        {!hpValid && <p className="hint warning">HP 下限请填写 0 至 1 之间的数，或留空。</p>}
        <button disabled={!canStart}>开始全图狩猎</button>
      </>}
    </form>
  );
}
