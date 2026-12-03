"use client";

import { useState } from "react";
import type { MoveKind } from "@/lib/contracts";
import type { MoveTargets } from "@/lib/quick-actions";

export default function MoveForm({ disabled, targets, run }: {
  disabled: boolean;
  targets: MoveTargets | null;
  run: (kind: MoveKind, target: string) => void;
}) {
  const [selected, setSelected] = useState("");
  const options = targets?.options ?? [];
  const first = options.length > 0 ? `${options[0].kind}:${options[0].target}` : "";
  const value = options.some((option) => `${option.kind}:${option.target}` === selected) ? selected : first;
  const current = options.find((option) => `${option.kind}:${option.target}` === value) ?? null;

  return (
    <form className="move-form" onSubmit={(event) => {
      event.preventDefault();
      if (!disabled && current) run(current.kind, current.target);
    }}>
      <select id="move-target" aria-label="目的地" value={value} disabled={disabled || !targets}
        onChange={(event) => setSelected(event.target.value)}>
        {!targets && <option value="">等待当前地图对象发布…</option>}
        {targets && options.length === 0 && <option value="">当前地图没有可选对象</option>}
        {targets && options.length > 0 && (
          <>
            <optgroup label="NPC">
              {options.filter((option) => option.kind === "npc").map((option) => (
                <option key={`npc:${option.target}`} value={`npc:${option.target}`}>{option.label}</option>
              ))}
            </optgroup>
            <optgroup label="玩家">
              {options.filter((option) => option.kind === "player").map((option) => (
                <option key={`player:${option.target}`} value={`player:${option.target}`}>{option.label}</option>
              ))}
            </optgroup>
            <optgroup label="平台">
              {options.filter((option) => option.kind === "platform").map((option) => (
                <option key={`platform:${option.target}`} value={`platform:${option.target}`}>{option.label}</option>
              ))}
            </optgroup>
          </>
        )}
      </select>
      <button disabled={disabled || !current}>前往</button>
    </form>
  );
}
