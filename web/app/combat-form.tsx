"use client";

import { useState } from "react";
import type { CombatMode } from "@/lib/contracts";
import type { MoveTargets } from "@/lib/quick-actions";

export type CombatPreference = {
  mode: CombatMode;
  halfWidth: number;
  halfHeight: number;
  objectIds?: string;
  skillId?: number;
  proximityRange?: number;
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
  const [proximityText, setProximityText] = useState("");
  const [hpFloorText, setHpFloorText] = useState("");
  const mobs = targets?.mobs ?? [];
  const skills = targets?.skills ?? [];
  const selectedObject = mobs.some((mob) => String(mob.objectId) === objectId)
    ? objectId : (mobs[0] ? String(mobs[0].objectId) : "");
  const width = positiveInteger(halfWidth);
  const height = positiveInteger(halfHeight);
  const skillId = skillText === "" ? null : positiveInteger(skillText);
  const proximityRange = positiveInteger(proximityText);
  const hpFloor = hpFloorText.trim() === "" ? null : Number(hpFloorText);
  const regionValid = width !== null && height !== null && width >= 16 && height >= 16;
  const objectsValid = mode !== "objects" || selectedObject !== "";
  const devValid = (skillText === "" || skillId !== null) &&
    (proximityText.trim() === "" || (proximityRange !== null && skillId !== null)) &&
    (hpFloorText.trim() === "" || (hpFloor !== null && Number.isFinite(hpFloor) && hpFloor >= 0 && hpFloor <= 1));

  function submit() {
    if (mode === "objects") {
      run({ mode, halfWidth: width ?? 200, halfHeight: height ?? 120, objectIds: selectedObject });
      return;
    }
    const preference: CombatPreference = { mode, halfWidth: width ?? 200, halfHeight: height ?? 120 };
    if (skillId !== null) preference.skillId = skillId;
    if (proximityRange !== null) preference.proximityRange = proximityRange;
    if (hpFloor !== null) preference.hpFloor = hpFloor;
    run(preference);
  }

  return (
    <form className="combat-form" onSubmit={(event) => {
      event.preventDefault();
      if (!disabled && regionValid && objectsValid && devValid) submit();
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
      <details className="combat-advanced">
        <summary>高级（开发服代理）</summary>
        <div className="preference-fields">
          <label className="field-label">
            技能
            <select value={skillText} disabled={disabled}
              onChange={(event) => setSkillText(event.target.value)}>
              <option value="">不指定</option>
              {skills.map((skill) => (
                <option key={skill.id} value={String(skill.id)}>
                  {skill.name}（{skill.id}）· Lv {skill.level}
                </option>
              ))}
            </select>
          </label>
          <label className="field-label">
            代理射程
            <input value={proximityText} inputMode="numeric" placeholder="可选" disabled={disabled}
              onChange={(event) => setProximityText(event.target.value)} />
          </label>
          <label className="field-label">
            HP 下限
            <input value={hpFloorText} inputMode="decimal" placeholder="0-1 可选" disabled={disabled}
              onChange={(event) => setHpFloorText(event.target.value)} />
          </label>
        </div>
        <p className="hint">未核验武器几何时从已学技能中选择技能并填代理射程，在开发服测试单体技能。</p>
      </details>
      {!regionValid && mode !== "objects" && <p className="hint warning">区域半宽/半高须为正整数（≥16）。</p>}
      {!objectsValid && mode === "objects" && <p className="hint warning">当前没有可指定的怪物。</p>}
      {!devValid && <p className="hint warning">技能 ID、代理射程与 HP 下限格式无效。</p>}
      <button disabled={disabled || !regionValid || !objectsValid || !devValid}>开始战斗</button>
    </form>
  );
}
