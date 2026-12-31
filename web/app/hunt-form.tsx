"use client";

import { useState } from "react";
import type { HuntPreference } from "@/lib/contracts";
import { attackSkillChoices, combatReason, temporarySkillIssue, type MoveTargets, type QuickContext } from "@/lib/quick-actions";
import type { MobSelection } from "./combat-form";

export default function HuntForm({ disabled, botReady, quick, targets, handoff, run, selection }: {
  disabled: boolean;
  botReady: boolean;
  quick: QuickContext;
  targets: MoveTargets | null;
  handoff: boolean;
  selection: MobSelection;
  run: (preference: HuntPreference) => void;
}) {
  const [skillText, setSkillText] = useState("");
  const [areaText, setAreaText] = useState("");
  const [hpText, setHpText] = useState("");
  const [avoidDamage, setAvoidDamage] = useState(true);

  const mapId = quick.mapId;
  if (!botReady && handoff && mapId !== undefined) return <div className="tab-actions">
    <button disabled={disabled || quick.hp === 0} onClick={() => run({ mapId })}>排队狩猎当前地图（自动选技）</button>
    <p className="hint">等待主控确认，地图变化后不执行。</p>
  </div>;
  if (!botReady || !targets) return <p className="hint">等待机器人就绪并发布当前地图。</p>;
  if (!targets.huntSupported) return <p className="hint warning">当前版本未提供全图狩猎，请重新构建客户端并启动新版机器人。</p>;
  if (targets.characterId !== quick.characterId || targets.mapId !== quick.mapId) {
    return <p className="hint warning">狩猎状态与当前角色或地图不符，等待更新。</p>;
  }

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
  const canStart = !disabled && selection.valid &&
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
      <>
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
      </>
    </form>
  );
}
