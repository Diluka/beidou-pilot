"use client";

import { useState } from "react";
import type { CombatMode } from "@/lib/contracts";
import { combatReason, type MoveTargets } from "@/lib/quick-actions";

export type CombatPreference = {
  mode: CombatMode;
  halfWidth: number;
  halfHeight: number;
  objectIds?: string;
  skillId?: number;
  hpFloor?: number;
};

function positiveInteger(text: string): number | null {
  if (!/^[0-9]{1,10}$/.test(text.trim())) return null;
  const value = Number(text);
  return Number.isSafeInteger(value) && value > 0 ? value : null;
}

export default function CombatForm({ disabled, targets, run }: {
  disabled: boolean;
  targets: MoveTargets | null;
  run: (preference: CombatPreference) => void;
}) {
  const [mode, setMode] = useState<CombatMode>("area_continuous");
  const [halfWidth, setHalfWidth] = useState("200");
  const [halfHeight, setHalfHeight] = useState("120");
  const [objectId, setObjectId] = useState("");
  const [skillText, setSkillText] = useState("");
  const [hpFloorText, setHpFloorText] = useState("");
  const mobs = targets?.mobs ?? [];
  const skills = targets?.skills ?? [];
  const selectedObject = objectId || String(mobs[0]?.objectId ?? "");
  const width = positiveInteger(halfWidth);
  const height = positiveInteger(halfHeight);
  const skillId = skillText === "" ? null : Number(skillText);
  const hpFloor = hpFloorText.trim() === "" ? null : Number(hpFloorText);
  const regionValid = mode === "objects" || (width !== null && height !== null && width >= 16 && width <= 2000 && height >= 16 && height <= 1000);
  const objectsValid = mode !== "objects" || mobs.some((mob) => String(mob.objectId) === selectedObject);
  const offsets = mobs.flatMap((mob) => mob.offset ? [mob.offset] : []);
  const count = mode !== "objects" && regionValid && width && height && targets && offsets.length === mobs.length
    ? offsets.filter((offset) => offset.x <= width && offset.y <= height).length : null;
  const nearest = count === 0 ? offsets.sort((a, b) => Math.hypot(a.x, a.y) - Math.hypot(b.x, b.y))[0] : null;
  const hpValid = hpFloor === null || (Number.isFinite(hpFloor) && hpFloor >= 0 && hpFloor <= 1);
  const selectedSkill = skills.find((skill) => skill.id === skillId);
  const unavailable = skillId === null ? targets?.combatUnavailable
    : selectedSkill ? selectedSkill.unavailableReason : "skill_not_learned";
  const canStart = !disabled && regionValid && objectsValid && hpValid && !unavailable;
  const automatic = targets?.autoSkillId;
  const combat = targets?.combat;
  const phases: Record<string, string> = {
    starting: "准备战斗", positioning: "正在走位", need_facing: "正在转身", need_position: "正在寻找站位",
    waiting_position: "等待站位", waiting_observation: "等待场景更新", engaged: "正在攻击",
  };

  function submit() {
    const preference: CombatPreference = {
      mode, halfWidth: mode === "objects" ? 200 : width ?? 200, halfHeight: mode === "objects" ? 120 : height ?? 120,
    };
    if (mode === "objects") preference.objectIds = selectedObject;
    if (skillId !== null) preference.skillId = skillId;
    if (hpFloor !== null) preference.hpFloor = hpFloor;
    run(preference);
  }

  return (
    <form className="combat-form" onSubmit={(event) => {
      event.preventDefault();
      if (canStart) submit();
    }}>
      <label className="field-label">
        战斗模式
        <select value={mode} disabled={disabled} onChange={(event) => setMode(event.target.value as CombatMode)}>
          <option value="area_continuous">区域连续（清当前区域）</option>
          <option value="area_single">区域锁定（锁定一个目标）</option>
          <option value="objects">指定怪物</option>
        </select>
      </label>
      {mode === "objects" ? (
        <label className="field-label">
          怪物
          <select value={selectedObject} disabled={disabled || mobs.length === 0}
            onChange={(event) => setObjectId(event.target.value)}>
            {!objectsValid && objectId && <option value={objectId}>所选怪物已离开，请重新选择</option>}
            {targets === null && <option value="">等待当前地图怪物发布…</option>}
            {targets !== null && mobs.length === 0 && <option value="">当前没有可选的怪物</option>}
            {mobs.map((mob) => (
              <option key={mob.objectId} value={String(mob.objectId)}>
                {mob.hpPercent === null ? mob.label : `${mob.label} · ${mob.hpPercent.toFixed(0)}%`}
              </option>
            ))}
          </select>
        </label>
      ) : (
        <div className="preference-fields">
          <label className="field-label">
            区域半宽
            <input value={halfWidth} inputMode="numeric" disabled={disabled} onChange={(event) => setHalfWidth(event.target.value)} />
          </label>
          <label className="field-label">
            区域半高
            <input value={halfHeight} inputMode="numeric" disabled={disabled} onChange={(event) => setHalfHeight(event.target.value)} />
          </label>
        </div>
      )}
      <div className="preference-fields">
        <label className="field-label">
          攻击技能
          <select value={skillText} disabled={disabled} onChange={(event) => setSkillText(event.target.value)}>
            <option value="">自动选择{automatic === undefined ? "" : automatic === 0 ? " · 新手普攻" :
              ` · ${skills.find((skill) => skill.id === automatic)?.name ?? automatic}`}</option>
            {skills.map((skill) => (
              <option key={skill.id} value={String(skill.id)} disabled={!!skill.unavailableReason}>
                {skill.name} · Lv {skill.level}{skill.unavailableReason ? ` · ${combatReason(skill.unavailableReason)}` : ""}
              </option>
            ))}
          </select>
        </label>
        <label className="field-label">
          HP 下限（可选）
          <input value={hpFloorText} inputMode="decimal" placeholder="如 0.3，剩余 30% 时停止" disabled={disabled}
            onChange={(event) => setHpFloorText(event.target.value)} />
        </label>
      </div>
      {mode !== "objects" && regionValid && !combat && <p className="hint">
        开始时固定选区，左右各 {width}、上下各 {height} 像素。机器人按技能射程走位。
        {count !== null && count > 0 && `当前选区内可见 ${count} 只怪物。`}
      </p>}
      {count === 0 && !combat && <p className="hint warning">
        {nearest ? `选区内暂时没有怪物。最近一只相距横向 ${Math.ceil(nearest.x)}、纵向 ${Math.ceil(nearest.y)} 像素，建议扩大选区或先靠近。`
          : "当前未看到怪物，请先前往有怪物的地方。"}
      </p>}
      {skillId === null && targets && automatic === undefined && !unavailable && (
        <p className="hint warning">当前客户端未报告自动选技结果，请更新客户端后再使用自动战斗。</p>
      )}
      {unavailable && <p className="hint warning">{combatReason(unavailable)}</p>}
      {!regionValid && <p className="hint warning">半宽须为 16 至 2000 的整数，半高须为 16 至 1000 的整数。</p>}
      {!objectsValid && targets && !objectId && <p className="hint warning">当前没有可指定的怪物。</p>}
      {!hpValid && <p className="hint warning">HP 下限请填写 0 至 1 之间的数，或留空。</p>}
      <button disabled={!canStart}>开始战斗</button>
      {combat && <p className="hint" role="status">
        {phases[combat.phase] ?? "等待战斗状态"}{combat.reason ? `：${combatReason(combat.reason)}` : ""}
        {combat.skillId > 0 && ` · ${skills.find((skill) => skill.id === combat.skillId)?.name ?? combat.skillId}`}
        {combat.targetId > 0 && ` · ${mobs.find((mob) => mob.objectId === combat.targetId)?.label ?? `怪物 ${combat.targetId}`}`}
        {` · 已请求攻击 ${combat.attacks} 次`}
        {combat.hits > 0 && ` · 观察到目标掉血 ${combat.hits} 次`}
      </p>}
    </form>
  );
}
