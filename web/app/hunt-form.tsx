"use client";

import { useState } from "react";
import type { HuntPreference } from "@/lib/contracts";
import { attackSkillChoices, combatReason, mobTypeNames, temporarySkillIssue, type MoveTargets, type QuickContext } from "@/lib/quick-actions";
import type { MobSelection } from "./combat-form";

const phases: Record<string, string> = {
  starting: "准备狩猎", fight: "清理当前区域", travel: "前往下一群", scout: "探查刷怪点",
  wait: "等待目标", paused: "狩猎暂停", stopped: "狩猎已停止", observing: "狩猎进度更新较慢",
};

const tactics: Record<string, string> = {
  single: "单体攻击", area: "群体攻击", jump_throw: "跳镖", cross_platform: "跨台攻击", spacing: "拉开距离",
  clear_path: "清理挡路怪",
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
  progress_stale: "尚未收到最新狩猎进度，等待更新", executor_recheck: "等待移动和战斗重新确认",
  slow_updates: "本轮任务仍在，暂时无法确认当前动作",
  directive_unavailable: "无法发布狩猎指令，请检查机器人日志",
  executor_missing: "移动或战斗执行器未就绪", resource_unavailable: "暂时无法分配动作资源",
  handler_error: "狩猎指挥异常，请查看机器人日志", failed: "狩猎任务失败，请查看机器人日志",
};

export default function HuntForm({ disabled, botReady, quick, targets, acceptedId: receiptId, submittedRun, previousId, run, selection }: {
  disabled: boolean;
  botReady: boolean;
  quick: QuickContext;
  targets: MoveTargets | null;
  acceptedId?: string;
  submittedRun?: string;
  previousId?: string;
  selection: MobSelection;
  run: (preference: HuntPreference) => void;
}) {
  const [skillText, setSkillText] = useState("");
  const [areaText, setAreaText] = useState("");
  const [hpText, setHpText] = useState("");
  const [avoidDamage, setAvoidDamage] = useState(true);

  if (!botReady || !targets) return <p className="hint">等待新框架机器人就绪并发布当前地图。旧行为机器人请用「机器人 → 打猎」。</p>;
  if (!targets.huntSupported) return <p className="hint warning">当前版本未提供全图狩猎，请重新构建客户端并启动新版机器人。</p>;
  if (targets.characterId !== quick.characterId || targets.mapId !== quick.mapId) {
    return <p className="hint warning">狩猎状态与当前角色或地图不符，等待更新。</p>;
  }

  // 同名工作台重建后，旧运行的受理回执不能再阻止新实例启动狩猎。
  const acceptedId = submittedRun === quick.runId ? receiptId : undefined;
  // 只屏蔽点击前已知的旧请求。补给归来或聊天接管会产生新号，不能一直等原网页请求。
  const another = acceptedId && targets.hunt && targets.hunt.requestId !== acceptedId;
  const hunt = another && targets.hunt?.requestId === previousId ? undefined : targets.hunt;
  const pending = !!acceptedId && !hunt;
  const active = hunt && hunt.phase !== "stopped";
  const rechecking = hunt?.phase === "observing" ||
    (hunt?.phase === "paused" && (hunt.reason === "progress_stale" || hunt.reason === "executor_recheck"));
  const travelling = hunt?.phase === "travel" || hunt?.phase === "scout";
  const dual = targets.huntLoadoutSupported;
  const manual = !!(skillText || (dual && areaText));
  const single = attackSkillChoices(targets, skillText, dual ? { kind: "single", otherSelected: !!areaText } : undefined);
  const area = dual ? attackSkillChoices(targets, areaText, { kind: "area", otherSelected: !!skillText }) : undefined;
  // 手选只校验已填写的栏位。两栏都留空时，单体不可用不代表群攻也不可用。
  const autoAvailable = !manual && (targets.autoSkillId !== undefined || targets.autoAreaSkillId !== undefined);
  const hardError = manual && dual ? [single.unavailable, area?.unavailable].find(
    (reason) => reason && !temporarySkillIssue(reason) && reason !== "hp_floor",
  ) : undefined;
  const unavailable = autoAvailable ? undefined : hardError ?? area?.unavailable ?? single.unavailable;
  const hpFloor = hpText.trim() === "" ? undefined : Number(hpText);
  const hpValid = hpFloor === undefined || (hpFloor >= 0 && hpFloor <= 1);
  const canWait = (!manual || dual) && temporarySkillIssue(unavailable);
  const hpPreview = area?.unavailable === "hp_floor" && !hardError;
  const canStart = !disabled && !pending && !active && selection.valid &&
    (!unavailable || canWait || hpPreview) && hpValid && quick.hp !== 0;

  return (
    <form className="combat-form" onSubmit={(event) => {
      event.preventDefault();
      if (canStart) run({
        avoidDamage,
        ...selection.preference,
        ...(single.skillId !== undefined && { skillId: single.skillId }),
        ...(area?.skillId !== undefined && { areaSkillId: area.skillId }),
        ...(hpFloor !== undefined && { hpFloor }),
      });
    }}>
      {pending && <p className="hint" role="status">
        {another && "当前快照来自另一轮狩猎。"}狩猎请求已受理，尚未读到进展。请先核对角色状态，不要重复提交。
      </p>}
      {hunt && <div role="status">
        {another && <p className="hint warning">以下是主控报告的另一轮狩猎，与上次网页受理的请求不同。</p>}
        <strong>{phases[hunt.phase] ?? "等待狩猎状态"}</strong>
        {hunt.reason && ` · ${reasons[hunt.reason] ?? combatReason(hunt.reason)}`}
        {hunt.mobIds && <p className="hint">主攻：{mobTypeNames(hunt.mobIds, targets.mobTypes)}</p>}
        {!rechecking && <p className="hint">
          {hunt.platform !== undefined && `平台 ${hunt.platform} · `}
          {hunt.phase === "fight" && `区内${hunt.mobIds ? "主攻" : "可选"} ${hunt.count} 只 · `}
          {hunt.phase === "travel" && `目标区域${hunt.mobIds ? "主攻" : ""} ${hunt.count} 只 · `}
          {travelling && hunt.x !== undefined && `目的地 (${hunt.x}, ${hunt.y}) · `}
          {travelling && hunt.avoidDamage !== undefined && (hunt.avoidDamage ? "沿途防御 · " : "只赶路 · ")}
          {hunt.hpFloor !== undefined && `HP 下限 ${Number((hunt.hpFloor * 100).toFixed(2))}% · `}
          指令版本 {hunt.version}
        </p>}
        {!rechecking && <p className="hint">
          {hunt.tactic && tactics[hunt.tactic] && `策略：${tactics[hunt.tactic]} · `}
          {hunt.skillId > 0 && `${targets.skills.find((item) => item.id === hunt.skillId)?.name ?? `技能 ${hunt.skillId}`} · `}
          {hunt.targetId > 0 && `${targets.mobs.find((item) => item.objectId === hunt.targetId)?.label ?? `怪物 ${hunt.targetId}`} · `}
          已请求攻击 {hunt.attacks} 次{hunt.hits > 0 && ` · 观察到目标掉血 ${hunt.hits} 次`}
        </p>}
      </div>}
      {active ? <p className="hint">点击上方「停止」结束本轮狩猎。切换标签页不会停止狩猎。</p> : <>
        <p className="hint">先清附近，再前往当前地图上怪物集中的区域。没有合适目标时等待刷新或探路。</p>
        {selection.control}
        {dual && <p className="hint">两栏都留空时自动选技。手选后只用选中的技能，另一栏留空就不使用。</p>}
        <div className="preference-fields">
          <label className="field-label">
            {dual ? "单体技能" : "攻击技能"}
            <select value={skillText} disabled={disabled} onChange={(event) => setSkillText(event.target.value)}>
              {single.options.map((option) => (
                <option key={option.value} value={option.value} disabled={option.disabled}>{option.label}</option>
              ))}
            </select>
          </label>
          {area && <label className="field-label">
            群攻技能
            <select value={areaText} disabled={disabled} onChange={(event) => setAreaText(event.target.value)}>
              {area.options.map((option) => (
                <option key={option.value} value={option.value} disabled={option.disabled}>{option.label}</option>
              ))}
            </select>
          </label>}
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
        {hpPreview && <p className="hint warning">群攻会消耗 HP，预览按 30% 下限判断。开始时按所填下限重新核对。</p>}
        {unavailable && !hpPreview && <p className="hint warning">
          {dual && unavailable === "no_attack_skill" ? "未学会可用的单体或群攻技能" : combatReason(unavailable)}。
          {manual && !canWait && "请改为自动选择或另选技能。"}
          {canWait && "可以开始狩猎。没有可替代的攻击时将暂停，等待资源恢复。"}
        </p>}
        {!hpValid && <p className="hint warning">HP 下限请填写 0 至 1 之间的数，或留空。</p>}
        <button disabled={!canStart}>开始全图狩猎</button>
      </>}
    </form>
  );
}
